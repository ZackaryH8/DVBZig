const std = @import("std");
const thread_name = @import("../thread_name.zig");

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
    /// Counts runs, so an observer can tell a new failure from one it has
    /// already dealt with.
    run: u32 = 0,

    pub fn errorMessage(self: *const State) []const u8 {
        return self.error_message[0..self.error_len];
    }
};

const Todo = std.StaticBitSet(dvb.max_scan_targets);

/// Re-reads the broadcast schedule from multiplexes that are already known to
/// be receivable. Like the scanner, one run at a time, and the state is fixed-size
/// so an HTTP status route can snapshot it mid-run. A run spreads the
/// multiplexes over every idle tuner, and gives up all but one of them to
/// viewers who need one.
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
    /// What is left of the plan, and which tuners have failed this run.
    todo: Todo = .initEmpty(),
    tried: tuner.Manager.Tried = .initEmpty(),
    removed: u32 = 0,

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
        const run = self.state.run +% 1;
        self.state = .{ .status = .running, .trigger = trigger, .total = plan.len, .run = run };
        self.cancel_requested = false;
        self.plan = plan;
        self.todo = .initEmpty();
        for (0..plan.len) |index| self.todo.set(index);
        self.tried = .initEmpty();
        self.removed = 0;
        self.lease = lease;
        self.worker = std.Thread.spawn(.{}, workerMain, .{self}) catch |err| {
            self.muxes.release(lease);
            self.lease = null;
            self.state = .{ .status = .failed, .trigger = trigger, .run = run };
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
        thread_name.set("epg-refresh", .{});
        const started_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
        self.mutex.lockUncancelable(self.io);
        const lease = self.lease;
        self.mutex.unlock(self.io);
        var active_lease: ?mux_control.Manager.JobLease = lease orelse {
            self.finishFailure("NoRefreshLease");
            return;
        };
        defer {
            if (active_lease) |held| self.muxes.release(held);
            self.mutex.lockUncancelable(self.io);
            self.lease = null;
            self.mutex.unlock(self.io);
        }

        // Extra tuners are only a speed-up: take what is idle, and go on
        // without any that cannot start.
        var helpers: [dvb.max_scan_targets]std.Thread = undefined;
        var helper_count: usize = 0;
        while (helper_count + 1 < self.plan.len) {
            const extra = self.muxes.acquireIdle(&.initEmpty()) orelse break;
            self.muxes.countYieldable(.taken);
            helpers[helper_count] = std.Thread.spawn(.{}, helperMain, .{ self, extra }) catch {
                self.muxes.countYieldable(.released);
                self.muxes.release(extra);
                break;
            };
            helper_count += 1;
            log.info("adapter{d}/frontend{d} is helping with the guide refresh", .{ extra.adapter_index, extra.frontend_index });
        }

        var outcome = self.collect(&active_lease, .main);
        for (helpers[0..helper_count]) |thread| thread.join();
        // A helper may have handed back its multiplex after this worker ran
        // out of them, or left tuners free that this one can go on with.
        while (outcome != .cancelled and self.remaining() > 0) {
            if (active_lease == null) active_lease = self.acquireNext() orelse break;
            const before = self.remaining();
            outcome = self.collect(&active_lease, .main);
            // Nothing left that this tuner can receive, or a failure that is
            // not the tuner's.
            if (self.remaining() >= before and active_lease != null) break;
        }
        // This worker's tuner failed, but the helpers read everything.
        if (outcome == .failed and self.remaining() == 0) outcome = .done;
        if (outcome == .failed) {
            // Every tuner has had its turn.
            self.mutex.lockUncancelable(self.io);
            const message = self.state.error_message;
            const length = self.state.error_len;
            self.mutex.unlock(self.io);
            if (database.Database.init(std.heap.c_allocator, self.io, self.data_dir)) |db| {
                defer db.deinit();
                db.recordEpgRefreshError(message[0..length]) catch {};
            } else |_| {}
            self.finishFailure(message[0..length]);
            return;
        }

        self.mutex.lockUncancelable(self.io);
        // Multiplexes no tuner here can receive are done with too.
        if (outcome == .done) self.state.checked = self.state.total;
        self.state.error_len = 0;
        self.state.status = if (outcome == .cancelled) .cancelled else .complete;
        const final = self.state;
        const removed = self.removed;
        self.mutex.unlock(self.io);
        log.info("guide refresh {s} in {f}: {d} of {d} multiplex(es) locked, {d} programme(s) stored, {d} no longer scheduled removed", .{
            if (outcome == .cancelled) "cancelled" else "finished",
            logging.duration(std.Io.Clock.awake.now(self.io).toMilliseconds() - started_ms),
            final.locked_muxes,
            final.total,
            final.events_stored,
            removed,
        });
        if (outcome == .done and final.locked_muxes == 0) {
            log.warn("the guide refresh locked no multiplexes: check the aerial and tuner", .{});
        }
    }

    const Role = enum { main, helper };
    const Outcome = enum { done, cancelled, yielded, failed };

    fn helperMain(self: *Manager, lease: mux_control.Manager.JobLease) void {
        thread_name.set("epg-helper", .{});
        var active: ?mux_control.Manager.JobLease = lease;
        _ = self.collect(&active, .helper);
        if (active) |held| self.muxes.release(held);
        self.muxes.countYieldable(.released);
    }

    /// Read multiplexes from the shared list until none is left that the tuner
    /// can receive. A tuner that fails is released and not used again this
    /// run; its multiplex goes back on the list. The main worker then moves to
    /// the next free tuner, and fails when there is none. A helper just stops.
    fn collect(self: *Manager, active_lease: *?mux_control.Manager.JobLease, role: Role) Outcome {
        // Each worker owns its connection. Events are stored multiplex by
        // multiplex as they arrive, so a run that is cancelled part way
        // through still keeps the schedule it already read.
        const db = database.Database.init(std.heap.c_allocator, self.io, self.data_dir) catch |err| {
            self.noteError(err);
            return .failed;
        };
        defer db.deinit();
        var run = Run{ .manager = self, .db = db, .role = role };
        defer {
            self.mutex.lockUncancelable(self.io);
            self.removed += run.removed;
            self.mutex.unlock(self.io);
        }
        while (active_lease.*) |held| {
            if (self.cancelRequested()) return .cancelled;
            if (self.muxes.tuners.snapshot(held.adapter_index, held.frontend_index).mode == .disabled) {
                self.muxes.release(held);
                active_lease.* = null;
                if (role == .helper) return .yielded;
                active_lease.* = self.acquireNext() orelse {
                    self.noteError(error.TunerDisabled);
                    return .failed;
                };
                continue;
            }
            const index = self.takeTarget(self.muxes.tuners.snapshot(held.adapter_index, held.frontend_index).dvbt2) orelse return .done;
            var summary = dvb.EpgSummary{ .total = 1 };
            dvb.refreshEpgOnFrontend(std.heap.c_allocator, self.io, held.adapter_index, held.frontend_index, self.plan.slice()[index..][0..1], .{
                .context = &run,
                .on_progress = Run.onProgress,
                .on_events = Run.onEvents,
                .on_authorities = Run.onAuthorities,
                .on_segments = Run.onSegments,
            }, &summary) catch |err| {
                self.returnTarget(index);
                self.noteError(err);
                self.mutex.lockUncancelable(self.io);
                self.tried.set(tuner.Manager.triedIndex(held));
                self.mutex.unlock(self.io);
                self.muxes.release(held);
                active_lease.* = null;
                self.muxes.noteOpenFailure(held.adapter_index, held.frontend_index, err);
                if (self.cancelRequested()) return .cancelled;
                if (role == .main) active_lease.* = self.acquireNext();
                if (active_lease.*) |next| {
                    log.warn("adapter{d}/frontend{d} could not collect the guide ({s}); continuing on adapter{d}/frontend{d}", .{ held.adapter_index, held.frontend_index, @errorName(err), next.adapter_index, next.frontend_index });
                    continue;
                }
                log.warn("adapter{d}/frontend{d} could not collect the guide ({s})", .{ held.adapter_index, held.frontend_index, @errorName(err) });
                return .failed;
            };
            if (summary.cancelled) {
                self.returnTarget(index);
                if (!run.yielded) return .cancelled;
                log.info("the guide refresh gave adapter{d}/frontend{d} up to a viewer", .{ held.adapter_index, held.frontend_index });
                return .yielded;
            }
            self.mutex.lockUncancelable(self.io);
            self.state.checked += 1;
            self.state.locked_muxes += summary.locked;
            self.mutex.unlock(self.io);
        }
        return .failed;
    }

    fn acquireNext(self: *Manager) ?mux_control.Manager.JobLease {
        self.mutex.lockUncancelable(self.io);
        const tried = self.tried;
        self.mutex.unlock(self.io);
        return self.muxes.acquireScanExcept(&tried);
    }

    /// The next multiplex on the list that the tuner can receive.
    fn takeTarget(self: *Manager, dvbt2: bool) ?usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var indexes = self.todo.iterator(.{});
        while (indexes.next()) |index| {
            if (!dvbt2 and self.plan.slice()[index].delivery_system == dvb.sys_dvbt2) continue;
            self.todo.unset(index);
            return index;
        }
        return null;
    }

    fn returnTarget(self: *Manager, index: usize) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.todo.set(index);
    }

    fn remaining(self: *Manager) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.todo.count();
    }

    /// Kept for if the run fails as a whole; it may yet succeed.
    fn noteError(self: *Manager, err: anyerror) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const message = @errorName(err);
        const length = @min(message.len, self.state.error_message.len);
        @memcpy(self.state.error_message[0..length], message[0..length]);
        self.state.error_len = @intCast(length);
    }

    fn cancelRequested(self: *Manager) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.cancel_requested;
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
    role: Manager.Role,
    /// Stopped because a viewer needed the tuner.
    yielded: bool = false,
    /// Programmes taken out because the broadcaster dropped or moved them.
    removed: u32 = 0,

    fn onProgress(context: ?*anyopaque, progress: dvb.EpgProgress) bool {
        const self: *Run = @ptrCast(@alignCast(context orelse return false));
        self.manager.mutex.lockUncancelable(self.manager.io);
        defer self.manager.mutex.unlock(self.manager.io);
        if (self.manager.cancel_requested or self.manager.state.status != .running) return false;
        if (self.role == .helper and self.manager.muxes.takeYieldRequest()) {
            self.yielded = true;
            return false;
        }
        self.manager.state.current_frequency_hz = progress.frequency_hz;
        return true;
    }

    /// A batch that cannot be stored is reported and dropped rather than
    /// failing the run: the remaining multiplexes are still worth reading, and
    /// the error is durable on the source row.
    fn onEvents(context: ?*anyopaque, events: []const psi.EitEvent) ?u32 {
        const self: *Run = @ptrCast(@alignCast(context orelse return null));
        const stored = self.db.upsertBroadcastEitEvents(events) catch |err| {
            log.warn("unable to store {d} EIT events: {s}", .{ events.len, @errorName(err) });
            self.db.recordEpgRefreshError(@errorName(err)) catch {};
            return null;
        };
        self.manager.mutex.lockUncancelable(self.manager.io);
        defer self.manager.mutex.unlock(self.manager.io);
        self.manager.state.events_stored += stored;
        return stored;
    }

    fn onAuthorities(context: ?*anyopaque, authorities: []const psi.EitSchedule.Authority) void {
        const self: *Run = @ptrCast(@alignCast(context orelse return));
        self.db.setDefaultAuthorities(authorities) catch |err| {
            log.warn("unable to store CRID authorities: {s}", .{@errorName(err)});
        };
    }

    /// Failing here leaves outdated programmes behind, not a gap, so the run
    /// goes on.
    fn onSegments(context: ?*anyopaque, segments: []const psi.EitSchedule.Segment) void {
        const self: *Run = @ptrCast(@alignCast(context orelse return));
        self.removed += self.db.removeDroppedProgrammes(segments) catch |err| {
            log.warn("unable to remove programmes that are no longer scheduled: {s}", .{@errorName(err)});
            return;
        };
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

/// When to try again after a failed grab. A grab claims its slot as it starts,
/// so without this one busy moment would leave the guide a whole day older.
/// The waits grow so a tuner that stays busy is not asked for every minute,
/// and stop growing at an hour so the guide recovers soon after it is free.
const Retry = struct {
    const delays_minutes = [_]u8{ 5, 15, 30, 60 };

    failures: u8 = 0,
    at: ?i64 = null,
    seen_run: u32 = 0,

    /// Take in the latest run. Answers the wait when it is a new failure.
    fn observe(self: *Retry, state: State, now: i64) ?i64 {
        if (state.run == self.seen_run) return null;
        switch (state.status) {
            .idle, .running => return null,
            // Cancelling is the operator's decision; don't overrule it.
            .complete, .cancelled => {
                self.* = .{ .seen_run = state.run };
                return null;
            },
            .failed => {
                self.seen_run = state.run;
                self.failed(now);
                return self.at.? - now;
            },
        }
    }

    fn failed(self: *Retry, now: i64) void {
        const delay = delays_minutes[@min(self.failures, delays_minutes.len - 1)];
        self.failures +|= 1;
        self.at = now + @as(i64, delay) * 60;
    }

    fn due(self: Retry, now: i64) bool {
        return if (self.at) |at| now >= at else false;
    }
};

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
    /// Only touched by the worker thread.
    retry: Retry = .{},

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
        thread_name.set("epg-schedule", .{});
        const db = database.Database.init(self.allocator, self.io, self.data_dir) catch |err| {
            log.err("EPG scheduler could not open the database, unattended collection is disabled: {s}", .{@errorName(err)});
            return;
        };
        defer db.deinit();
        // A restart forgets the failed run but not that it failed.
        if (db.epgLastRefreshFailed() catch false) self.retry.failed(self.nowSeconds());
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
        const last = self.refreshes.snapshot();
        if (last.status == .running) return;
        if (self.retry.observe(last, self.nowSeconds())) |delay_seconds| {
            log.info("the guide refresh will be tried again in {d} minutes", .{@divTrunc(delay_seconds, 60)});
        }
        // A scan re-reads EIT as part of its own service pass and wants every
        // free tuner while it does. Let it finish; the grab stays due.
        if (self.scans.snapshot().status == .running) return;

        const schedule = db.epgRefreshSchedule() catch |err| {
            self.reportOnce(.warn, "unable to read the guide refresh schedule: {s}", .{@errorName(err)});
            return;
        };
        defer schedule.deinit(self.allocator);
        const retry_due = self.retry.due(self.nowSeconds());
        if (schedule.mode == .off or (!schedule.due and !retry_due)) {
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

    fn nowSeconds(self: *Scheduler) i64 {
        return std.Io.Clock.awake.now(self.io).toSeconds();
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

test "a failed grab is retried after growing waits, until one completes" {
    var retry = Retry{};
    var now: i64 = 1000;
    for ([_]i64{ 5, 15, 30, 60, 60 }, 1..) |minutes, run| {
        const state = State{ .status = .failed, .run = @intCast(run) };
        try std.testing.expectEqual(@as(?i64, minutes * 60), retry.observe(state, now));
        // The same failure seen on later ticks must not push the retry back.
        try std.testing.expectEqual(@as(?i64, null), retry.observe(state, now + 60));
        try std.testing.expect(!retry.due(now + minutes * 60 - 1));
        now += minutes * 60;
        try std.testing.expect(retry.due(now));
    }
    try std.testing.expectEqual(@as(?i64, null), retry.observe(.{ .status = .complete, .run = 6 }, now));
    try std.testing.expect(!retry.due(now + 86_400));
    try std.testing.expectEqual(@as(?i64, 300), retry.observe(.{ .status = .failed, .run = 7 }, now));
}

test "a cancelled grab is not retried" {
    var retry = Retry{};
    _ = retry.observe(.{ .status = .failed, .run = 1 }, 0);
    _ = retry.observe(.{ .status = .cancelled, .run = 2 }, 400);
    try std.testing.expect(!retry.due(86_400));
}

test "a DVB-T tuner is never handed a DVB-T2 multiplex" {
    var tuners = tuner.Manager.init(std.testing.io);
    var muxes = mux_control.Manager.init(std.testing.io, &tuners);
    defer muxes.deinit();
    var manager = Manager.init(std.testing.io, "/tmp", &muxes);
    defer manager.deinit();
    const base = dvb.ScanTarget{ .label = "", .frequency_hz = 530_000_000, .delivery_system = dvb.sys_dvbt2, .code_rate_hp = 2, .modulation = 3, .transmission_mode = 1, .guard_interval = 0 };
    var dvbt = base;
    dvbt.delivery_system = dvb.sys_dvbt;
    dvbt.frequency_hz = 482_000_000;
    try manager.plan.appendUnique(base);
    try manager.plan.appendUnique(dvbt);
    manager.todo.set(0);
    manager.todo.set(1);
    try std.testing.expectEqual(@as(?usize, 1), manager.takeTarget(false));
    try std.testing.expectEqual(@as(?usize, null), manager.takeTarget(false));
    try std.testing.expectEqual(@as(?usize, 0), manager.takeTarget(true));
    manager.returnTarget(1);
    try std.testing.expectEqual(@as(usize, 1), manager.remaining());
    try std.testing.expectEqual(@as(?usize, 1), manager.takeTarget(true));
}
