const std = @import("std");

const log = std.log.scoped(.epg);
const logging = @import("../log.zig");
const database = @import("../db.zig");
const dvb = @import("../dvb.zig");
const psi = @import("../psi.zig");
const scan = @import("scan.zig");
const mux_control = @import("mux_manager.zig");
const tuner = @import("tuner_manager.zig");

pub const Status = enum { idle, running, complete, cancelled, failed };

/// Why this grab is happening. The distinction is only reported, never acted
/// on: a scheduled run and an operator's run do exactly the same work.
pub const Trigger = enum { manual, scheduled };

pub const State = struct {
    status: Status = .idle,
    trigger: Trigger = .manual,
    checked: u8 = 0,
    total: u8 = 0,
    locked_muxes: u8 = 0,
    events_stored: u32 = 0,
    current_frequency_hz: u32 = 0,
    error_message: [96]u8 = @splat(0),
    error_len: u8 = 0,

    pub fn errorMessage(self: *const State) []const u8 {
        return self.error_message[0..self.error_len];
    }
};

/// Re-reads the broadcast schedule from multiplexes that are already known to
/// be receivable. Like the scanner, one worker at a time holds one frontend
/// lease and the state is fixed-size so an HTTP status route can snapshot it
/// mid-run.
pub const Manager = struct {
    io: std.Io,
    data_dir: []const u8,
    mutex: std.Io.Mutex = .init,
    state: State = .{},
    cancel_requested: bool = false,
    worker: ?std.Thread = null,
    muxes: *mux_control.Manager,
    lease: ?mux_control.Manager.JobLease = null,
    plan: dvb.ScanPlan = .{},

    pub fn init(io: std.Io, data_dir: []const u8, muxes: *mux_control.Manager) Manager {
        return .{ .io = io, .data_dir = data_dir, .muxes = muxes };
    }

    pub fn deinit(self: *Manager) void {
        self.mutex.lockUncancelable(self.io);
        self.cancel_requested = true;
        const worker = self.worker;
        self.mutex.unlock(self.io);
        if (worker) |thread| thread.join();
    }

    pub fn start(self: *Manager, plan: dvb.ScanPlan, trigger: Trigger) !void {
        if (plan.len == 0) return error.NoSelectedTransmitters;
        self.mutex.lockUncancelable(self.io);
        if (self.state.status == .running) {
            self.mutex.unlock(self.io);
            return error.EpgRefreshAlreadyRunning;
        }
        const previous_worker = self.worker;
        self.worker = null;
        self.mutex.unlock(self.io);
        if (previous_worker) |thread| thread.join();

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        // Joining released the lock, so a competing caller may have started a
        // run in the meantime.
        if (self.state.status == .running) return error.EpgRefreshAlreadyRunning;
        // The tuner is taken before the state is replaced: a refusal here has
        // to leave the previous run's result on screen, not blank it.
        const lease = self.muxes.acquireScan() orelse {
            // The scheduler reports this itself, once; a manual request gets
            // the error back in the console.
            log.debug("a {t} guide refresh could not start: every tuner is busy", .{trigger});
            return error.NoAvailableTuner;
        };
        log.info("{t} guide refresh started on adapter{d}/frontend{d} across {d} multiplex(es)", .{ trigger, lease.adapter_index, lease.frontend_index, plan.len });
        self.state = .{ .status = .running, .trigger = trigger, .total = plan.len };
        self.cancel_requested = false;
        self.plan = plan;
        self.lease = lease;
        self.worker = std.Thread.spawn(.{}, workerMain, .{self}) catch |err| {
            self.muxes.release(lease);
            self.lease = null;
            self.state = .{ .status = .failed, .trigger = trigger };
            return err;
        };
    }

    pub fn requestCancel(self: *Manager) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.state.status != .running) return false;
        self.cancel_requested = true;
        return true;
    }

    pub fn snapshot(self: *Manager) State {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.state;
    }

    fn workerMain(self: *Manager) void {
        const started_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
        self.mutex.lockUncancelable(self.io);
        const lease = self.lease;
        self.mutex.unlock(self.io);
        const active_lease = lease orelse {
            self.finishFailure("NoRefreshLease");
            return;
        };
        defer {
            self.muxes.release(active_lease);
            self.mutex.lockUncancelable(self.io);
            self.lease = null;
            self.mutex.unlock(self.io);
        }

        // The worker owns its connection for the whole run. Events are stored
        // multiplex by multiplex as they arrive, so a run that is cancelled
        // part way through still keeps the schedule it already read.
        const db = database.Database.init(std.heap.c_allocator, self.io, self.data_dir) catch |err| {
            self.finishFailure(@errorName(err));
            return;
        };
        defer db.deinit();

        var run = Run{ .manager = self, .db = db };
        const summary = dvb.refreshEpgOnFrontend(std.heap.c_allocator, self.io, active_lease.adapter_index, active_lease.frontend_index, self.plan.slice(), .{
            .context = &run,
            .on_progress = Run.onProgress,
            .on_events = Run.onEvents,
        }) catch |err| {
            db.recordEpgRefreshError(@errorName(err)) catch {};
            self.finishFailure(@errorName(err));
            return;
        };

        self.mutex.lockUncancelable(self.io);
        self.state.checked = summary.checked;
        self.state.locked_muxes = summary.locked;
        self.state.status = if (summary.cancelled) .cancelled else .complete;
        const stored = self.state.events_stored;
        self.mutex.unlock(self.io);
        log.info("guide refresh {s} in {f}: {d} of {d} multiplex(es) locked, {d} programme(s) stored", .{
            if (summary.cancelled) "cancelled" else "finished",
            logging.duration(std.Io.Clock.awake.now(self.io).toMilliseconds() - started_ms),
            summary.locked,
            summary.checked,
            stored,
        });
        if (!summary.cancelled and summary.checked > 0 and summary.locked == 0) {
            log.warn("the guide refresh locked no multiplexes: check the aerial and tuner", .{});
        }
    }

    fn finishFailure(self: *Manager, message: []const u8) void {
        log.warn("guide refresh failed: {s}", .{message});
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const length = @min(message.len, self.state.error_message.len);
        @memcpy(self.state.error_message[0..length], message[0..length]);
        self.state.error_len = @intCast(length);
        self.state.status = .failed;
    }
};

