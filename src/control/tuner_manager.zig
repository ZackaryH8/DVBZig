const std = @import("std");
const dvb = @import("../dvb.zig");

/// The single source of truth for frontend ownership.  Hardware operations
/// must acquire one of these leases before opening or retuning a frontend.
/// This is deliberately independent of the HTTP layer so scan, pin, stream,
/// hot-plug, and future HDHomeRun paths follow the same rule.
pub const Manager = struct {
    pub const Owner = enum { idle, scan, pin, stream };

    pub const Lease = struct {
        adapter_index: u8,
        frontend_index: u8,
        owner: Owner,
    };

    /// A topology-only snapshot for paths that need a transport-stream
    /// frontend, but do not need fresh RF diagnostics. The device monitor
    /// refreshes this at most every 500 ms.
    pub const StreamFrontend = struct {
        adapter_index: u8,
        frontend_index: u8,
    };

    /// A read-only view used by the control plane.  The control plane owns
    /// policy; this module owns only topology and the atomic lease transition.
    pub const FrontendSnapshot = struct {
        present: bool,
        terrestrial: bool,
        has_demux: bool,
        has_dvr: bool,
        owner: Owner,
        dvbt2: bool = false,
        in_use_elsewhere: bool = false,
        mode: dvb.TunerMode = .shared,
        systems: dvb.TunerSystems = .all,
        key: dvb.Text = .{},
    };

    /// Frontends a job has already tried, one bit per adapter/frontend pair.
    pub const Tried = std.StaticBitSet(dvb.max_adapters * dvb.max_frontends);

    pub fn triedIndex(lease: Lease) usize {
        return @as(usize, lease.adapter_index) * dvb.max_frontends + lease.frontend_index;
    }

    /// How many re-checks in a row must find a frontend free before it stops
    /// counting as held by another program. One is not enough: a program that
    /// crashes and restarts in a loop lets go for a second at a time.
    const free_checks_to_clear = 3;

    const Frontend = struct {
        present: bool = false,
        terrestrial: bool = false,
        has_demux: bool = false,
        has_dvr: bool = false,
        dvbt: bool = false,
        dvbt2: bool = false,
        mode: dvb.TunerMode = .shared,
        systems: dvb.TunerSystems = .all,
        /// Which physical tuner is here; empty while there is none.
        key: dvb.Text = .{},
        owner: Owner = .idle,
        /// The kernel refused to open this frontend although no lease here
        /// covers it, so a different program has it open.
        in_use_elsewhere: bool = false,
        free_checks: u8 = 0,

        /// Whether DVBZig could stream from it, were it not busy.
        fn usable(self: *const Frontend) bool {
            return self.present and self.mode != .disabled and self.terrestrial and self.has_demux and self.has_dvr;
        }

        fn receives(self: *const Frontend, delivery_system: u8) bool {
            return switch (delivery_system) {
                dvb.sys_dvbt => self.dvbt,
                dvb.sys_dvbt2 => self.dvbt2,
                else => false,
            };
        }
    };

    io: std.Io,
    mutex: std.Io.Mutex = .init,
    frontends: [dvb.max_adapters][dvb.max_frontends]Frontend = @splat(@splat(.{})),

    pub fn init(io: std.Io) Manager {
        return .{ .io = io };
    }

    /// Reconciliation never steals an active lease.  A disappeared frontend
    /// remains owned until its worker observes the I/O failure and releases it.
    pub fn reconcile(self: *Manager, adapters: []const dvb.Adapter) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (&self.frontends) |*adapter| {
            for (adapter) |*frontend| {
                frontend.present = false;
                frontend.terrestrial = false;
                frontend.has_demux = false;
                frontend.has_dvr = false;
                frontend.key = .{};
            }
        }
        for (adapters) |adapter| {
            if (adapter.index >= dvb.max_adapters) continue;
            for (adapter.frontends[0..adapter.frontend_count]) |frontend| {
                if (frontend.index >= dvb.max_frontends) continue;
                const slot = &self.frontends[adapter.index][frontend.index];
                slot.present = true;
                slot.terrestrial = supportsTerrestrial(frontend);
                slot.dvbt = dvb.frontendSupports(frontend, dvb.sys_dvbt);
                slot.dvbt2 = dvb.frontendSupports(frontend, dvb.sys_dvbt2);
                slot.mode = frontend.mode;
                slot.systems = frontend.systems;
                slot.key = frontend.key;
                slot.has_demux = frontend.has_demux;
                slot.has_dvr = frontend.has_dvr;
            }
        }
    }

    pub fn acquireScan(self: *Manager) ?Lease {
        return self.acquireScanExcept(&Tried.initEmpty());
    }

    /// Claim an idle frontend for a scan or guide job, skipping those the job
    /// has tried. The order is fixed: tuners not known to be held by another
    /// program first, then those that can receive DVB-T2 (a DVB-T tuner has
    /// to skip the HD multiplexes), then by adapter and frontend number. A
    /// tuner another program holds comes last rather than never, because it
    /// may have been let go since.
    pub fn acquireScanExcept(self: *Manager, tried: *const Tried) ?Lease {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var best: ?Lease = null;
        var best_rank: u8 = std.math.maxInt(u8);
        for (self.frontends, 0..) |adapter, adapter_index| {
            for (adapter, 0..) |frontend, frontend_index| {
                if (!frontend.usable() or frontend.owner != .idle) continue;
                const lease = Lease{ .adapter_index = @intCast(adapter_index), .frontend_index = @intCast(frontend_index), .owner = .scan };
                if (tried.isSet(triedIndex(lease))) continue;
                const rank = @as(u8, @intFromBool(frontend.in_use_elsewhere)) * 2 + @intFromBool(!frontend.dvbt2);
                if (rank >= best_rank) continue;
                best = lease;
                best_rank = rank;
            }
        }
        if (best) |lease| self.frontends[lease.adapter_index][lease.frontend_index].owner = .scan;
        return best;
    }

    /// Record that a leased frontend could not be opened because it was busy.
    /// Returns true when this is news, so the caller can log it once.
    pub fn noteInUseElsewhere(self: *Manager, adapter_index: u8, frontend_index: u8) bool {
        if (adapter_index >= dvb.max_adapters or frontend_index >= dvb.max_frontends) return false;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const frontend = &self.frontends[adapter_index][frontend_index];
        const news = !frontend.in_use_elsewhere;
        frontend.in_use_elsewhere = true;
        frontend.free_checks = 0;
        return news;
    }

    /// Record that a re-check opened the frontend. Returns true when that was
    /// the check that cleared it.
    pub fn noteFree(self: *Manager, adapter_index: u8, frontend_index: u8) bool {
        if (adapter_index >= dvb.max_adapters or frontend_index >= dvb.max_frontends) return false;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const frontend = &self.frontends[adapter_index][frontend_index];
        if (!frontend.in_use_elsewhere) return false;
        frontend.free_checks += 1;
        if (frontend.free_checks < free_checks_to_clear) return false;
        frontend.in_use_elsewhere = false;
        frontend.free_checks = 0;
        return true;
    }

    pub fn acquirePin(self: *Manager, adapter_index: u8, frontend_index: u8) ?Lease {
        // A warm pin includes a resident MUX reader, so an RF-only frontend
        // cannot satisfy it even if the kernel lets us open its frontend node.
        return self.acquire(adapter_index, frontend_index, .pin, true);
    }

    pub fn acquireStream(self: *Manager, adapter_index: u8, frontend_index: u8) bool {
        return self.acquire(adapter_index, frontend_index, .stream, true) != null;
    }

    pub fn release(self: *Manager, lease: Lease) void {
        if (lease.adapter_index >= dvb.max_adapters or lease.frontend_index >= dvb.max_frontends) return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const frontend = &self.frontends[lease.adapter_index][lease.frontend_index];
        if (frontend.owner == lease.owner) frontend.owner = .idle;
    }

    /// A pin stays exclusive until its watchdog has closed the frontend.
    pub fn releasePinIfStopped(self: *Manager, adapter_index: u8, frontend_index: u8, still_holding: bool) void {
        if (still_holding or adapter_index >= dvb.max_adapters or frontend_index >= dvb.max_frontends) return;
        self.release(.{ .adapter_index = adapter_index, .frontend_index = frontend_index, .owner = .pin });
    }

    pub fn isOwned(self: *Manager, adapter_index: u8, frontend_index: u8) bool {
        if (adapter_index >= dvb.max_adapters or frontend_index >= dvb.max_frontends) return false;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.frontends[adapter_index][frontend_index].owner != .idle;
    }

    pub fn snapshot(self: *Manager, adapter_index: u8, frontend_index: u8) FrontendSnapshot {
        if (adapter_index >= dvb.max_adapters or frontend_index >= dvb.max_frontends) {
            return .{ .present = false, .terrestrial = false, .has_demux = false, .has_dvr = false, .owner = .idle };
        }
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const frontend = self.frontends[adapter_index][frontend_index];
        return .{
            .present = frontend.present,
            .terrestrial = frontend.terrestrial,
            .has_demux = frontend.has_demux,
            .has_dvr = frontend.has_dvr,
            .owner = frontend.owner,
            .dvbt2 = frontend.dvbt2,
            .in_use_elsewhere = frontend.in_use_elsewhere,
            .mode = frontend.mode,
            .systems = frontend.systems,
            .key = frontend.key,
        };
    }

    /// Where the tuner with this key is plugged in now.
    pub fn locate(self: *Manager, key: []const u8) ?StreamFrontend {
        if (key.len == 0) return null;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (&self.frontends, 0..) |*adapter, adapter_index| for (adapter, 0..) |*frontend, frontend_index| {
            if (frontend.present and std.mem.eql(u8, frontend.key.slice(), key)) return .{ .adapter_index = @intCast(adapter_index), .frontend_index = @intCast(frontend_index) };
        };
        return null;
    }

    pub fn canReceive(self: *Manager, adapter_index: u8, frontend_index: u8, delivery_system: u8) bool {
        if (adapter_index >= dvb.max_adapters or frontend_index >= dvb.max_frontends) return false;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const frontend = &self.frontends[adapter_index][frontend_index];
        return frontend.usable() and frontend.receives(delivery_system);
    }

    /// Whether any tuner, busy or not, could receive this delivery system.
    pub fn anyCanReceive(self: *Manager, delivery_system: u8) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (&self.frontends) |*adapter| for (adapter) |*frontend| {
            if (frontend.usable() and frontend.receives(delivery_system)) return true;
        };
        return false;
    }

    /// The tuners a viewer of a multiplex with this delivery system may use.
    pub fn streamFrontends(self: *Manager, delivery_system: u8, destination: []StreamFrontend) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var count: usize = 0;
        // Tuners another program was last seen holding go to the back, so a
        // viewer does not wait on a refusal when a free tuner would do.
        for ([_]bool{ false, true }) |elsewhere| {
            for (self.frontends, 0..) |adapter, adapter_index| {
                for (adapter, 0..) |frontend, frontend_index| {
                    if (!frontend.usable() or !frontend.receives(delivery_system)) continue;
                    if (frontend.in_use_elsewhere != elsewhere) continue;
                    if (count == destination.len) return count;
                    destination[count] = .{ .adapter_index = @intCast(adapter_index), .frontend_index = @intCast(frontend_index) };
                    count += 1;
                }
            }
        }
        return count;
    }

    /// How many tuners DVBZig can offer Plex: not those disabled, unable to
    /// receive terrestrial TV, or held by another program.
    pub fn usableCount(self: *Manager) u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var count: u8 = 0;
        for (self.frontends) |adapter| for (adapter) |frontend| {
            if (frontend.usable() and !(frontend.in_use_elsewhere and frontend.owner == .idle)) count +|= 1;
        };
        return count;
    }

    fn acquire(self: *Manager, adapter_index: u8, frontend_index: u8, owner: Owner, needs_ts_nodes: bool) ?Lease {
        if (adapter_index >= dvb.max_adapters or frontend_index >= dvb.max_frontends) return null;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const frontend = &self.frontends[adapter_index][frontend_index];
        if (!frontend.present or frontend.mode == .disabled or frontend.owner != .idle) return null;
        if (needs_ts_nodes and (!frontend.has_demux or !frontend.has_dvr)) return null;
        frontend.owner = owner;
        return .{ .adapter_index = adapter_index, .frontend_index = frontend_index, .owner = owner };
    }
};

