//! The multiplex scan: tune each target, collect its PSI, report what was found.

const std = @import("std");
const log = std.log.scoped(.dvb);
const psi = @import("../psi.zig");
const uapi = @import("uapi.zig");
const configurePsiDemux = @import("demux.zig").configurePsiDemux;
const enableNonblocking = @import("demux.zig").enableNonblocking;
const readDvr = @import("demux.zig").readDvr;
const epg_drain_limit_bytes = @import("epg_harvest.zig").epg_drain_limit_bytes;
const epg_max_poll_overruns = @import("epg_harvest.zig").epg_max_poll_overruns;
const Adapter = @import("frontend.zig").Adapter;
const Frontend = @import("frontend.zig").Frontend;
const discover = @import("frontend.zig").discover;
const dvrPath = @import("frontend.zig").dvrPath;
const frontendPath = @import("frontend.zig").frontendPath;
const frontendSupports = @import("frontend.zig").frontendSupports;
const ScanTarget = @import("tune.zig").ScanTarget;
const max_scan_targets = @import("tune.zig").max_scan_targets;
const tuneAndWaitForLock = @import("tune.zig").tuneAndWaitForLock;

// The service pass stops as soon as PAT, SDT actual and NIT actual are all
// complete, which on a healthy multiplex takes one or two seconds. The cap only
// matters for a weak or unusual one: DVB permits NIT to repeat as slowly as
// every ten seconds, so it has to sit above that.
const psi_collection_max_ms: u32 = 15_000;

const psi_collection_poll_ms: u32 = 100;

pub const ScanResult = struct {
    label: []const u8,
    frequency_hz: u32,
    bandwidth_hz: u32 = 8_000_000,
    delivery_system: u8,
    transmitter_site: []const u8,
    adapter_index: u8,
    frontend_index: u8,
    catalogue: psi.Catalogue,
};

pub const ScanProgress = struct {
    phase: ScanPhase = .multiplexes,
    checked: u8,
    total: u8,
    frequency_hz: u32,
    locked: bool,
    delivery_system: ?u8 = null,
};

pub const ScanPhase = enum { multiplexes, services };

pub const ScanSummary = struct {
    total: u8,
    checked: u8 = 0,
    cancelled: bool = false,
    results: [max_scan_targets]ScanResult = undefined,
    result_count: u8 = 0,

    pub fn deinit(self: *ScanSummary, allocator: std.mem.Allocator) void {
        for (self.results[0..self.result_count]) |result| result.catalogue.deinit(allocator);
    }
};

/// The observer runs on the scan worker thread. Returning false cancels the
/// scan at the next safe point (at most one lock-poll interval later).
pub const ScanObserver = struct {
    context: ?*anyopaque,
    on_progress: *const fn (context: ?*anyopaque, progress: ScanProgress) bool,
};

/// Scan the selected transmitter/relay terrestrial multiplexes with the first
/// compatible frontend. Once the RF pass is complete, every received MUX is
/// retuned and sampled from its DVR node for PAT, SDT, and NIT.
pub fn scanUkUhf(allocator: std.mem.Allocator, io: std.Io, targets: []const ScanTarget, observer: ScanObserver) !ScanSummary {
    const adapters = try discover(allocator, io);
    defer allocator.free(adapters);
    const tuner = findTerrestrialFrontend(adapters) orelse return error.NoUsableFrontend;

    return scanUkUhfWithTuner(allocator, io, tuner, targets, observer);
}

/// Scan with a frontend that was already selected by the ownership manager.
/// The selected device is revalidated after discovery so a hot-unplug produces
/// a clear scan failure instead of retuning another frontend behind its back.
pub fn scanUkUhfOnFrontend(allocator: std.mem.Allocator, io: std.Io, adapter_index: u8, frontend_index: u8, targets: []const ScanTarget, observer: ScanObserver) !ScanSummary {
    const adapters = try discover(allocator, io);
    defer allocator.free(adapters);
    const tuner = findFrontend(adapters, adapter_index, frontend_index) orelse return error.NoUsableFrontend;
    if (!frontendSupports(tuner.frontend, uapi.sys_dvbt) and !frontendSupports(tuner.frontend, uapi.sys_dvbt2)) return error.NoUsableFrontend;
    return scanUkUhfWithTuner(allocator, io, tuner, targets, observer);
}

