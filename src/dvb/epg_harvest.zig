//! Collecting the EIT schedule from multiplexes already known to be receivable.

const std = @import("std");
const log = std.log.scoped(.dvb);
const psi = @import("../psi.zig");
const uapi = @import("uapi.zig");
const configurePsiDemux = @import("demux.zig").configurePsiDemux;
const enableNonblocking = @import("demux.zig").enableNonblocking;
const readDvr = @import("demux.zig").readDvr;
const discover = @import("frontend.zig").discover;
const dvrPath = @import("frontend.zig").dvrPath;
const frontendPath = @import("frontend.zig").frontendPath;
const frontendSupports = @import("frontend.zig").frontendSupports;
const ScanObserver = @import("scanner.zig").ScanObserver;
const ScanProgress = @import("scanner.zig").ScanProgress;
const findFrontend = @import("scanner.zig").findFrontend;
const ScanTarget = @import("tune.zig").ScanTarget;
const max_scan_targets = @import("tune.zig").max_scan_targets;
const tuneAndWaitForLock = @import("tune.zig").tuneAndWaitForLock;

pub const EpgProgress = struct {
    checked: u8,
    total: u8,
    frequency_hz: u32,
    locked: bool,
    events: u32,
};

pub const EpgSummary = struct {
    total: u8,
    checked: u8 = 0,
    locked: u8 = 0,
    events: u32 = 0,
    cancelled: bool = false,
};

/// Both callbacks run on the refresh worker thread. `on_progress` returning
/// false cancels the run at the next safe point. `on_events` stores a batch and
/// answers how many rows it wrote, or null if it failed; the slice it receives belongs to the
/// collector and must not be retained beyond the call.
pub const EpgObserver = struct {
    context: ?*anyopaque,
    on_progress: *const fn (context: ?*anyopaque, progress: EpgProgress) bool,
    on_events: *const fn (context: ?*anyopaque, events: []const psi.EitEvent) ?u32,
    /// Called before the events whose CRIDs depend on them.
    on_authorities: *const fn (context: ?*anyopaque, authorities: []const psi.EitSchedule.Authority) void,
    /// Called after a multiplex's events, with each part of the schedule that
    /// arrived whole: anything else stored for it has been dropped.
    on_segments: *const fn (context: ?*anyopaque, segments: []const psi.EitSchedule.Segment) void,
};

/// The longest wait on one multiplex. A multiplex repeats the eight-day
/// schedule of its own services every 30 seconds, so this allows two cycles
/// for sections lost to a weak signal. It also carries part of every other
/// multiplex's schedule, far more slowly; that is stored if it turns up but
/// not waited for, because those multiplexes are visited themselves.
pub const epg_dwell_seconds: u16 = 75;

/// How long nothing new must have arrived before the schedule counts as read.
/// Within a cycle the gaps between new sections are a fraction of a second.
const epg_quiet_seconds: u16 = 10;

/// Room kept in the parser's batch for what a single read can add, so a batch
/// is handed over before it can overflow.
const epg_batch_margin: usize = 512;

const epg_poll_interval_ms: u32 = 100;

/// How much one poll will take from the demux before yielding. Sized above the
/// kernel's default DVR ring buffer (10 * 188 * 1024) so a single poll can
/// always empty a full one, while still bounding the time between cancellation
/// checks when a saturated multiplex refills it as fast as it is read.
pub const epg_drain_limit_bytes: usize = psi.packet_size * 12 * 1024;

/// An overrun costs a read but yields no bytes, so it cannot count against the
/// byte budget. Cap it separately rather than let a persistently overrunning
/// handle spin inside one poll.
pub const epg_max_poll_overruns: u8 = 8;