/// The refresh worker's context, handed to the collector's callbacks. It pairs
/// the manager with the connection those callbacks store through.
const Run = struct {
    manager: *Manager,
    db: database.Database,

    fn onProgress(context: ?*anyopaque, progress: dvb.EpgProgress) bool {
        const self: *Run = @ptrCast(@alignCast(context orelse return false));
        self.manager.mutex.lockUncancelable(self.manager.io);
        defer self.manager.mutex.unlock(self.manager.io);
        if (self.manager.cancel_requested or self.manager.state.status != .running) return false;
        self.manager.state.checked = progress.checked;
        self.manager.state.current_frequency_hz = progress.frequency_hz;
        return true;
    }

    /// A batch that cannot be stored is reported and dropped rather than
    /// failing the run: the remaining multiplexes are still worth reading, and
    /// the error is durable on the source row.
    fn onEvents(context: ?*anyopaque, events: []const psi.EitEvent) u32 {
        const self: *Run = @ptrCast(@alignCast(context orelse return 0));
        const stored = self.db.upsertBroadcastEitEvents(events) catch |err| {
            log.warn("unable to store {d} EIT events: {s}", .{ events.len, @errorName(err) });
            self.db.recordEpgRefreshError(@errorName(err)) catch {};
            return 0;
        };
        self.manager.mutex.lockUncancelable(self.manager.io);
        defer self.manager.mutex.unlock(self.manager.io);
        self.manager.state.events_stored += stored;
        return stored;
    }
};

