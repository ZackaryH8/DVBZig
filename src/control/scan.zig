const std = @import("std");
const thread_name = @import("../thread_name.zig");

const log = std.log.scoped(.scan);
const logging = @import("../log.zig");
const database = @import("../db.zig");
const dvb = @import("../dvb.zig");
const transmitters = @import("../dvb/uk_transmitters.zig");
const mux_control = @import("mux_manager.zig");

/// The operator's transmitter selection and hand-added muxes, resolved to
/// tuning targets, without the ones switched off. Everything that decides
/// whether a service can be scanned, tuned or published goes through this,
/// so a switched-off mux is gone everywhere at once. The connection is passed
/// in rather than reached through the HTTP application: the scheduler runs on
/// its own thread and owns its own connection.
pub fn selectedPlan(db: database.Database) !dvb.ScanPlan {
    const entries = try planEntries(db);
    var plan = dvb.ScanPlan{};
    for (entries.slice()) |entry| if (entry.enabled) try plan.appendUnique(entry.target);
    return plan;
}

pub const PlanEntry = struct {
    target: dvb.ScanTarget,
    /// Set for a mux added by hand.
    manual_id: ?u32 = null,
    enabled: bool = true,
};

pub const PlanEntries = struct {
    values: [dvb.max_scan_targets]PlanEntry = undefined,
    len: u8 = 0,

    pub fn slice(self: *const PlanEntries) []const PlanEntry {
        return self.values[0..self.len];
    }
};

/// Every target the operator has configured, switched off or not, in plan
/// order: the first site, the second, then muxes added by hand.
pub fn planEntries(db: database.Database) !PlanEntries {
    const preferences = try db.appSettings();
    defer preferences.deinit(db.allocator);
    var sites = dvb.ScanPlan{};
    if (preferences.transmitter_site_one_key) |key| try transmitters.appendSiteTargets(&sites, key);
    if (preferences.transmitter_site_two_key) |key| try transmitters.appendSiteTargets(&sites, key);

    const disabled = try db.listDisabledScanTargets();
    defer {
        for (disabled) |item| item.deinit(db.allocator);
        db.allocator.free(disabled);
    }
    const manual = try db.listManualMultiplexes();
    defer {
        for (manual) |item| item.deinit(db.allocator);
        db.allocator.free(manual);
    }

    var entries = PlanEntries{};
    for (sites.slice()) |target| {
        entries.values[entries.len] = .{ .target = target, .enabled = !isDisabled(disabled, target) };
        entries.len += 1;
    }
    for (manual) |item| {
        const target = manualTarget(item) orelse continue;
        var duplicate = false;
        for (entries.slice()) |entry| {
            if (entry.target.frequency_hz == target.frequency_hz and entry.target.delivery_system == target.delivery_system) duplicate = true;
        }
        if (duplicate) continue;
        if (entries.len == entries.values.len) {
            log.warn("the scan plan is full; the mux at {d} Hz added by hand is left out", .{item.frequency_hz});
            break;
        }
        entries.values[entries.len] = .{ .target = target, .manual_id = item.id, .enabled = !isDisabled(disabled, target) };
        entries.len += 1;
    }
    return entries;
}

fn isDisabled(disabled: []const database.scan_targets.ScanTargetKey, target: dvb.ScanTarget) bool {
    for (disabled) |item| {
        if (item.frequency_hz == target.frequency_hz and std.mem.eql(u8, item.delivery_system, dvb.deliverySystemName(target.delivery_system))) return true;
    }
    return false;
}

/// UK UHF channel names, so a hand-added mux gets the same kind of label as
/// the transmitter table's. Labels must be static: plans are copied by value
/// between threads.
const uhf_labels = blk: {
    @setEvalBranchQuota(100_000);
    var labels: [49][]const u8 = undefined;
    for (&labels, 21..) |*label, number| label.* = std.fmt.comptimePrint("C{d}", .{number});
    break :blk labels;
};