fn supportsTerrestrial(frontend: dvb.Frontend) bool {
    if (frontend.delivery_system_count == 0) return frontend.legacy_type == 2;
    for (frontend.delivery_systems[0..frontend.delivery_system_count]) |system| {
        if (system == dvb.sys_dvbt or system == dvb.sys_dvbt2) return true;
    }
    return false;
}

test "manager prevents a scan from stealing a pinned frontend" {
    var manager = Manager.init(std.testing.io);
    var adapters = [_]dvb.Adapter{.{
        .index = 0,
        .frontend_count = 1,
        .has_demux = true,
        .has_dvr = true,
    }};
    adapters[0].frontends[0] = .{ .index = 0, .legacy_type = 2, .has_demux = true, .has_dvr = true };
    manager.reconcile(&adapters);
    const pin = manager.acquirePin(0, 0) orelse return error.TestUnexpectedResult;
    try std.testing.expect(manager.acquireScan() == null);
    manager.release(pin);
    const scan = manager.acquireScan() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 0), scan.adapter_index);
    manager.release(scan);
}

test "manager permits distinct frontends to serve distinct multiplexes" {
    var manager = Manager.init(std.testing.io);
    var adapters = [_]dvb.Adapter{.{
        .index = 0,
        .frontend_count = 2,
        .has_demux = true,
        .has_dvr = true,
    }};
    adapters[0].frontends[0] = .{ .index = 0, .legacy_type = 2, .has_demux = true, .has_dvr = true };
    adapters[0].frontends[1] = .{ .index = 1, .legacy_type = 2, .has_demux = true, .has_dvr = true };
    manager.reconcile(&adapters);
    try std.testing.expect(manager.acquireStream(0, 0));
    try std.testing.expect(manager.acquireStream(0, 1));
    try std.testing.expect(!manager.acquireStream(0, 0));
}

