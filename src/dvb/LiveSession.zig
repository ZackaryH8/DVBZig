//! An exclusive, packet-filtered DVB service session.  It forwards PAT, the
//! selected PMT, PCR and elementary-stream PIDs; no media is decoded or
//! transcoded.  PMT discovery occurs from the live multiplex before the
//! elementary PID filters are installed.

const std = @import("std");
const psi = @import("../psi.zig");
const keepPinTuning = @import("PinnedMuxManager.zig").keepPinTuning;
const PmtCollector = @import("PmtCollector.zig");
const makePmtPacket = @import("PmtCollector.zig").makePmtPacket;
const enableNonblocking = @import("demux.zig").enableNonblocking;
const max_live_pids = @import("demux.zig").max_live_pids;
const startTransportStreamTap = @import("demux.zig").startTransportStreamTap;
const demuxPath = @import("frontend.zig").demuxPath;
const dvrPath = @import("frontend.zig").dvrPath;
const frontendPath = @import("frontend.zig").frontendPath;
const ScanTarget = @import("tune.zig").ScanTarget;
const tuneAndWaitForLock = @import("tune.zig").tuneAndWaitForLock;

const LiveSession = @This();

io: std.Io,
adapter_index: u8,
frontend_index: u8,
frontend: ?std.Io.File = null,
dvr: ?std.Io.File = null,
filters: [max_live_pids]?std.Io.File = @splat(null),
filter_count: usize = 0,
allowed_pids: [max_live_pids]u16 = @splat(0),
allowed_count: usize = 0,
service_id: u16,
pmt_pid: u16,
pmt: PmtCollector = .{},
input: [psi.packet_size * 64]u8 = undefined,
pmt_filters_added: bool = false,
raw_mux: bool = false,
/// Audio PIDs the PMT lists but that carried nothing when the client joined
/// (typically an audio-description track off air). They are left out of the
/// PMT this client is sent, for the whole session: FFmpeg cannot identify an
/// audio stream it has no data for, so Plex's probe would wait its full
/// 7-second cap for it.
omitted_pids: [max_omitted_pids]u16 = @splat(0),
omitted_count: usize = 0,
/// The client's PMT is re-packetised, so it keeps its own counter.
pmt_continuity: u4 = 0,

pub const max_omitted_pids = 8;

pub fn sharedFilter(io: std.Io, service_id: u16, pmt_pid: u16) LiveSession {
    var session = LiveSession{ .io = io, .adapter_index = 0, .frontend_index = 0, .service_id = service_id, .pmt_pid = pmt_pid, .pmt = .{ .program_number = service_id }, .raw_mux = true };
    session.allowed_pids[0] = 0x0000;
    session.allowed_pids[1] = pmt_pid;
    session.allowed_count = 2;
    return session;
}

/// Leave these PIDs out of the PMT and the packets sent from now on.
pub fn omitPids(self: *LiveSession, pids: []const u16) void {
    for (pids) |pid| {
        if (self.omitted_count == self.omitted_pids.len) break;
        self.omitted_pids[self.omitted_count] = pid;
        self.omitted_count += 1;
    }
    if (self.pmt_filters_added and self.raw_mux) self.allowPmtPids();
}

fn omits(self: *const LiveSession, pid: u16) bool {
    return std.mem.indexOfScalar(u16, self.omitted_pids[0..self.omitted_count], pid) != null;
}

pub fn servicePids(self: *const LiveSession) []const u16 {
    return if (self.pmt_filters_added) self.pmt.pids[0..self.pmt.pid_count] else &.{};
}

/// Changes whenever the selected service's PID set does, so a shared-MUX
/// caller only re-registers PIDs with the hub when there is news.
pub fn pidGeneration(self: *const LiveSession) u32 {
    return self.pmt.generation;
}