pub fn findFrontend(adapters: []const Adapter, adapter_index: u8, frontend_index: u8) ?ScanTuner {
    for (adapters) |adapter| {
        if (adapter.index != adapter_index) continue;
        for (adapter.frontends[0..adapter.frontend_count]) |frontend| {
            if (frontend.index != frontend_index) continue;
            return .{ .adapter_index = adapter_index, .frontend_index = frontend_index, .frontend = frontend };
        }
    }
    return null;
}

fn scanUkUhfWithTuner(allocator: std.mem.Allocator, io: std.Io, tuner: ScanTuner, targets: []const ScanTarget, observer: ScanObserver) !ScanSummary {
    var path_buffer: [80]u8 = undefined;
    const path = try frontendPath(&path_buffer, tuner.adapter_index, tuner.frontend_index);
    const file = try std.Io.Dir.openFileAbsolute(io, path, .{ .mode = .read_write });
    defer file.close(io);

    if (targets.len == 0 or targets.len > max_scan_targets) return error.InvalidScanPlan;
    var summary = ScanSummary{ .total = @intCast(targets.len) };
    errdefer summary.deinit(allocator);
    for (targets) |target| {
        if (!observer.on_progress(observer.context, .{
            .phase = .multiplexes,
            .checked = summary.checked,
            .total = summary.total,
            .frequency_hz = target.frequency_hz,
            .locked = false,
        })) {
            summary.cancelled = true;
            return summary;
        }

        var locked_system: ?u8 = null;
        if (frontendSupports(tuner.frontend, target.delivery_system)) {
            const locked = tuneAndWaitForLock(io, file, target, observer) catch |err| switch (err) {
                error.ScanCancelled => {
                    summary.cancelled = true;
                    return summary;
                },
                else => return err,
            };
            if (locked) locked_system = target.delivery_system;
        }
        summary.checked += 1;
        if (locked_system) |delivery_system| {
            summary.results[summary.result_count] = .{
                .label = target.label,
                .frequency_hz = target.frequency_hz,
                .bandwidth_hz = target.bandwidth_hz,
                .delivery_system = delivery_system,
                .transmitter_site = target.transmitter_site,
                .adapter_index = tuner.adapter_index,
                .frontend_index = tuner.frontend_index,
                .catalogue = .{},
            };
            summary.result_count += 1;
        }
        if (!observer.on_progress(observer.context, .{
            .phase = .multiplexes,
            .checked = summary.checked,
            .total = summary.total,
            .frequency_hz = target.frequency_hz,
            .locked = locked_system != null,
            .delivery_system = locked_system,
        })) {
            summary.cancelled = true;
            return summary;
        }
    }

    // Keep RF discovery and SI collection separate. That gives every locked
    // MUX an equal service-discovery pass and avoids losing an earlier result
    // merely because the scanner advanced to the next frequency.
    var service_index: u8 = 0;
    while (service_index < summary.result_count) : (service_index += 1) {
        const result = &summary.results[service_index];
        const target = scanTargetFor(result.*, targets) orelse continue;
        if (!observer.on_progress(observer.context, .{
            .phase = .services,
            .checked = service_index,
            .total = summary.result_count,
            .frequency_hz = result.frequency_hz,
            .locked = true,
            .delivery_system = result.delivery_system,
        })) {
            summary.cancelled = true;
            return summary;
        }
        const locked = tuneAndWaitForLock(io, file, target, observer) catch |err| switch (err) {
            error.ScanCancelled => {
                summary.cancelled = true;
                return summary;
            },
            else => return err,
        };
        if (locked) {
            result.catalogue = collectPsi(allocator, io, tuner.adapter_index, tuner.frontend_index, observer) catch |err| switch (err) {
                error.ScanCancelled => {
                    summary.cancelled = true;
                    return summary;
                },
                else => return err,
            };
        }
        if (!observer.on_progress(observer.context, .{
            .phase = .services,
            .checked = service_index + 1,
            .total = summary.result_count,
            .frequency_hz = result.frequency_hz,
            .locked = locked,
            .delivery_system = result.delivery_system,
        })) {
            summary.cancelled = true;
            return summary;
        }
    }
    return summary;
}