/// Re-read the broadcast schedule from multiplexes that are already known to
/// be receivable, without disturbing the service catalogue. A scan samples SI
/// only until it can identify the services on a multiplex; this instead dwells
/// on each one long enough for the EIT schedule cycle to come round.
///
/// `summary` belongs to the caller and is kept current, so when this fails the
/// multiplexes already read stay counted and another call with the same
/// summary carries on, on a different tuner, from the one that failed.
pub fn refreshEpgOnFrontend(allocator: std.mem.Allocator, io: std.Io, adapter_index: u8, frontend_index: u8, targets: []const ScanTarget, observer: EpgObserver, summary: *EpgSummary) !void {
    if (targets.len == 0 or targets.len > max_scan_targets) return error.InvalidScanPlan;
    const adapters = try discover(allocator, io);
    defer allocator.free(adapters);
    const tuner = findFrontend(adapters, adapter_index, frontend_index) orelse return error.NoUsableFrontend;
    if (!frontendSupports(tuner.frontend, uapi.sys_dvbt) and !frontendSupports(tuner.frontend, uapi.sys_dvbt2)) return error.NoUsableFrontend;

    var path_buffer: [80]u8 = undefined;
    const path = try frontendPath(&path_buffer, adapter_index, frontend_index);
    const file = try std.Io.Dir.openFileAbsolute(io, path, .{ .mode = .read_write });
    defer file.close(io);

    // The parser carries an eight-day batch of events. That is far too large to
    // leave on a worker thread's stack, so this one path owns a heap copy and
    // reuses it for every multiplex.
    const parser = try allocator.create(psi.Parser);
    defer allocator.destroy(parser);

    summary.total = @intCast(targets.len);
    var bridge = EpgBridge{
        .observer = observer,
        .progress = .{ .checked = summary.checked, .total = summary.total, .frequency_hz = 0, .locked = false, .events = summary.events },
    };
    defer summary.events = bridge.progress.events;
    for (targets[@min(summary.checked, targets.len)..]) |target| {
        bridge.progress.frequency_hz = target.frequency_hz;
        bridge.progress.locked = false;
        if (!bridge.report()) {
            summary.cancelled = true;
            return;
        }
        if (frontendSupports(tuner.frontend, target.delivery_system)) {
            const locked = tuneAndWaitForLock(io, file, target, bridge.tuneObserver()) catch |err| switch (err) {
                error.ScanCancelled => {
                    summary.cancelled = true;
                    return;
                },
                else => return err,
            };
            if (locked) {
                summary.locked += 1;
                bridge.progress.locked = true;
                parser.* = .{};
                bridge.store_failed = false;
                harvestEitSchedule(allocator, io, adapter_index, frontend_index, parser, &bridge) catch |err| switch (err) {
                    error.ScanCancelled => {
                        summary.cancelled = true;
                        return;
                    },
                    else => {
                        // It will be read again, and must not count twice.
                        summary.locked -= 1;
                        return err;
                    },
                };
            }
        }
        summary.checked += 1;
        bridge.progress.checked = summary.checked;
        if (!bridge.report()) {
            summary.cancelled = true;
            return;
        }
    }
}