pub fn open(io: std.Io, adapter_index: u8, frontend_index: u8, target: ScanTarget, service_id: u16, pmt_pid: u16) !LiveSession {
    var session = LiveSession{ .io = io, .adapter_index = adapter_index, .frontend_index = frontend_index, .service_id = service_id, .pmt_pid = pmt_pid, .pmt = .{ .program_number = service_id } };
    errdefer session.deinit();
    var frontend_path: [80]u8 = undefined;
    session.frontend = try std.Io.Dir.openFileAbsolute(io, try frontendPath(&frontend_path, adapter_index, frontend_index), .{ .mode = .read_write });
    if (!try tuneAndWaitForLock(io, session.frontend.?, target, .{ .context = null, .on_progress = keepPinTuning })) return error.NoSignalLock;
    try session.addPid(0x0000); // PAT
    try session.addPid(pmt_pid);
    var dvr_path: [80]u8 = undefined;
    session.dvr = try std.Io.Dir.openFileAbsolute(io, try dvrPath(&dvr_path, adapter_index, frontend_index), .{});
    enableNonblocking(&session.dvr.?);
    return session;
}

pub fn deinit(self: *LiveSession) void {
    for (&self.filters) |*filter| {
        if (filter.*) |file| file.close(self.io);
        filter.* = null;
    }
    if (self.dvr) |file| file.close(self.io);
    self.dvr = null;
    if (self.frontend) |file| file.close(self.io);
    self.frontend = null;
}

/// Reads a bounded DVB batch and writes complete selected TS packets into
/// `output`.  A zero result means the device currently has no packet ready.
pub fn read(self: *LiveSession, output: []u8) !usize {
    const dvr = self.dvr orelse return error.StreamClosed;
    var vectors = [_][]u8{&self.input};
    const received = dvr.readStreaming(self.io, &vectors) catch |err| switch (err) {
        error.WouldBlock => return 0,
        else => return err,
    };
    return self.filterPackets(self.input[0..received], output);
}

/// Filters an already-read MUX packet batch for this service. Shared-MUX
/// sessions use this path so one frontend reader can feed many clients.
pub fn filterPackets(self: *LiveSession, input: []const u8, output: []u8) !usize {
    const complete = input.len - (input.len % psi.packet_size);
    var written: usize = 0;
    var offset: usize = 0;
    while (offset < complete and written + psi.packet_size <= output.len) : (offset += psi.packet_size) {
        const packet = input[offset .. offset + psi.packet_size];
        if (packet[0] != 0x47) continue;
        const pid = psi.ts.packetPid(packet);
        if (pid == 0x0000) {
            if (self.selectedPat(packet, output[written .. written + psi.packet_size])) written += psi.packet_size;
            continue;
        }
        if (pid == self.pmt_pid) {
            const seen = self.pmt.sections_seen;
            if (self.pmt.feedPacket(packet)) {
                if (self.raw_mux) self.allowPmtPids() else try self.addPmtFilters();
            }
            // The broadcast PMT is never forwarded as is: each complete
            // repetition is re-sent without the entries a player must not
            // wait for. See PmtCollector.carriesPlayerMedia.
            if (self.pmt.sections_seen != seen) written += self.writePmt(output[written..]);
            continue;
        }
        if (!self.allows(pid)) continue;
        @memcpy(output[written .. written + psi.packet_size], packet);
        written += psi.packet_size;
    }
    return written;
}

/// Packetise the PMT section just completed in `self.pmt`, minus omitted
/// entries. Returns the bytes written; a repetition that does not fit is
/// skipped, and the next one (DVB repeats a PMT at least every 100 ms) is
/// sent instead.
fn writePmt(self: *LiveSession, output: []u8) usize {
    var section: [1024]u8 = undefined;
    const source = self.pmt.section_bytes[0..self.pmt.section_length];
    const length = PmtCollector.rewriteSection(source, self.omitted_pids[0..self.omitted_count], &section) orelse return 0;
    const payload_first = psi.packet_size - 5;
    const payload_rest = psi.packet_size - 4;
    const packets = if (length <= payload_first) 1 else 1 + (length - payload_first + payload_rest - 1) / payload_rest;
    if (packets * psi.packet_size > output.len) return 0;
    var consumed: usize = 0;
    var index: usize = 0;
    while (index < packets) : (index += 1) {
        const packet = output[index * psi.packet_size ..][0..psi.packet_size];
        @memset(packet, 0xff);
        packet[0] = 0x47;
        packet[1] = (if (index == 0) @as(u8, 0x40) else 0) | @as(u8, @truncate(self.pmt_pid >> 8));
        packet[2] = @truncate(self.pmt_pid);
        packet[3] = 0x10 | @as(u8, self.pmt_continuity);
        self.pmt_continuity +%= 1;
        var offset: usize = 4;
        if (index == 0) {
            packet[4] = 0; // pointer field
            offset = 5;
        }
        const count = @min(length - consumed, psi.packet_size - offset);
        @memcpy(packet[offset .. offset + count], section[consumed .. consumed + count]);
        consumed += count;
    }
    return packets * psi.packet_size;
}

