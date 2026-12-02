const std = @import("std");
const thread_name = @import("../thread_name.zig");

const log = std.log.scoped(.devices);
const database = @import("../db.zig");
const dvb = @import("../dvb.zig");
const tuner = @import("tuner_manager.zig");

/// Periodically reconciles the kernel DVB topology.  A polling baseline is
/// intentional: it works in a container even where udev netlink is not passed
/// through, and it catches events missed while the process was starting.
/// Native udev/inotify notifications can be added as a wake-up optimisation
/// without changing correctness.
///
/// This is the one place that probes the hardware. Request handlers read the
/// latest snapshot instead of running their own discovery, which used to
/// open every DVB node and a dozen sysfs files on each page poll.
pub const Monitor = struct {
    /// Durable signal samples are taken at this interval whether or not
    /// anyone has the dashboard open, so overnight drop-outs are recorded.
    pub const sample_interval_seconds: i64 = 60;

    /// How often a frontend held by another program is tried again.
    const use_check_interval_seconds: i64 = 20;

    allocator: std.mem.Allocator,
    io: std.Io,
    tuners: *tuner.Manager,
    /// Where to keep signal history; null disables sampling (tests).
    data_dir: ?[]const u8 = null,
    mutex: std.Io.Mutex = .init,
    running: bool = false,
    worker: ?std.Thread = null,
    present: [dvb.max_adapters][dvb.max_frontends]bool = @splat(@splat(false)),
    /// The latest discovery, owned by the monitor.
    adapters: []dvb.Adapter = &.{},
    /// Unix seconds of the latest successful discovery.
    refreshed_at: i64 = 0,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, tuners: *tuner.Manager) Monitor {
        return .{ .allocator = allocator, .io = io, .tuners = tuners };
    }

    pub fn start(self: *Monitor) !void {
        self.reconcileAndLog();
        self.checkUse(.all);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.running) return;
        self.running = true;
        self.worker = try std.Thread.spawn(.{}, workerMain, .{self});
    }

    pub fn deinit(self: *Monitor) void {
        self.mutex.lockUncancelable(self.io);
        self.running = false;
        const worker = self.worker;
        self.worker = null;
        self.mutex.unlock(self.io);
        if (worker) |thread| thread.join();
        if (self.adapters.len > 0) self.allocator.free(self.adapters);
        self.adapters = &.{};
    }

    /// A copy of the latest discovery for the caller to own.
    pub fn snapshot(self: *Monitor, allocator: std.mem.Allocator) ![]dvb.Adapter {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return allocator.dupe(dvb.Adapter, self.adapters);
    }

    /// Re-probe now, for an operation that is about to act on the hardware
    /// and cannot use a 500 ms old view (warm-pin admission).
    pub fn refreshNow(self: *Monitor) void {
        self.reconcileAndLog();
    }

    fn workerMain(self: *Monitor) void {
        thread_name.set("dev-monitor", .{});
        var sample_db: ?database.Database = null;
        defer if (sample_db) |db| db.deinit();
        var ports_failed = false;
        var last_sample: i64 = 0;
        var last_use_check: i64 = 0;
        while (self.isRunning()) {
            std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(500), .awake) catch return;
            if (!self.isRunning()) return;
            self.reconcileAndLog();
            const awake = std.Io.Clock.awake.now(self.io).toSeconds();
            if (awake - last_use_check >= use_check_interval_seconds) {
                last_use_check = awake;
                self.checkUse(.held_elsewhere);
            }
            const data_dir = self.data_dir orelse continue;
            const now = std.Io.Clock.real.now(self.io).toSeconds();
            const sample_due = now - last_sample >= sample_interval_seconds;
            const ports = if (ports_failed and !sample_due) null else dvb.tuner_ports.takeChanged(self.io);
            if (!sample_due and ports == null) continue;
            if (sample_due) last_sample = now;
            if (sample_db == null) {
                sample_db = database.Database.init(self.allocator, self.io, data_dir) catch |err| {
                    log.warn("signal history and tuner identities will not be stored: {s}", .{@errorName(err)});
                    self.mutex.lockUncancelable(self.io);
                    self.data_dir = null;
                    self.mutex.unlock(self.io);
                    continue;
                };
            }
            if (ports) |found| {
                ports_failed = false;
                sample_db.?.saveTunerPorts(found.bindings[0..found.count]) catch |err| {
                    log.warn("unable to store which tuner is which, trying again shortly: {s}", .{@errorName(err)});
                    dvb.tuner_ports.markChanged(self.io);
                    ports_failed = true;
                };
            }
            if (sample_due) self.recordSamples(sample_db.?);
        }
    }

    /// Find out whether other programs hold idle frontends, by opening them.
    /// Linux offers no gentler test: another process is invisible from inside
    /// a container. Opening a free frontend powers it up, so every one is
    /// checked only at startup; afterwards a failed tune reveals a newly held
    /// frontend and only those are re-checked, where a refusal costs nothing.
    fn checkUse(self: *Monitor, which: enum { all, held_elsewhere }) void {
        for (0..dvb.max_adapters) |adapter| for (0..dvb.max_frontends) |frontend| {
            const adapter_index: u8 = @intCast(adapter);
            const frontend_index: u8 = @intCast(frontend);
            const state = self.tuners.snapshot(adapter_index, frontend_index);
            if (!state.present or state.owner != .idle) continue;
            if (which == .held_elsewhere and !state.in_use_elsewhere) continue;
            // The lease keeps DVBZig's own users off it during the check.
            if (!self.tuners.acquireStream(adapter_index, frontend_index)) continue;
            const result = dvb.openFrontendForUse(self.io, adapter_index, frontend_index);
            self.tuners.release(.{ .adapter_index = adapter_index, .frontend_index = frontend_index, .owner = .stream });
            if (result) |_| {
                if (self.tuners.noteFree(adapter_index, frontend_index)) log.info("adapter{d}/frontend{d} is free again; no other program is using it", .{ adapter_index, frontend_index });
            } else |err| if (err == error.DeviceBusy) {
                if (self.tuners.noteInUseElsewhere(adapter_index, frontend_index)) log.warn("adapter{d}/frontend{d} is in use by another program on this machine (tvheadend, for example); stop it or keep it off that tuner", .{ adapter_index, frontend_index });
            }
        };
    }

    fn recordSamples(self: *Monitor, db: database.Database) void {
        var samples: [dvb.max_adapters * dvb.max_frontends]database.SignalSampleInput = undefined;
        var count: usize = 0;
        self.mutex.lockUncancelable(self.io);
        for (self.adapters) |adapter| {
            for (adapter.frontends[0..adapter.frontend_count]) |frontend| {
                if (count == samples.len) break;
                if (frontend.mode == .disabled) continue;
                samples[count] = .{
                    .adapter_index = adapter.index,
                    .frontend_index = frontend.index,
                    .locked = frontend.signal.locked,
                    .strength_percent = frontend.signal.strength_percent,
                    .cnr_db_milli = frontend.signal.cnr_db_milli,
                    .cnr_percent = frontend.signal.cnr_percent,
                    .bit_error_rate_ppb = narrowCounter(frontend.signal.bit_error_rate_ppb),
                    .uncorrected_blocks = narrowCounter(frontend.signal.uncorrected_blocks),
                };
                count += 1;
            }
        }
        self.mutex.unlock(self.io);
        if (count == 0) return;
        db.recordSignalSamples(samples[0..count]) catch |err| {
            log.warn("unable to retain tuner telemetry: {s}", .{@errorName(err)});
        };
    }

    /// Hold the stream output of each reserved tuner, and let go of any that
    /// was unplugged or is no longer reserved.
    fn syncHolds(self: *Monitor, adapters: []const dvb.Adapter) void {
        var wanted: [dvb.max_adapters][dvb.max_frontends]bool = @splat(@splat(false));
        for (adapters) |adapter| for (adapter.frontends[0..adapter.frontend_count]) |frontend| {
            wanted[adapter.index][frontend.index] = frontend.mode == .reserved and frontend.has_dvr;
        };
        for (wanted, 0..) |adapter, adapter_index| for (adapter, 0..) |want, frontend_index| {
            const a: u8 = @intCast(adapter_index);
            const f: u8 = @intCast(frontend_index);
            const before = dvb.dvr.holdOf(self.io, a, f);
            if (!want and before == .none) continue;
            dvb.dvr.sync(self.io, a, f, want);
            const after = dvb.dvr.holdOf(self.io, a, f);
            if (after == before) continue;
            switch (after) {
                .held => log.info("adapter{d}/frontend{d} is reserved: its stream output is held while it is idle", .{ a, f }),
                .blocked => log.warn("adapter{d}/frontend{d} could not be reserved, because another program has its stream output; retrying", .{ a, f }),
                .none => log.info("adapter{d}/frontend{d} is no longer reserved", .{ a, f }),
            }
        };
    }

    fn isRunning(self: *Monitor) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.running;
    }

    fn reconcileAndLog(self: *Monitor) void {
        const adapters = dvb.discover(self.allocator, self.io) catch |err| {
            log.warn("DVB device reconciliation failed: {s}", .{@errorName(err)});
            return;
        };
        self.tuners.reconcile(adapters);
        self.syncHolds(adapters);

        var next: [dvb.max_adapters][dvb.max_frontends]bool = @splat(@splat(false));
        for (adapters) |adapter| {
            for (adapter.frontends[0..adapter.frontend_count]) |frontend| {
                next[adapter.index][frontend.index] = true;
            }
        }
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (next, 0..) |adapter, adapter_index| {
            for (adapter, 0..) |is_present, frontend_index| {
                const was_present = self.present[adapter_index][frontend_index];
                if (is_present and !was_present) log.info("DVB frontend added: adapter{d}/frontend{d}", .{ adapter_index, frontend_index });
                if (!is_present and was_present) log.warn("DVB frontend removed: adapter{d}/frontend{d}", .{ adapter_index, frontend_index });
            }
        }
        self.present = next;
        if (self.adapters.len > 0) self.allocator.free(self.adapters);
        self.adapters = adapters;
        self.refreshed_at = std.Io.Clock.real.now(self.io).toSeconds();
    }
};

fn narrowCounter(value: ?u64) ?u32 {
    if (value) |present| return @intCast(@min(present, std.math.maxInt(u32)));
    return null;
}

test "monitor can be constructed without starting a worker" {
    var tuners = tuner.Manager.init(std.testing.io);
    var monitor = Monitor.init(std.testing.allocator, std.testing.io, &tuners);
    monitor.deinit();
}

test "a snapshot is an owned copy of the latest discovery" {
    var tuners = tuner.Manager.init(std.testing.io);
    var monitor = Monitor.init(std.testing.allocator, std.testing.io, &tuners);
    defer monitor.deinit();
    monitor.adapters = try std.testing.allocator.alloc(dvb.Adapter, 1);
    monitor.adapters[0] = .{ .index = 3, .frontend_count = 1 };
    const copy = try monitor.snapshot(std.testing.allocator);
    defer std.testing.allocator.free(copy);
    try std.testing.expectEqual(@as(u8, 3), copy[0].index);
    try std.testing.expect(copy.ptr != monitor.adapters.ptr);
}