/// Read EIT from one locked multiplex until its schedule cycle has been seen.
/// Events are handed over in batches rather than accumulated: the caller stores
/// them as they arrive, so a cancelled or failed grab still keeps what it read.
fn harvestEitSchedule(allocator: std.mem.Allocator, io: std.Io, adapter_index: u8, frontend_index: u8, parser: *psi.Parser, bridge: *EpgBridge) !void {
    var filters = configurePsiDemux(io, adapter_index, frontend_index) orelse return;
    defer filters.deinit(io);

    var path_buffer: [80]u8 = undefined;
    const path = try dvrPath(&path_buffer, adapter_index, frontend_index);
    var dvr = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return;
    defer dvr.close(io);
    enableNonblocking(&dvr);

    var schedule = psi.EitSchedule.init(allocator);
    defer schedule.deinit();
    parser.schedule = &schedule;
    defer parser.schedule = null;

    var bytes: [psi.packet_size * 256]u8 = undefined;
    var elapsed_ms: u32 = 0;
    var quiet_ms: u32 = 0;
    var last_count: u32 = 0;
    var overruns: u32 = 0;
    var stalled = false;
    while (!stalled and elapsed_ms < @as(u32, epg_dwell_seconds) * 1000) : (elapsed_ms += epg_poll_interval_ms) {
        if (!bridge.report()) {
            bridge.hand(allocator, &schedule, parser.drainEpgEvents());
            return error.ScanCancelled;
        }
        // Empty the demux before sleeping again. One bounded read per poll
        // could not keep pace with EIT on a busy multiplex -- roughly 60 KB/s
        // against a stream many times that -- so the ring buffer filled part
        // way through the dwell and the kernel dropped sections that this pass
        // would never see again.
        var drained: usize = 0;
        var poll_overruns: u8 = 0;
        while (drained < epg_drain_limit_bytes and poll_overruns < epg_max_poll_overruns) {
            switch (readDvr(dvr, &bytes)) {
                .data => |received| {
                    if (received == 0) {
                        stalled = true;
                        break;
                    }
                    drained += received;
                    const complete_length = received - (received % psi.packet_size);
                    var offset: usize = 0;
                    while (offset < complete_length) : (offset += psi.packet_size) {
                        parser.feed(bytes[offset .. offset + psi.packet_size]);
                    }
                    // A batch is drained the moment it fills, because further
                    // events would otherwise be dropped on the floor for the
                    // rest of the dwell. Checked inside the read loop: a single
                    // poll can now carry many batches' worth of sections.
                    if (parser.epgEventCount() + epg_batch_margin > psi.eit.max_eit_events) {
                        bridge.hand(allocator, &schedule, parser.drainEpgEvents());
                    }
                },
                // Sections were lost, but EIT repeats its cycle and the rest of
                // the dwell is still worth reading. Abandoning the multiplex
                // here would throw away the whole schedule over one burst.
                .overrun => {
                    overruns += 1;
                    poll_overruns += 1;
                },
                .empty => break,
                .failed => {
                    stalled = true;
                    break;
                },
            }
        }
        if (stalled) break;
        // Until this multiplex has sent any schedule of its own, count
        // anything: one that carries none must not hold the tuner either.
        const count = if (schedule.own_sections > 0) schedule.own_sections else schedule.new_sections;
        if (count != last_count) {
            quiet_ms = 0;
            last_count = count;
        } else {
            quiet_ms += epg_poll_interval_ms;
            // A gap in its own schedule is worth another cycle.
            if (quiet_ms >= @as(u32, epg_quiet_seconds) * 1000 and (schedule.own_sections == 0 or schedule.ownComplete())) break;
        }
        try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(epg_poll_interval_ms), .awake);
    }
    if (overruns > 0) {
        log.warn("DVB demux overran {d} time(s) collecting EIT; some sections were dropped", .{overruns});
    }
    bridge.hand(allocator, &schedule, parser.drainEpgEvents());
    bridge.handSegments(allocator, &schedule);
}

/// Carries the EPG observer through `tuneAndWaitForLock`, which speaks the scan
/// observer's progress shape. The lock poll only needs the cancellation answer,
/// so this reports the EPG run's own progress rather than the scan's.
const EpgBridge = struct {
    observer: EpgObserver,
    progress: EpgProgress,
    /// Some of this multiplex's events were not stored, so nothing older may
    /// be removed in their favour.
    store_failed: bool = false,

    fn report(self: *EpgBridge) bool {
        return self.observer.on_progress(self.observer.context, self.progress);
    }

    fn hand(self: *EpgBridge, allocator: std.mem.Allocator, schedule: *const psi.EitSchedule, events: []const psi.EitEvent) void {
        if (events.len == 0) return;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        if (schedule.listAuthorities(arena.allocator())) |authorities| {
            if (authorities.len > 0) self.observer.on_authorities(self.observer.context, authorities);
        } else |_| {}
        if (self.observer.on_events(self.observer.context, events)) |stored| {
            self.progress.events += stored;
        } else self.store_failed = true;
    }

    fn handSegments(self: *EpgBridge, allocator: std.mem.Allocator, schedule: *const psi.EitSchedule) void {
        if (self.store_failed) return;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const segments = schedule.completeSegments(arena.allocator()) catch return;
        log.debug("{d} of {d} schedule segments arrived whole on {f}", .{ segments.len, schedule.segments.count(), @import("../log.zig").mhz(self.progress.frequency_hz) });
        if (segments.len > 0) self.observer.on_segments(self.observer.context, segments);
    }

    fn tuneObserver(self: *EpgBridge) ScanObserver {
        return .{ .context = self, .on_progress = onTuneProgress };
    }

    fn onTuneProgress(context: ?*anyopaque, _: ScanProgress) bool {
        const self: *EpgBridge = @ptrCast(@alignCast(context orelse return false));
        return self.report();
    }
};