fn addPmtFilters(self: *LiveSession) !void {
    self.pmt_filters_added = true;
    for (self.pmt.pids[0..self.pmt.pid_count]) |pid| {
        if (!self.omits(pid)) try self.addPid(pid);
    }
}

fn allowPmtPids(self: *LiveSession) void {
    self.pmt_filters_added = true;
    // Rebuild from scratch: a changed PMT may drop PIDs as well as add
    // them, and a stale PID could belong to another service by now.
    self.allowed_pids[0] = 0x0000;
    self.allowed_pids[1] = self.pmt_pid;
    self.allowed_count = 2;
    for (self.pmt.pids[0..self.pmt.pid_count]) |pid| {
        if (self.allowed_count == self.allowed_pids.len or self.allows(pid) or self.omits(pid)) continue;
        self.allowed_pids[self.allowed_count] = pid;
        self.allowed_count += 1;
    }
}

fn addPid(self: *LiveSession, pid: u16) !void {
    if (self.allows(pid)) return;
    if (self.filter_count == self.filters.len or self.allowed_count == self.allowed_pids.len) return error.TooManyServicePids;
    var path_buffer: [80]u8 = undefined;
    const demux = try std.Io.Dir.openFileAbsolute(self.io, try demuxPath(&path_buffer, self.adapter_index, self.frontend_index), .{});
    errdefer demux.close(self.io);
    if (!startTransportStreamTap(demux, pid)) return error.DemuxFilterFailed;
    self.filters[self.filter_count] = demux;
    self.filter_count += 1;
    self.allowed_pids[self.allowed_count] = pid;
    self.allowed_count += 1;
}

fn allows(self: *const LiveSession, pid: u16) bool {
    for (self.allowed_pids[0..self.allowed_count]) |allowed| if (allowed == pid) return true;
    return false;
}

/// PAT is multiplex-wide.  Replace it with a valid one-program section so
/// players do not select a service whose PMT was intentionally filtered.
fn selectedPat(self: *const LiveSession, source: []const u8, destination: []u8) bool {
    if (source.len != psi.packet_size or destination.len != psi.packet_size or source[1] & 0x40 == 0) return false;
    const adaptation = (source[3] >> 4) & 0x03;
    if (adaptation == 0 or adaptation == 2) return false;
    var offset: usize = 4;
    if (adaptation == 3) {
        if (offset >= source.len) return false;
        offset += @as(usize, source[offset]) + 1;
    }
    if (offset >= source.len) return false;
    offset += @as(usize, source[offset]) + 1; // pointer field
    if (offset + 8 > source.len or source[offset] != 0x00) return false;
    const transport_stream_id = [2]u8{ source[offset + 3], source[offset + 4] };
    @memset(destination, 0xff);
    destination[0] = 0x47;
    destination[1] = 0x40;
    destination[2] = 0x00;
    destination[3] = 0x10 | (source[3] & 0x0f);
    destination[4] = 0;
    destination[5] = 0x00;
    destination[6] = 0xb0;
    destination[7] = 0x0d;
    destination[8] = transport_stream_id[0];
    destination[9] = transport_stream_id[1];
    destination[10] = 0xc1;
    destination[11] = 0;
    destination[12] = 0;
    destination[13] = @truncate(self.service_id >> 8);
    destination[14] = @truncate(self.service_id);
    destination[15] = 0xe0 | @as(u8, @truncate(self.pmt_pid >> 8));
    destination[16] = @truncate(self.pmt_pid);
    const crc = psi.ts.crc32(destination[5..17]);
    std.mem.writeInt(u32, destination[17..21], crc, .big);
    return true;
}