test "scan selection requires a transport-stream-capable terrestrial frontend" {
    var manager = Manager.init(std.testing.io);
    var adapters = [_]dvb.Adapter{.{
        .index = 0,
        .frontend_count = 2,
    }};
    adapters[0].frontends[0] = .{ .index = 0, .legacy_type = 2, .has_demux = false, .has_dvr = false };
    adapters[0].frontends[1] = .{ .index = 1, .legacy_type = 2, .has_demux = true, .has_dvr = true };
    manager.reconcile(&adapters);
    const lease = manager.acquireScan() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 1), lease.frontend_index);
}

/// Three adapters: 0 receives DVB-T only, 1 and 2 receive DVB-T2 as well.
fn threeAdapters() [3]dvb.Adapter {
    var adapters: [3]dvb.Adapter = undefined;
    for (&adapters, 0..) |*adapter, index| {
        adapter.* = .{ .index = @intCast(index), .frontend_count = 1, .has_demux = true, .has_dvr = true };
        adapter.frontends[0] = .{ .index = 0, .legacy_type = 2, .has_demux = true, .has_dvr = true, .delivery_system_count = 1 };
        adapter.frontends[0].delivery_systems[0] = dvb.sys_dvbt;
        if (index == 0) continue;
        adapter.frontends[0].delivery_system_count = 2;
        adapter.frontends[0].delivery_systems[1] = dvb.sys_dvbt2;
    }
    return adapters;
}

