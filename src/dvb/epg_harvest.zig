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
/// answers how many rows it wrote; the slice it receives belongs to the
/// collector and must not be retained beyond the call.
pub const EpgObserver = struct {
    context: ?*anyopaque,
    on_progress: *const fn (context: ?*anyopaque, progress: EpgProgress) bool,
    on_events: *const fn (context: ?*anyopaque, events: []const psi.EitEvent) u32,
};

/// UK Freeview repeats each multiplex's eight-day EIT schedule on a cycle of
/// roughly half a minute, so a shorter dwell stores only the arbitrary slice of
/// the schedule that happened to be in flight. The quiet cut-off keeps a
/// multiplex carrying little EIT from holding the tuner for the full dwell.
pub const epg_dwell_seconds: u16 = 75;

const epg_quiet_seconds: u16 = 15;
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
pub fn refreshEpgOnFrontend(allocator: std.mem.Allocator, io: std.Io, adapter_index: u8, frontend_index: u8, targets: []const ScanTarget, observer: EpgObserver) !EpgSummary {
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

    var bridge = EpgBridge{
        .observer = observer,
        .progress = .{ .checked = 0, .total = @intCast(targets.len), .frequency_hz = 0, .locked = false, .events = 0 },
    };
    var summary = EpgSummary{ .total = @intCast(targets.len) };
    for (targets) |target| {
        bridge.progress.frequency_hz = target.frequency_hz;
        bridge.progress.locked = false;
        if (!bridge.report()) {
            summary.cancelled = true;
            return summary;
        }
        if (frontendSupports(tuner.frontend, target.delivery_system)) {
            const locked = tuneAndWaitForLock(io, file, target, bridge.tuneObserver()) catch |err| switch (err) {
                error.ScanCancelled => {
                    summary.cancelled = true;
                    return summary;
                },
                else => return err,
            };
            if (locked) {
                summary.locked += 1;
                bridge.progress.locked = true;
                parser.* = .{};
                harvestEitSchedule(io, adapter_index, frontend_index, parser, &bridge) catch |err| switch (err) {
                    error.ScanCancelled => {
                        summary.cancelled = true;
                        summary.events = bridge.progress.events;
                        return summary;
                    },
                    else => return err,
                };
            }
        }
        summary.checked += 1;
        bridge.progress.checked = summary.checked;
        if (!bridge.report()) {
            summary.cancelled = true;
            summary.events = bridge.progress.events;
            return summary;
        }
    }
    summary.events = bridge.progress.events;
    return summary;
}

/// Read EIT from one locked multiplex until its schedule cycle has been seen.
/// Events are handed over in batches rather than accumulated: the caller stores
/// them as they arrive, so a cancelled or failed grab still keeps what it read.
fn harvestEitSchedule(io: std.Io, adapter_index: u8, frontend_index: u8, parser: *psi.Parser, bridge: *EpgBridge) !void {
    var filters = configurePsiDemux(io, adapter_index, frontend_index) orelse return;
    defer filters.deinit(io);

    var path_buffer: [80]u8 = undefined;
    const path = try dvrPath(&path_buffer, adapter_index, frontend_index);
    var dvr = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return;
    defer dvr.close(io);
    enableNonblocking(&dvr);

    var bytes: [psi.packet_size * 256]u8 = undefined;
    var elapsed_ms: u32 = 0;
    var quiet_ms: u32 = 0;
    var last_count = parser.epgEventCount();
    var overruns: u32 = 0;
    var stalled = false;
    while (!stalled and elapsed_ms < @as(u32, epg_dwell_seconds) * 1000) : (elapsed_ms += epg_poll_interval_ms) {
        if (!bridge.report()) {
            bridge.hand(parser.drainEpgEvents());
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
                    if (parser.epgBatchFull()) {
                        bridge.hand(parser.drainEpgEvents());
                        last_count = 0;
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
        if (parser.epgEventCount() == last_count) {
            // Nothing new for a while means this multiplex has delivered its
            // whole cycle; move on rather than spend the tuner re-reading it.
            quiet_ms += epg_poll_interval_ms;
            if (quiet_ms >= @as(u32, epg_quiet_seconds) * 1000) break;
        } else {
            quiet_ms = 0;
            last_count = parser.epgEventCount();
        }
        try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(epg_poll_interval_ms), .awake);
    }
    if (overruns > 0) {
        log.warn("DVB demux overran {d} time(s) collecting EIT; some sections were dropped", .{overruns});
    }
    bridge.hand(parser.drainEpgEvents());
}

/// Carries the EPG observer through `tuneAndWaitForLock`, which speaks the scan
/// observer's progress shape. The lock poll only needs the cancellation answer,
/// so this reports the EPG run's own progress rather than the scan's.
const EpgBridge = struct {
    observer: EpgObserver,
    progress: EpgProgress,

    fn report(self: *EpgBridge) bool {
        return self.observer.on_progress(self.observer.context, self.progress);
    }

    fn hand(self: *EpgBridge, events: []const psi.EitEvent) void {
        if (events.len == 0) return;
        self.progress.events += self.observer.on_events(self.observer.context, events);
    }

    fn tuneObserver(self: *EpgBridge) ScanObserver {
        return .{ .context = self, .on_progress = onTuneProgress };
    }

    fn onTuneProgress(context: ?*anyopaque, _: ScanProgress) bool {
        const self: *EpgBridge = @ptrCast(@alignCast(context orelse return false));
        return self.report();
    }
};