test "selected PAT writes full-width service and PMT IDs as bytes" {
    var source: [psi.packet_size]u8 = @splat(0xff);
    source[0] = 0x47;
    source[1] = 0x40;
    source[2] = 0;
    source[3] = 0x10;
    source[4] = 0; // pointer field
    source[5] = 0x00;
    source[6] = 0xb0;
    source[7] = 0x0d;
    source[8] = 0x10;
    source[9] = 0x4f;
    var destination: [psi.packet_size]u8 = undefined;
    const session = LiveSession{
        .io = std.testing.io,
        .adapter_index = 0,
        .frontend_index = 0,
        .service_id = 4175,
        .pmt_pid = 0x0100,
    };
    try std.testing.expect(session.selectedPat(&source, &destination));
    try std.testing.expectEqual(@as(u8, 0x10), destination[13]);
    try std.testing.expectEqual(@as(u8, 0x4f), destination[14]);
    try std.testing.expectEqual(@as(u8, 0xe1), destination[15]);
    try std.testing.expectEqual(@as(u8, 0x00), destination[16]);
}

test "a shared filter follows a PMT change to the new elementary PIDs" {
    var session = LiveSession.sharedFilter(std.testing.io, 1, 0x0100);
    var pmt: [psi.packet_size]u8 = undefined;
    makePmtPacket(&pmt, 0x0100, 0x0101);
    var output: [psi.packet_size * 4]u8 = undefined;
    _ = try session.filterPackets(&pmt, &output);
    try std.testing.expect(session.allows(0x0101));

    makePmtPacket(&pmt, 0x0100, 0x0105);
    pmt[5 + 5] = 0xc3;
    std.mem.writeInt(u32, pmt[5 + 21 - 4 ..][0..4], psi.ts.crc32(pmt[5 .. 5 + 21 - 4]), .big);
    _ = try session.filterPackets(&pmt, &output);
    try std.testing.expect(session.allows(0x0105));
    try std.testing.expect(!session.allows(0x0101));
}

/// A PMT like ITV1 HD's: video, LATM audio, an audio-description track, and
/// an MHEG object carousel (DSM-CC, stream type 0x0B).
fn testCarouselPmt(packet: *[psi.packet_size]u8) void {
    @memset(packet, 0xff);
    packet[0] = 0x47;
    packet[1] = 0x41;
    packet[2] = 0x00;
    packet[3] = 0x10;
    packet[4] = 0;
    var section = [_]u8{
        0x02, 0xb0, 0x00, 0x00, 0x01, 0xc1, 0x00, 0x00, 0xe1, 0x01, 0xf0, 0x00,
        0x1b, 0xe1, 0x01, 0xf0, 0x00, // video 0x101
        0x11, 0xe1, 0x02, 0xf0, 0x00, // audio 0x102
        0x11, 0xe1, 0x03, 0xf0, 0x00, // audio description 0x103
        0x0b, 0xfe, 0xe6, 0xf0, 0x00, // carousel 0x1ee6
        0x00, 0x00, 0x00, 0x00,
    };
    section[2] = section.len - 3;
    std.mem.writeInt(u32, section[section.len - 4 ..][0..4], psi.ts.crc32(section[0 .. section.len - 4]), .big);
    @memcpy(packet[5 .. 5 + section.len], &section);
}

test "a client's PMT omits data carousels and silent audio, and its packets follow" {
    var session = LiveSession.sharedFilter(std.testing.io, 1, 0x0100);
    session.omitPids(&.{0x0103});
    var input: [psi.packet_size * 3]u8 = undefined;
    testCarouselPmt(input[0..psi.packet_size]);
    for ([_]u16{ 0x1ee6, 0x0101 }, 1..) |pid, index| {
        const packet = input[index * psi.packet_size ..][0..psi.packet_size];
        @memset(packet, 0xff);
        packet[0] = 0x47;
        packet[1] = @truncate(pid >> 8);
        packet[2] = @truncate(pid);
        packet[3] = 0x10;
    }
    var output: [psi.packet_size * 4]u8 = undefined;
    const length = try session.filterPackets(&input, &output);
    // The rewritten PMT and the video packet; never the carousel.
    try std.testing.expectEqual(@as(usize, 2 * psi.packet_size), length);
    try std.testing.expectEqual(@as(u16, 0x0101), psi.ts.packetPid(output[psi.packet_size..]));

    var collector = PmtCollector{};
    try std.testing.expect(collector.feedPacket(output[0..psi.packet_size]));
    try std.testing.expectEqualSlices(u16, &.{ 0x0101, 0x0102 }, collector.pids[0..collector.pid_count]);
    try std.testing.expect(collector.isAudioPid(0x0102));
    try std.testing.expect(!session.allows(0x0103));
    try std.testing.expect(!session.allows(0x1ee6));
}
