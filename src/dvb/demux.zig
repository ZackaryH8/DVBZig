//! Demux filters and DVR reads.

const std = @import("std");
const log = std.log.scoped(.dvb);
const uapi = @import("uapi.zig");
const demuxPath = @import("frontend.zig").demuxPath;

// A full HD service can burst considerably faster than the default demux
// queue, especially while PMT-discovered elementary-stream taps are being
// installed. Keep enough room for a short scheduler/HTTP stall.
const dmx_ts_buffer_bytes: usize = 4 * 1024 * 1024;

const psi_pids = [_]u16{ 0x0000, 0x0010, 0x0011, 0x0012 };
pub const max_live_pids = 32;

/// One batch from a full-MUX DVR handle. An overrun read clears the driver's
/// condition and discards only the stale backlog, so it is retried at once to
/// reach the fresh packets; returning zero instead let a busy multiplex
/// overrun again while the reader slept, cutting PES/H.264 NAL units in half
/// indefinitely.
pub fn readMuxBatch(dvr: std.Io.File, output: []u8) !usize {
    var retries: u8 = 0;
    while (retries < 8) : (retries += 1) {
        switch (readDvr(dvr, output)) {
            .data => |count| return count,
            .empty => return 0,
            .overrun => continue,
            .failed => return error.StreamClosed,
        }
    }
    return 0;
}

/// Sleep until a non-blocking DVR handle has data or the timeout passes. A
/// fixed sleep either wastes CPU or adds latency; the DVR driver supports
/// poll, so the reader wakes as soon as the demux has packets.
pub fn waitReadable(file: std.Io.File, timeout_ms: i32) void {
    var fds = [_]std.posix.pollfd{.{ .fd = file.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    _ = std.posix.poll(&fds, timeout_ms) catch {};
}

/// `/dev/dvb/.../dvr0` is fed only by active demux filters. Keep one demux
/// handle per PSI PID: drivers allow one PES filter per handle and some USB
/// devices reject the non-portable "all PID" filter value.
const PsiDemuxFilters = struct {
    files: [psi_pids.len]?std.Io.File = @splat(null),

    pub fn deinit(self: *PsiDemuxFilters, io: std.Io) void {
        for (&self.files) |*file| {
            if (file.*) |handle| handle.close(io);
            file.* = null;
        }
    }
};

pub fn configurePsiDemux(io: std.Io, adapter_index: u8, frontend_index: u8) ?PsiDemuxFilters {
    var configured = PsiDemuxFilters{};
    var success = false;
    defer if (!success) configured.deinit(io);
    var path_buffer: [80]u8 = undefined;
    const path = demuxPath(&path_buffer, adapter_index, frontend_index) catch return null;
    for (psi_pids, 0..) |pid, index| {
        const demux = std.Io.Dir.openFileAbsolute(io, path, .{}) catch |err| {
            log.warn("unable to open DVB demux for PSI PID 0x{x}: {s}", .{ pid, @errorName(err) });
            return null;
        };
        if (!startTransportStreamTap(demux, pid)) {
            log.warn("unable to configure DVB demux TS tap for PSI PID 0x{x}", .{pid});
            demux.close(io);
            return null;
        }
        configured.files[index] = demux;
    }
    success = true;
    return configured;
}

pub fn startTransportStreamTap(demux: std.Io.File, pid: u16) bool {
    // Best effort: older drivers may cap or reject a requested size, but the
    // normal driver default is far too small for an HD stream after a brief
    // userspace pause. Do not reject the filter merely because an old driver
    // lacks this optional tuning ioctl.
    _ = std.os.linux.ioctl(demux.handle, uapi.dmx_set_buffer_size, dmx_ts_buffer_bytes);
    const filter = uapi.DmxPesFilterParams{
        .pid = pid,
        .input = uapi.dmx_in_frontend,
        .output = uapi.dmx_out_ts_tap,
        .pes_type = uapi.dmx_pes_other,
        .flags = uapi.dmx_immediate_start,
    };
    return std.os.linux.errno(std.os.linux.ioctl(demux.handle, uapi.dmx_set_pes_filter, @intFromPtr(&filter))) == .SUCCESS;
}

/// The result of one read from a DVR handle.
///
/// The read goes through the syscall rather than `std.Io.File.readStreaming`
/// because the distinction that matters here is one the generic layer discards:
/// it maps `EOVERFLOW` onto `error.Unexpected`, which is indistinguishable from
/// a genuinely broken handle and, in a debug build, dumps a stack trace on the
/// way past. `read`, `ioctl`, and `fcntl` are already used directly elsewhere in
/// this file for the same reason.
const DvrRead = union(enum) {
    /// Bytes read into the caller's buffer.
    data: usize,
    /// Nothing buffered yet. The handle is non-blocking, so this is the normal
    /// way a poll ends.
    empty,
    /// The demux ring buffer overran and the kernel dropped what did not fit.
    /// The failing read has already discarded the backlog and cleared the flag,
    /// so the handle stays usable and the next read returns fresh data.
    overrun,
    failed,
};

pub fn readDvr(dvr: std.Io.File, buffer: []u8) DvrRead {
    const result = std.os.linux.read(dvr.handle, buffer.ptr, buffer.len);
    // `std.os.linux.read` returns the raw unsigned syscall word: errors are
    // two's-complement negative values (for example EAGAIN is usize(-11)).
    // Decode it with the matching Linux helper, not `std.posix.errno`, which
    // is for the libc-style -1/errno convention.
    return switch (std.os.linux.errno(result)) {
        .SUCCESS => .{ .data = result },
        .AGAIN, .INTR => .empty,
        .OVERFLOW => .overrun,
        else => .failed,
    };
}

pub fn enableNonblocking(file: *std.Io.File) void {
    const flags = std.os.linux.fcntl(file.handle, std.os.linux.F.GETFL, 0);
    if (std.posix.errno(flags) != .SUCCESS) return;
    const nonblocking_bit: u32 = @bitCast(std.os.linux.O{ .NONBLOCK = true });
    const nonblocking = flags | @as(usize, nonblocking_bit);
    if (std.posix.errno(std.os.linux.fcntl(file.handle, std.os.linux.F.SETFL, nonblocking)) == .SUCCESS) {
        file.flags.nonblocking = true;
    }
}