pub fn manualLabel(frequency_hz: u32) []const u8 {
    // UK UHF channel N is centred on 306 + 8N MHz; offsets of 167 kHz exist.
    if (frequency_hz < 470_000_000 or frequency_hz > 862_000_000) return "Manual";
    const number = (frequency_hz - 306_000_000 + 4_000_000) / 8_000_000;
    if (number < 21 or number > 69) return "Manual";
    const centre: i64 = 306_000_000 + @as(i64, number) * 8_000_000;
    if (@abs(@as(i64, frequency_hz) - centre) > 200_000) return "Manual";
    return uhf_labels[number - 21];
}

fn manualTarget(item: database.ManualMultiplex) ?dvb.ScanTarget {
    const system: u8 = if (std.mem.eql(u8, item.delivery_system, "DVB-T"))
        dvb.sys_dvbt
    else if (std.mem.eql(u8, item.delivery_system, "DVB-T2"))
        dvb.sys_dvbt2
    else
        return null;
    return .{
        .label = manualLabel(item.frequency_hz),
        .frequency_hz = item.frequency_hz,
        .bandwidth_hz = item.bandwidth_hz,
        .delivery_system = system,
        .code_rate_hp = dvb.uapi.fec_auto,
        .modulation = dvb.uapi.qam_auto,
        .transmission_mode = dvb.uapi.transmission_mode_auto,
        .guard_interval = dvb.uapi.guard_interval_auto,
        .stream_id = if (system == dvb.sys_dvbt2) item.plp_id else null,
    };
}

test "hand-added muxes are labelled with their UHF channel" {
    try std.testing.expectEqualStrings("C22", manualLabel(482_000_000));
    try std.testing.expectEqualStrings("C21", manualLabel(474_167_000));
    try std.testing.expectEqualStrings("C69", manualLabel(858_000_000));
    try std.testing.expectEqualStrings("Manual", manualLabel(485_000_000));
    try std.testing.expectEqualStrings("Manual", manualLabel(200_000_000));
}

pub const Status = enum { idle, running, complete, cancelled, failed };

pub const State = struct {
    status: Status = .idle,
    postcode: [16]u8 = @splat(0),
    postcode_len: u8 = 0,
    checked: u8 = 0,
    total: u8 = 0,
    locked_muxes: u8 = 0,
    phase: ?dvb.ScanPhase = null,
    services_checked: u8 = 0,
    services_total: u8 = 0,
    current_frequency_hz: u32 = 0,
    /// What the completed scan stored, so the operator can see a thin result
    /// (services without channel numbers, multiplexes whose tables never
    /// completed) instead of discovering it later as missing Plex channels.
    services_found: u16 = 0,
    services_without_lcn: u16 = 0,
    services_newly_stale: u16 = 0,
    incomplete_multiplexes: u8 = 0,
    error_message: [96]u8 = @splat(0),
    error_len: u8 = 0,

    pub fn postcodeHint(self: *const State) []const u8 {
        return self.postcode[0..self.postcode_len];
    }

    pub fn errorMessage(self: *const State) []const u8 {
        return self.error_message[0..self.error_len];
    }
};

