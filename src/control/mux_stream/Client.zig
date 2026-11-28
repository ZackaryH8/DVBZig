//! One viewer of a hub: the PIDs of its service and a bounded queue of the
//! packets still to be written to its socket.

const std = @import("std");
const ts = @import("../../psi.zig").ts;
const mux_stream = @import("../mux_stream.zig");
const buffer_bytes = mux_stream.buffer_bytes;
const max_client_pids = mux_stream.max_client_pids;
const packet_bytes = mux_stream.packet_bytes;

const Client = @This();

active: bool = false,
// `join` reserves the client before the HTTP worker exists. The
// source must not fill that queue during the handoff; the worker
// explicitly enables delivery once it is ready to drain it.
receiving: bool = false,
closing: bool = false,
buffer: ?[]u8 = null,
start: usize = 0,
used: usize = 0,
pmt_pid: u16 = 0x1fff,
pids: [max_client_pids]u16 = @splat(0),
pid_count: u8 = 0,
/// The same PIDs as a bitset, so routing each packet is one lookup.
pid_set: std.StaticBitSet(8192) = .initEmpty(),

pub fn hasPid(self: *const Client, pid: u16) bool {
    for (self.pids[0..self.pid_count]) |known| if (known == pid) return true;
    return false;
}

/// For a client that has no source yet (tests, or a primed client).
pub fn setPids(self: *Client, pids: []const u16) void {
    for (pids) |pid| {
        if (self.hasPid(pid) or self.pid_count == self.pids.len) continue;
        self.pids[self.pid_count] = pid;
        self.pid_count += 1;
        self.pid_set.set(pid & 0x1fff);
    }
}

/// Queue the packets of `data` that belong to the client, in contiguous runs.
/// Returns false when the client's queue cannot take them.
pub fn route(self: *Client, data: []const u8) bool {
    const buffer = self.buffer orelse return false;
    var offset: usize = 0;
    while (offset + packet_bytes <= data.len) {
        if (!self.pid_set.isSet(ts.packetPid(data[offset..]))) {
            offset += packet_bytes;
            continue;
        }
        var run_end = offset + packet_bytes;
        while (run_end + packet_bytes <= data.len and self.pid_set.isSet(ts.packetPid(data[run_end..]))) run_end += packet_bytes;
        const run = data[offset..run_end];
        if (run.len > buffer_bytes - self.used) return false;
        const end = (self.start + self.used) % buffer_bytes;
        const first = @min(run.len, buffer_bytes - end);
        @memcpy(buffer[end .. end + first], run[0..first]);
        if (first < run.len) @memcpy(buffer[0 .. run.len - first], run[first..]);
        self.used += run.len;
        offset = run_end;
    }
    return true;
}

pub fn queuePacket(self: *Client, packet: []const u8) void {
    const buffer = self.buffer orelse return;
    if (self.used + packet_bytes > buffer_bytes) return;
    const end = (self.start + self.used) % buffer_bytes;
    @memcpy(buffer[end .. end + packet_bytes], packet);
    self.used += packet_bytes;
}
