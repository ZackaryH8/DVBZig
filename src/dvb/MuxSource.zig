//! A single locked frontend that reads the complete transport multiplex. It
//! is intentionally separate from `LiveSession`: callers may fan this source
//! out and apply per-client service filtering with `filterPackets`.

const std = @import("std");
const uapi = @import("uapi.zig");
const keepPinTuning = @import("PinnedMuxManager.zig").keepPinTuning;
const enableNonblocking = @import("demux.zig").enableNonblocking;
const max_live_pids = @import("demux.zig").max_live_pids;
const readMuxBatch = @import("demux.zig").readMuxBatch;
const startTransportStreamTap = @import("demux.zig").startTransportStreamTap;
const demuxPath = @import("frontend.zig").demuxPath;
const dvrPath = @import("frontend.zig").dvrPath;
const frontendPath = @import("frontend.zig").frontendPath;
const ScanTarget = @import("tune.zig").ScanTarget;
const tuneAndWaitForLock = @import("tune.zig").tuneAndWaitForLock;

const MuxSource = @This();

io: std.Io,
adapter_index: u8,
frontend_index: u8,
frontend: ?std.Io.File = null,
dvr: ?std.Io.File = null,
// Kept separately from `filters`: it is a source-wide wildcard, not a
// service PID.  In particular, removeUnusedPids must never try to remove
// it when a viewer leaves.
all_pid_filter: ?std.Io.File = null,
all_pids: bool = false,
filters: [max_live_pids]?std.Io.File = @splat(null),
pids: [max_live_pids]u16 = @splat(0),
pid_count: usize = 0,

pub fn open(io: std.Io, adapter_index: u8, frontend_index: u8, target: ScanTarget) !MuxSource {
    var source = MuxSource{ .io = io, .adapter_index = adapter_index, .frontend_index = frontend_index };
    errdefer source.deinit();
    var path: [80]u8 = undefined;
    source.frontend = try std.Io.Dir.openFileAbsolute(io, try frontendPath(&path, adapter_index, frontend_index), .{ .mode = .read_write });
    if (!try tuneAndWaitForLock(io, source.frontend.?, target, .{ .context = null, .on_progress = keepPinTuning })) return error.NoSignalLock;
    source.dvr = try std.Io.Dir.openFileAbsolute(io, try dvrPath(&path, adapter_index, frontend_index), .{});
    enableNonblocking(&source.dvr.?);
    _ = source.tryEnableAllPids();
    return source;
}

/// Attach DVR/demux filters to a frontend already held and tuned by a pin.
/// Do not open the frontend node again: the warm-pin watchdog deliberately
/// owns that descriptor for the lifetime of the reservation, and drivers
/// such as the MN88472 reject a second frontend open with `EBUSY`.
/// The control plane keeps the pin lease until this reader drains, so no
/// other operation can retune the frontend while it is serving viewers.
pub fn openPinned(io: std.Io, adapter_index: u8, frontend_index: u8) !MuxSource {
    var source = MuxSource{ .io = io, .adapter_index = adapter_index, .frontend_index = frontend_index };
    errdefer source.deinit();
    var path: [80]u8 = undefined;
    source.dvr = try std.Io.Dir.openFileAbsolute(io, try dvrPath(&path, adapter_index, frontend_index), .{});
    enableNonblocking(&source.dvr.?);
    _ = source.tryEnableAllPids();
    return source;
}

pub fn addPid(self: *MuxSource, pid: u16) !void {
    // A working wildcard tap already feeds this PID into the DVR. Avoid
    // opening redundant per-service demux handles on warm joins.
    if (self.all_pids) return;
    for (self.pids[0..self.pid_count]) |known| if (known == pid) return;
    if (self.pid_count == self.filters.len) return error.TooManyServicePids;
    var path: [80]u8 = undefined;
    const filter = try std.Io.Dir.openFileAbsolute(self.io, try demuxPath(&path, self.adapter_index, self.frontend_index), .{});
    errdefer filter.close(self.io);
    if (!startTransportStreamTap(filter, pid)) return error.DemuxFilterFailed;
    self.filters[self.pid_count] = filter;
    self.pids[self.pid_count] = pid;
    self.pid_count += 1;
}

/// Stop tapping a PID that no active service needs. Warm hubs retain PAT,
/// but release PMT/elementary filters when their last viewer leaves so a
/// long-lived MUX cannot exhaust the bounded demux filter table merely by
/// having served many channels over time.
pub fn removePid(self: *MuxSource, pid: u16) void {
    if (self.all_pids) return;
    const index = for (self.pids[0..self.pid_count], 0..) |known, item_index| {
        if (known == pid) break item_index;
    } else return;
    if (self.filters[index]) |file| file.close(self.io);
    var cursor = index;
    while (cursor + 1 < self.pid_count) : (cursor += 1) {
        self.filters[cursor] = self.filters[cursor + 1];
        self.pids[cursor] = self.pids[cursor + 1];
    }
    self.filters[self.pid_count - 1] = null;
    self.pids[self.pid_count - 1] = 0;
    self.pid_count -= 1;
}

/// The DVR handle, so a hub can drain it without holding the hub lock.
/// Only the hub's own reader ever closes it.
pub fn dvrFile(self: *const MuxSource) ?std.Io.File {
    return self.dvr;
}

pub fn read(self: *MuxSource, output: []u8) !usize {
    const dvr = self.dvr orelse return error.StreamClosed;
    return readMuxBatch(dvr, output);
}

pub fn deinit(self: *MuxSource) void {
    if (self.dvr) |file| file.close(self.io);
    if (self.all_pid_filter) |file| file.close(self.io);
    for (&self.filters) |*filter| {
        if (filter.*) |file| file.close(self.io);
        filter.* = null;
    }
    if (self.frontend) |file| file.close(self.io);
    self.* = undefined;
}

/// Try the Linux wildcard PID once per source.  Some older DVB USB stacks
/// reject it even though the generic demux accepts it, so this is strictly
/// an optimisation: the established PAT/PMT/elementary-PID path remains
/// the compatibility fallback.
fn tryEnableAllPids(self: *MuxSource) bool {
    var path: [80]u8 = undefined;
    const filter = std.Io.Dir.openFileAbsolute(self.io, demuxPath(&path, self.adapter_index, self.frontend_index) catch return false, .{}) catch return false;
    if (!startTransportStreamTap(filter, uapi.dmx_pid_all)) {
        filter.close(self.io);
        return false;
    }
    self.all_pid_filter = filter;
    self.all_pids = true;
    return true;
}

test "a wildcard MUX source does not open redundant per-service filters" {
    var source = MuxSource{
        .io = std.testing.io,
        .adapter_index = 0,
        .frontend_index = 0,
        .all_pids = true,
    };
    try source.addPid(0x0100);
    try std.testing.expectEqual(@as(usize, 0), source.pid_count);
    source.removePid(0x0100);
    try std.testing.expectEqual(@as(usize, 0), source.pid_count);
}