/// A single scanner protects the frontend from concurrent retunes. Its state
/// is deliberately fixed-size so the HTTP status route can safely snapshot it
/// while a worker is running.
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

    pub fn init(allocator: std.mem.Allocator, io: std.Io, data_dir: []const u8, muxes: *mux_control.Manager) Manager {
        _ = allocator;
        return .{ .io = io, .data_dir = data_dir, .muxes = muxes };
    }

    pub fn deinit(self: *Manager) void {
        self.mutex.lockUncancelable(self.io);
        self.cancel_requested = true;
        const worker = self.worker;
        self.mutex.unlock(self.io);
        if (worker) |thread| thread.join();
    }

    pub fn start(self: *Manager, postcode: []const u8, plan: dvb.ScanPlan) !void {
        // The postcode is only a label recorded with the scan; a scan needs
        // the transmitter plan, not a postcode, so an empty one is fine.
        if (postcode.len > 0 and !validPostcodeHint(postcode)) return error.InvalidPostcode;
        if (plan.len == 0) return error.NoSelectedTransmitters;
        self.mutex.lockUncancelable(self.io);
        if (self.state.status == .running) {
            self.mutex.unlock(self.io);
            return error.ScanAlreadyRunning;
        }
        const previous_worker = self.worker;
        self.worker = null;
        self.mutex.unlock(self.io);
        if (previous_worker) |thread| thread.join();

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.state = .{ .status = .running, .total = plan.len };
        @memcpy(self.state.postcode[0..postcode.len], postcode);
        self.state.postcode_len = @intCast(postcode.len);
        self.cancel_requested = false;
        self.plan = plan;
        const lease = self.muxes.acquireScan() orelse {
            self.state = .{ .status = .idle };
            log.warn("a channel scan was requested but every tuner is busy", .{});
            return error.NoAvailableTuner;
        };
        self.lease = lease;
        log.info("channel scan started on adapter{d}/frontend{d} across {d} multiplex(es)", .{ lease.adapter_index, lease.frontend_index, plan.len });
        self.worker = std.Thread.spawn(.{}, workerMain, .{self}) catch |err| {
            // Leaving the state `running` here made every later scan report
            // "already running" until a restart.
            self.muxes.release(lease);
            self.lease = null;
            self.state = .{ .status = .failed };
            const message = "unable to start the scan worker";
            @memcpy(self.state.error_message[0..message.len], message);
            self.state.error_len = message.len;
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
        thread_name.set("scan", .{});
        const started_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
        self.mutex.lockUncancelable(self.io);
        const lease = self.lease;
        self.mutex.unlock(self.io);
        const active_lease = lease orelse {
            self.finishFailure("NoScanLease");
            return;
        };
        defer {
            self.muxes.release(active_lease);
            self.mutex.lockUncancelable(self.io);
            self.lease = null;
            self.mutex.unlock(self.io);
        }
        const summary = dvb.scanUkUhfOnFrontend(std.heap.c_allocator, self.io, active_lease.adapter_index, active_lease.frontend_index, self.plan.slice(), .{
            .context = self,
            .on_progress = onProgress,
        }) catch |err| {
            self.finishFailure(@errorName(err));
            return;
        };
        defer {
            var released = summary;
            released.deinit(std.heap.c_allocator);
        }
        if (summary.cancelled) {
            self.mutex.lockUncancelable(self.io);
            self.state.status = .cancelled;
            self.mutex.unlock(self.io);
            log.info("channel scan cancelled after {f}; {d} of {d} multiplex(es) checked, nothing saved", .{ elapsedSince(self.io, started_ms), summary.checked, summary.total });
            return;
        }
        const totals = self.persistResults(summary) catch |err| {
            self.finishFailure(@errorName(err));
            return;
        };
        self.mutex.lockUncancelable(self.io);
        self.state.services_found = totals.services;
        self.state.services_without_lcn = totals.without_lcn;
        self.state.services_newly_stale = totals.newly_stale;
        self.state.incomplete_multiplexes = totals.incomplete;
        self.state.checked = summary.checked;
        self.state.locked_muxes = summary.result_count;
        self.state.status = .complete;
        self.mutex.unlock(self.io);
        log.info("channel scan finished in {f}: {d} of {d} multiplex(es) locked, {d} service(s) found ({d} without a channel number, {d} no longer broadcast)", .{
            elapsedSince(self.io, started_ms),
            summary.result_count,
            summary.checked,
            totals.services,
            totals.without_lcn,
            totals.newly_stale,
        });
        if (summary.result_count == 0) {
            log.warn("the scan locked no multiplexes: check the aerial connection and that the selected transmitter is the one the aerial points at", .{});
        } else if (totals.incomplete > 0) {
            log.warn("{d} multiplex(es) locked but did not deliver complete service tables; a weak signal is the usual cause", .{totals.incomplete});
        }
    }

    const Totals = struct { services: u16 = 0, without_lcn: u16 = 0, newly_stale: u16 = 0, incomplete: u8 = 0 };

    fn persistResults(self: *Manager, summary: dvb.ScanSummary) !Totals {
        // The worker uses its own SQLite connection. This avoids sharing an
        // HTTP-request connection across threads and makes completed scans
        // durable even if the browser disconnects before its next poll.
        const db = try database.Database.init(std.heap.c_allocator, self.io, self.data_dir);
        defer db.deinit();
        var totals = Totals{};
        for (summary.results[0..summary.result_count]) |result| {
            const stats = try db.upsertDiscoveredServices(.{
                .frequency_hz = result.frequency_hz,
                .bandwidth_hz = result.bandwidth_hz,
                .delivery_system = dvb.deliverySystemName(result.delivery_system),
                .name = result.label,
                .transmitter_site = result.transmitter_site,
            }, result.catalogue);
            totals.services +|= @intCast(@min(stats.services, std.math.maxInt(u16)));
            totals.without_lcn +|= @intCast(@min(stats.without_lcn, std.math.maxInt(u16)));
            totals.newly_stale +|= @intCast(@min(stats.newly_stale, std.math.maxInt(u16)));
            if (!stats.tables_complete) totals.incomplete +|= 1;
            _ = try db.upsertBroadcastEitEvents(result.catalogue.epg_events);
        }
        return totals;
    }

    fn onProgress(context: ?*anyopaque, progress: dvb.ScanProgress) bool {
        const self: *Manager = @ptrCast(@alignCast(context orelse return false));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.cancel_requested or self.state.status != .running) return false;
        // Lock polling uses a zero total merely as a cancellation checkpoint;
        // it must not overwrite the user-visible frequency progress.
        if (progress.total > 0) {
            self.state.phase = progress.phase;
            self.state.current_frequency_hz = progress.frequency_hz;
            switch (progress.phase) {
                .multiplexes => {
                    self.state.checked = progress.checked;
                    self.state.total = progress.total;
                    if (progress.locked) self.state.locked_muxes += 1;
                },
                .services => {
                    self.state.services_checked = progress.checked;
                    self.state.services_total = progress.total;
                },
            }
        }
        return true;
    }

    fn finishFailure(self: *Manager, message: []const u8) void {
        log.warn("channel scan failed: {s}", .{message});
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const length = @min(message.len, self.state.error_message.len);
        @memcpy(self.state.error_message[0..length], message[0..length]);
        self.state.error_len = @intCast(length);
        self.state.status = .failed;
    }
};