fn scanTargetFor(result: ScanResult, targets: []const ScanTarget) ?ScanTarget {
    for (targets) |target| {
        if (target.frequency_hz == result.frequency_hz and target.delivery_system == result.delivery_system) return target;
    }
    return null;
}

/// Sample a locked multiplex until its service tables are complete. Opening
/// the DVR can legitimately fail on older drivers even after the frontend
/// locks; that leaves the multiplex in the received catalogue but does not turn
/// a successful RF scan into a failed scan.
///
/// Completion means every section of PAT, SDT actual and NIT actual for the
/// current versions has arrived. The previous rule -- stop once any one
/// service had a name and an LCN -- ended the sample before a multi-section
/// SDT or NIT had been read, leaving whole multiplexes without channel
/// numbers. DVB allows NIT to repeat as slowly as every ten seconds, so the
/// cap sits above that.
fn collectPsi(allocator: std.mem.Allocator, io: std.Io, adapter_index: u8, frontend_index: u8, observer: ScanObserver) !psi.Catalogue {
    var filters = configurePsiDemux(io, adapter_index, frontend_index) orelse return emptyCatalogue(allocator);
    defer filters.deinit(io);

    var path_buffer: [80]u8 = undefined;
    const path = try dvrPath(&path_buffer, adapter_index, frontend_index);
    var dvr = std.Io.Dir.openFileAbsolute(io, path, .{}) catch |err| {
        log.warn("scan could not open DVR for adapter{d}/frontend{d}: {s}", .{ adapter_index, frontend_index, @errorName(err) });
        return emptyCatalogue(allocator);
    };
    defer dvr.close(io);
    enableNonblocking(&dvr);

    // The service pass keeps its schedule sample too, so the parser is too
    // large for a worker stack.
    const parser = try allocator.create(psi.Parser);
    defer allocator.destroy(parser);
    parser.* = .{};
    var bytes: [psi.packet_size * 256]u8 = undefined;
    var elapsed_ms: u32 = 0;
    while (elapsed_ms < psi_collection_max_ms) : (elapsed_ms += psi_collection_poll_ms) {
        if (!observer.on_progress(observer.context, .{
            .checked = 0,
            .total = 0,
            .frequency_hz = 0,
            .locked = true,
        })) return error.ScanCancelled;
        var drained: usize = 0;
        var overruns: u8 = 0;
        var failed = false;
        while (drained < epg_drain_limit_bytes and overruns < epg_max_poll_overruns) {
            switch (readDvr(dvr, &bytes)) {
                .data => |received| {
                    if (received == 0) break;
                    drained += received;
                    const complete_length = received - (received % psi.packet_size);
                    var offset: usize = 0;
                    while (offset < complete_length) : (offset += psi.packet_size) {
                        parser.feed(bytes[offset .. offset + psi.packet_size]);
                    }
                },
                // An overrun drops sections but leaves the handle usable, and
                // PAT/SDT/NIT all repeat.
                .overrun => overruns += 1,
                .empty => break,
                .failed => {
                    failed = true;
                    break;
                },
            }
        }
        if (failed or parser.siComplete()) break;
        try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(psi_collection_poll_ms), .awake);
    }
    if (!parser.siComplete()) {
        log.warn("adapter{d}/frontend{d}: service tables were still incomplete after {d} ms (PAT {}, SDT {}, NIT {})", .{
            adapter_index,                  frontend_index,                 psi_collection_max_ms,
            parser.pat_progress.complete(), parser.sdt_progress.complete(), parser.nit_progress.complete(),
        });
    }
    return parser.catalogue(allocator);
}

fn emptyCatalogue(allocator: std.mem.Allocator) !psi.Catalogue {
    _ = allocator;
    return .{};
}

const ScanTuner = struct {
    adapter_index: u8,
    frontend_index: u8,
    frontend: Frontend,
};

fn findTerrestrialFrontend(adapters: []const Adapter) ?ScanTuner {
    for (adapters) |adapter| {
        for (adapter.frontends[0..adapter.frontend_count]) |frontend| {
            if (frontendSupports(frontend, uapi.sys_dvbt) or frontendSupports(frontend, uapi.sys_dvbt2)) {
                return .{ .adapter_index = adapter.index, .frontend_index = frontend.index, .frontend = frontend };
            }
        }
    }
    return null;
}