test "a job tries free DVB-T2 tuners, then DVB-T, then tuners held elsewhere" {
    var manager = Manager.init(std.testing.io);
    const adapters = threeAdapters();
    manager.reconcile(&adapters);
    try std.testing.expect(manager.noteInUseElsewhere(1, 0));
    try std.testing.expect(!manager.noteInUseElsewhere(1, 0));

    var tried = Manager.Tried.initEmpty();
    for ([_]u8{ 2, 0, 1 }) |expected| {
        const lease = manager.acquireScanExcept(&tried) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(expected, lease.adapter_index);
        tried.set(Manager.triedIndex(lease));
        manager.release(lease);
    }
    // Every tuner is free again, but each has had its turn.
    try std.testing.expect(manager.acquireScanExcept(&tried) == null);
}

test "viewers are offered tuners held elsewhere last" {
    var manager = Manager.init(std.testing.io);
    const adapters = threeAdapters();
    manager.reconcile(&adapters);
    _ = manager.noteInUseElsewhere(0, 0);
    var buffer: [3]Manager.StreamFrontend = undefined;
    try std.testing.expectEqual(@as(usize, 3), manager.streamFrontends(dvb.sys_dvbt, &buffer));
    for ([_]u8{ 1, 2, 0 }, buffer) |expected, item| try std.testing.expectEqual(expected, item.adapter_index);
}

