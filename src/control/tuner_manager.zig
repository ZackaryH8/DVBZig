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
    };

    const Frontend = struct {
        present: bool = false,
        terrestrial: bool = false,
        has_demux: bool = false,
        has_dvr: bool = false,
        owner: Owner = .idle,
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
            }
        }
        for (adapters) |adapter| {
            if (adapter.index >= dvb.max_adapters) continue;
            for (adapter.frontends[0..adapter.frontend_count]) |frontend| {
                if (frontend.index >= dvb.max_frontends) continue;
                const slot = &self.frontends[adapter.index][frontend.index];
                slot.present = true;
                slot.terrestrial = supportsTerrestrial(frontend);
                slot.has_demux = frontend.has_demux;
                slot.has_dvr = frontend.has_dvr;
            }
        }
    }

    pub fn acquireScan(self: *Manager) ?Lease {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (&self.frontends, 0..) |*adapter, adapter_index| {
            for (adapter, 0..) |*frontend, frontend_index| {
                if (!frontend.present or !frontend.terrestrial or !frontend.has_demux or !frontend.has_dvr or frontend.owner != .idle) continue;
                frontend.owner = .scan;
                return .{ .adapter_index = @intCast(adapter_index), .frontend_index = @intCast(frontend_index), .owner = .scan };
            }
        }
        return null;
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
        };
    }

    pub fn streamFrontends(self: *Manager, destination: []StreamFrontend) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var count: usize = 0;
        for (self.frontends, 0..) |adapter, adapter_index| {
            for (adapter, 0..) |frontend, frontend_index| {
                if (!frontend.present or !frontend.has_demux or !frontend.has_dvr) continue;
                if (count == destination.len) return count;
                destination[count] = .{ .adapter_index = @intCast(adapter_index), .frontend_index = @intCast(frontend_index) };
                count += 1;
            }
        }
        return count;
    }

    pub fn presentCount(self: *Manager) u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var count: u8 = 0;
        for (self.frontends) |adapter| for (adapter) |frontend| {
            if (frontend.present) count +|= 1;
        };
        return count;
    }

    fn acquire(self: *Manager, adapter_index: u8, frontend_index: u8, owner: Owner, needs_ts_nodes: bool) ?Lease {
        if (adapter_index >= dvb.max_adapters or frontend_index >= dvb.max_frontends) return null;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const frontend = &self.frontends[adapter_index][frontend_index];
        if (!frontend.present or frontend.owner != .idle) return null;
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