pub fn validPostcodeHint(value: []const u8) bool {
    if (value.len < 5 or value.len > 16) return false;
    for (value) |character| {
        if (!(std.ascii.isAlphanumeric(character) or character == ' ')) return false;
    }
    return true;
}

test "postcode hints permit the configured UK scan hint" {
    try std.testing.expect(validPostcodeHint("SW1A 1AA"));
    try std.testing.expect(!validPostcodeHint("SW1A/1AA"));
    try std.testing.expect(!validPostcodeHint("x"));
}

test "a scan does not need a postcode" {
    var tuners = @import("tuner_manager.zig").Manager.init(std.testing.io);
    var muxes = mux_control.Manager.init(std.testing.io, &tuners);
    defer muxes.deinit();
    var manager = Manager.init(std.testing.allocator, std.testing.io, "/tmp", &muxes);
    defer manager.deinit();
    var plan = dvb.ScanPlan{};
    try plan.appendUnique(.{ .label = "C22", .frequency_hz = 482_000_000, .delivery_system = dvb.sys_dvbt, .code_rate_hp = 2, .modulation = 3, .transmission_mode = 1, .guard_interval = 0 });
    // No frontend is present in this test, so getting past the postcode
    // check is shown by reaching the tuner check.
    try std.testing.expectError(error.NoAvailableTuner, manager.start("", plan));
    try std.testing.expectError(error.InvalidPostcode, manager.start("x!", plan));
}

fn elapsedSince(io: std.Io, started_ms: i64) logging.Duration {
    return logging.duration(std.Io.Clock.awake.now(io).toMilliseconds() - started_ms);
}