/// The multiplexes worth revisiting: the selected transmitter plan narrowed to
/// the ones a scan has actually received. Tuning the whole plan would spend the
/// dwell on frequencies already known to carry nothing here. An installation
/// that has never scanned has nothing to narrow by, so it gets the full plan.
pub fn receivedPlan(db: database.Database) !dvb.ScanPlan {
    const selected = try scan.selectedPlan(db);
    const known = try db.listMultiplexes();
    defer {
        for (known) |item| item.deinit(db.allocator);
        db.allocator.free(known);
    }
    if (known.len == 0) return selected;

    var narrowed = dvb.ScanPlan{};
    for (selected.slice()) |target| {
        for (known) |item| {
            if (item.frequency_hz != target.frequency_hz) continue;
            if (!std.mem.eql(u8, item.delivery_system, dvb.deliverySystemName(target.delivery_system))) continue;
            try narrowed.appendUnique(target);
            break;
        }
    }
    return if (narrowed.len == 0) selected else narrowed;
}

/// Starts owed grabs without an operator present. Polling once a minute is
/// enough for a schedule expressed in whole minutes and keeps the wake-up cost
/// negligible; the alternative, sleeping until the next due time, would have to
/// be recomputed every time the operator changed the schedule.
pub const Scheduler = struct {
    const tick_seconds: u16 = 60;

    allocator: std.mem.Allocator,
    io: std.Io,
    data_dir: []const u8,
    refreshes: *Manager,
    scans: *scan.Manager,
    mutex: std.Io.Mutex = .init,
    running: bool = false,
    worker: ?std.Thread = null,
    /// The last problem `tick` reported, so a condition that lasts (every
    /// tuner busy with recordings, no transmitter chosen) is logged once
    /// rather than every minute. Only touched by the worker thread.
    reported: ?[]const u8 = null,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, data_dir: []const u8, refreshes: *Manager, scans: *scan.Manager) Scheduler {
        return .{ .allocator = allocator, .io = io, .data_dir = data_dir, .refreshes = refreshes, .scans = scans };
    }

    pub fn start(self: *Scheduler) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.running) return;
        self.running = true;
        self.worker = try std.Thread.spawn(.{}, workerMain, .{self});
    }

    pub fn deinit(self: *Scheduler) void {
        self.mutex.lockUncancelable(self.io);
        self.running = false;
        const worker = self.worker;
        self.worker = null;
        self.mutex.unlock(self.io);
        if (worker) |thread| thread.join();
    }

    fn workerMain(self: *Scheduler) void {
        const db = database.Database.init(self.allocator, self.io, self.data_dir) catch |err| {
            log.err("EPG scheduler could not open the database, unattended collection is disabled: {s}", .{@errorName(err)});
            return;
        };
        defer db.deinit();
        while (self.isRunning()) {
            // Slept a second at a time so shutdown does not wait out a whole
            // tick before the process can exit.
            var slept: u16 = 0;
            while (slept < tick_seconds) : (slept += 1) {
                if (!self.isRunning()) return;
                std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(1000), .awake) catch return;
            }
            if (!self.isRunning()) return;
            self.tick(db);
        }
    }

    fn isRunning(self: *Scheduler) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.running;
    }

    fn tick(self: *Scheduler, db: database.Database) void {
        if (self.refreshes.snapshot().status == .running) return;
        // A scan re-reads EIT as part of its own service pass and wants every
        // free tuner while it does. Let it finish; the grab stays due.
        if (self.scans.snapshot().status == .running) return;

        const schedule = db.epgRefreshSchedule() catch |err| {
            self.reportOnce(.warn, "unable to read the guide refresh schedule: {s}", .{@errorName(err)});
            return;
        };
        defer schedule.deinit(self.allocator);
        if (schedule.mode == .off or !schedule.due) {
            // Nothing is due, so whatever was reported has passed; the next
            // due refresh reports its own problems afresh.
            self.reported = null;
            return;
        }

        const targets = receivedPlan(db) catch |err| {
            self.reportOnce(.warn, "unable to build the scheduled guide refresh plan: {s}", .{@errorName(err)});
            return;
        };
        if (targets.len == 0) {
            self.reportOnce(.warn, "a scheduled guide refresh is due, but no transmitter is selected; choose one in Settings", .{});
            return;
        }
        // The slot is only claimed once the run is under way. A refusal here is
        // usually a busy tuner, and that is worth retrying on the next tick
        // rather than writing off the whole day.
        self.refreshes.start(targets, .scheduled) catch |err| switch (err) {
            error.NoAvailableTuner => {
                self.reportOnce(.info, "a scheduled guide refresh is due but every tuner is busy; it will start when one is free", .{});
                return;
            },
            else => {
                self.reportOnce(.warn, "unable to start the scheduled guide refresh: {s}", .{@errorName(err)});
                return;
            },
        };
        self.reported = null;
        db.markEpgRefreshStarted() catch |err| {
            log.warn("unable to record the guide refresh start time: {s}", .{@errorName(err)});
        };
    }

    /// Log a scheduler problem the first time it appears. `format` identifies
    /// it: a different problem, or the same one after a successful start, is
    /// logged again.
    fn reportOnce(self: *Scheduler, comptime level: std.log.Level, comptime format: []const u8, args: anytype) void {
        if (self.reported) |previous| if (previous.ptr == format.ptr) return;
        self.reported = format;
        switch (level) {
            .err => log.err(format, args),
            .warn => log.warn(format, args),
            .info => log.info(format, args),
            .debug => log.debug(format, args),
        }
    }
};