test "a tuner counts as held elsewhere until it stays free" {
    var manager = Manager.init(std.testing.io);
    const adapters = threeAdapters();
    manager.reconcile(&adapters);
    _ = manager.noteInUseElsewhere(1, 0);
    try std.testing.expect(!manager.noteFree(1, 0));
    try std.testing.expect(!manager.noteFree(1, 0));
    // Held again in between, as by a program restarting in a loop.
    _ = manager.noteInUseElsewhere(1, 0);
    try std.testing.expect(!manager.noteFree(1, 0));
    try std.testing.expect(!manager.noteFree(1, 0));
    try std.testing.expect(manager.snapshot(1, 0).in_use_elsewhere);
    try std.testing.expect(manager.noteFree(1, 0));
    try std.testing.expect(!manager.snapshot(1, 0).in_use_elsewhere);
    // Topology polling must not clear it: that runs twice a second.
    _ = manager.noteInUseElsewhere(1, 0);
    manager.reconcile(&adapters);
    try std.testing.expect(manager.snapshot(1, 0).in_use_elsewhere);
}

test "a disabled tuner is never handed out or counted" {
    var manager = Manager.init(std.testing.io);
    var adapters = threeAdapters();
    adapters[1].frontends[0].mode = .disabled;
    manager.reconcile(&adapters);
    try std.testing.expect(!manager.acquireStream(1, 0));
    try std.testing.expect(manager.acquirePin(1, 0) == null);
    try std.testing.expectEqual(@as(u8, 2), manager.usableCount());
    var buffer: [3]Manager.StreamFrontend = undefined;
    for (buffer[0..manager.streamFrontends(dvb.sys_dvbt, &buffer)]) |item| try std.testing.expect(item.adapter_index != 1);
    const first = manager.acquireScan() orelse return error.TestUnexpectedResult;
    const second = manager.acquireScan() orelse return error.TestUnexpectedResult;
    try std.testing.expect(first.adapter_index != 1 and second.adapter_index != 1);
    try std.testing.expect(manager.acquireScan() == null);
}

test "an HD viewer is only offered tuners that receive DVB-T2" {
    var manager = Manager.init(std.testing.io);
    const adapters = threeAdapters();
    manager.reconcile(&adapters);
    var buffer: [3]Manager.StreamFrontend = undefined;
    try std.testing.expectEqual(@as(usize, 2), manager.streamFrontends(dvb.sys_dvbt2, &buffer));
    try std.testing.expect(!manager.canReceive(0, 0, dvb.sys_dvbt2));
    try std.testing.expect(manager.canReceive(0, 0, dvb.sys_dvbt));
    try std.testing.expect(manager.anyCanReceive(dvb.sys_dvbt2));
}

test "tuners held elsewhere are not counted for Plex" {
    var manager = Manager.init(std.testing.io);
    const adapters = threeAdapters();
    manager.reconcile(&adapters);
    _ = manager.noteInUseElsewhere(2, 0);
    try std.testing.expectEqual(@as(u8, 2), manager.usableCount());
}