test "a refresh manager can be constructed and torn down without a worker" {
    var tuners = tuner.Manager.init(std.testing.io);
    var muxes = mux_control.Manager.init(std.testing.io, &tuners);
    defer muxes.deinit();
    var manager = Manager.init(std.testing.io, "/tmp", &muxes);
    manager.deinit();
    try std.testing.expectEqual(Status.idle, manager.snapshot().status);
}

test "cancelling an idle refresh is not an error and does not arm the flag" {
    var tuners = tuner.Manager.init(std.testing.io);
    var muxes = mux_control.Manager.init(std.testing.io, &tuners);
    defer muxes.deinit();
    var manager = Manager.init(std.testing.io, "/tmp", &muxes);
    defer manager.deinit();
    try std.testing.expect(!manager.requestCancel());
    try std.testing.expect(!manager.cancel_requested);
}

test "a refresh with nothing selected is refused before a tuner is taken" {
    var tuners = tuner.Manager.init(std.testing.io);
    var muxes = mux_control.Manager.init(std.testing.io, &tuners);
    defer muxes.deinit();
    var manager = Manager.init(std.testing.io, "/tmp", &muxes);
    defer manager.deinit();
    try std.testing.expectError(error.NoSelectedTransmitters, manager.start(.{}, .scheduled));
    try std.testing.expectEqual(Status.idle, manager.snapshot().status);
}

test "a refusal leaves the previous run's result on screen" {
    var tuners = tuner.Manager.init(std.testing.io);
    var muxes = mux_control.Manager.init(std.testing.io, &tuners);
    defer muxes.deinit();
    var manager = Manager.init(std.testing.io, "/tmp", &muxes);
    defer manager.deinit();
    manager.state = .{ .status = .complete, .checked = 6, .total = 6, .locked_muxes = 6, .events_stored = 4210 };

    // No frontend has been reconciled, so there is nothing to acquire.
    var targets = dvb.ScanPlan{};
    try targets.appendUnique(.{ .label = "C22", .frequency_hz = 482_000_000, .delivery_system = dvb.sys_dvbt, .code_rate_hp = 2, .modulation = 3, .transmission_mode = 1, .guard_interval = 0 });
    try std.testing.expectError(error.NoAvailableTuner, manager.start(targets, .manual));

    const state = manager.snapshot();
    try std.testing.expectEqual(Status.complete, state.status);
    try std.testing.expectEqual(@as(u32, 4210), state.events_stored);
}
