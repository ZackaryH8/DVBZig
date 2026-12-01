//! Assembles one service's PMT and publishes its PID set. Unlike a one-shot
//! collector it keeps listening: broadcasters change a PMT mid-programme (an
//! audio-description or subtitle track appears, a regional opt-out swaps
//! PIDs), and a filter that froze on the first PMT would then forward the new
//! table while dropping the elementary streams it describes.

const std = @import("std");
const psi = @import("../psi.zig");
const max_live_pids = @import("demux.zig").max_live_pids;
const VideoCodec = @import("video.zig").VideoCodec;
const videoCodecFor = @import("video.zig").videoCodecFor;

const PmtCollector = @This();

/// The service whose PMT this is; null takes any.
program_number: ?u16 = null,
bytes: [4096]u8 = undefined,
len: usize = 0,
expected: ?usize = null,
/// A valid PMT has been published at least once.
ready: bool = false,
version: u8 = 0,
/// Increments on every published change, so consumers can cheaply notice
/// that `pids` moved.
generation: u32 = 0,
/// Every CRC-valid, applicable PMT section, changed or not.
sections_seen: u32 = 0,
/// The section counted last in `sections_seen`, so a filter can re-emit that
/// exact repetition. A PMT section is at most 1024 bytes long.
section_bytes: [1024]u8 = undefined,
section_length: usize = 0,
/// The service's media PIDs. Section-only data streams (see
/// `carriesPlayerMedia`) are deliberately left out.
pids: [max_live_pids]u16 = @splat(0),
pid_count: usize = 0,
/// Bit `i` is set when `pids[i]` is an audio elementary stream.
audio_mask: u32 = 0,
pcr_pid: u16 = 0x1fff,
/// The first video elementary stream, used to find a decodable start.
video_pid: ?u16 = null,
video_codec: VideoCodec = .unknown,

pub fn feed(self: *PmtCollector, packet: []const u8) void {
    _ = self.feedPacket(packet);
}

/// Returns true when this packet completed a section that changed the
/// published PID set.
pub fn feedPacket(self: *PmtCollector, packet: []const u8) bool {
    if (packet.len != psi.packet_size) return false;
    // A transport-error packet must never contribute bytes to a PSI
    // section. In particular, accepting a corrupt PMT would make a live
    // service select bogus elementary PIDs.
    if (packet[0] != 0x47 or packet[1] & 0x80 != 0) {
        self.resetAssembly();
        return false;
    }
    const adaptation = (packet[3] >> 4) & 0x03;
    if (adaptation == 0) {
        self.resetAssembly();
        return false;
    }
    if (adaptation == 2) return false;
    var offset: usize = 4;
    if (adaptation == 3) {
        offset += @as(usize, packet[offset]) + 1;
    }
    if (offset >= packet.len) {
        if (offset > packet.len) self.resetAssembly();
        return false;
    }
    if (packet[1] & 0x40 == 0) {
        // A continuation without its start cannot be placed.
        return self.len != 0 and self.consume(packet[offset..]);
    }
    const start = offset + 1 + @as(usize, packet[offset]);
    if (start >= packet.len) {
        self.resetAssembly();
        return false;
    }
    // Up to where the pointer field points is the end of the section already
    // under way; a new one starts there (EN 300 468 5.1.2).
    var changed = self.len != 0 and self.consume(packet[offset + 1 .. start]);
    self.resetAssembly();
    if (self.consume(packet[start..])) changed = true;
    return changed;
}

/// Take in section bytes, parsing each section as it completes: one may
/// follow directly on another.
fn consume(self: *PmtCollector, bytes: []const u8) bool {
    var changed = false;
    var rest = bytes;
    while (rest.len > 0) {
        if (self.len == 0 and rest[0] == 0xff) break; // stuffing
        const wanted = (self.expected orelse 3) - self.len;
        const count = @min(wanted, rest.len);
        @memcpy(self.bytes[self.len..][0..count], rest[0..count]);
        self.len += count;
        rest = rest[count..];
        if (self.expected == null) {
            if (self.len < 3) break;
            const expected = 3 + (@as(usize, self.bytes[1] & 0x0f) << 8) + self.bytes[2];
            if (expected > self.bytes.len) {
                self.resetAssembly();
                break;
            }
            self.expected = expected;
        }
        if (self.len < self.expected.?) continue;
        // A section of another table is skipped whole.
        if (self.bytes[0] == 0x02 and self.bytes[1] & 0x80 != 0 and self.parse(self.len)) changed = true;
        self.resetAssembly();
    }
    return changed;
}

fn parse(self: *PmtCollector, length: usize) bool {
    if (length < 16 or length > self.section_bytes.len or psi.ts.crc32(self.bytes[0..length]) != 0) return false;
    if (self.bytes[5] & 0x01 == 0) return false; // not yet applicable
    // PMT sections of several services may share a PID.
    if (self.program_number) |wanted| if (psi.ts.readU16(self.bytes[3..5]) != wanted) return false;
    self.sections_seen +%= 1;
    @memcpy(self.section_bytes[0..length], self.bytes[0..length]);
    self.section_length = length;
    const version = (self.bytes[5] >> 1) & 0x1f;
    if (self.ready and version == self.version) return false;
    const end = length - 4; // CRC32
    const program_info_length = (@as(usize, self.bytes[10] & 0x0f) << 8) | self.bytes[11];
    var offset: usize = 12 + program_info_length;
    if (offset > end) return false;
    // Validate the entire section before changing the published PID set.
    while (offset < end) {
        if (end - offset < 5) return false;
        const descriptor_length = (@as(usize, self.bytes[offset + 3] & 0x0f) << 8) | self.bytes[offset + 4];
        if (descriptor_length > end - offset - 5) return false;
        offset += 5 + descriptor_length;
    }
    var next = PmtCollector{};
    next.pcr_pid = (@as(u16, self.bytes[8] & 0x1f) << 8) | self.bytes[9];
    next.addPid(next.pcr_pid);
    offset = 12 + program_info_length;
    while (offset < end) {
        const stream_type = self.bytes[offset];
        const pid = (@as(u16, self.bytes[offset + 1] & 0x1f) << 8) | self.bytes[offset + 2];
        const descriptor_length = (@as(usize, self.bytes[offset + 3] & 0x0f) << 8) | self.bytes[offset + 4];
        const descriptors = self.bytes[offset + 5 .. offset + 5 + descriptor_length];
        offset += 5 + descriptor_length;
        if (!carriesPlayerMedia(stream_type)) continue;
        next.addPid(pid);
        if (isAudioStream(stream_type, descriptors)) {
            for (next.pids[0..next.pid_count], 0..) |known, index| {
                if (known == pid) next.audio_mask |= @as(u32, 1) << @intCast(index);
            }
        }
        const codec = videoCodecFor(stream_type);
        if (next.video_pid == null and codec != .unknown) {
            next.video_pid = pid;
            next.video_codec = codec;
        }
    }
    if (next.pid_count == 0) return false;
    self.pids = next.pids;
    self.pid_count = next.pid_count;
    self.audio_mask = next.audio_mask;
    self.pcr_pid = next.pcr_pid;
    self.video_pid = next.video_pid;
    self.video_codec = next.video_codec;
    self.version = version;
    self.ready = true;
    self.generation +%= 1;
    return true;
}

fn addPid(self: *PmtCollector, pid: u16) void {
    if (pid == 0x1fff) return;
    for (self.pids[0..self.pid_count]) |existing| if (existing == pid) return;
    if (self.pid_count == self.pids.len) return;
    self.pids[self.pid_count] = pid;
    self.pid_count += 1;
}

fn resetAssembly(self: *PmtCollector) void {
    self.len = 0;
    self.expected = null;
}

/// Whether a section has been started and not yet finished.
pub fn assembling(self: *const PmtCollector) bool {
    return self.len != 0;
}

/// Whether `pid` is one of the service's audio streams.
pub fn isAudioPid(self: *const PmtCollector, pid: u16) bool {
    for (self.pids[0..self.pid_count], 0..) |known, index| {
        if (known == pid) return self.audio_mask & (@as(u32, 1) << @intCast(index)) != 0;
    }
    return false;
}

/// False for stream types that carry only PSI-style sections rather than PES
/// media (ISO/IEC 13818-1 table 2-34): private sections (0x05, e.g. the HbbTV
/// AIT) and DSM-CC (0x0A-0x0D, the MHEG/red-button object carousels). No
/// player decodes them, and FFmpeg cannot assign them a codec. Because
/// `avformat_find_stream_info` waits for every stream in the PMT, leaving
/// them listed made Plex's recorder probe run to its 7-second cap.
pub fn carriesPlayerMedia(stream_type: u8) bool {
    return switch (stream_type) {
        0x05, 0x0a...0x0d => false,
        else => true,
    };
}

fn isAudioStream(stream_type: u8, descriptors: []const u8) bool {
    switch (stream_type) {
        0x03, 0x04, 0x0f, 0x11, 0x1c, 0x81, 0x87 => return true,
        0x06 => {},
        else => return false,
    }
    // DVB carries AC-3, E-AC-3, DTS and AAC as private PES, identified by
    // their descriptors (EN 300 468).
    var offset: usize = 0;
    while (offset + 2 <= descriptors.len) {
        switch (descriptors[offset]) {
            0x6a, 0x7a, 0x7b, 0x7c => return true,
            else => {},
        }
        offset += 2 + @as(usize, descriptors[offset + 1]);
    }
    return false;
}

/// Copy a complete, CRC-valid PMT `section` into `out` without the entries
/// a player must not be offered: section-only data streams, and the PIDs in
/// `omit`. Returns the new section's length, or null when `out` is too small.
/// The version number is kept: for a fixed `omit` list the output is a pure
/// function of the broadcast section, so its version semantics still hold.
pub fn rewriteSection(section: []const u8, omit: []const u16, out: []u8) ?usize {
    if (section.len < 16 or out.len < section.len) return null;
    const end = section.len - 4;
    const program_info_length = (@as(usize, section[10] & 0x0f) << 8) | section[11];
    var offset: usize = 12 + program_info_length;
    if (offset > end) return null;
    @memcpy(out[0..offset], section[0..offset]);
    var written = offset;
    while (offset + 5 <= end) {
        const stream_type = section[offset];
        const pid = (@as(u16, section[offset + 1] & 0x1f) << 8) | section[offset + 2];
        const entry_length = 5 + ((@as(usize, section[offset + 3] & 0x0f) << 8) | section[offset + 4]);
        if (offset + entry_length > end) return null;
        const omitted = !carriesPlayerMedia(stream_type) or std.mem.indexOfScalar(u16, omit, pid) != null;
        if (!omitted) {
            @memcpy(out[written .. written + entry_length], section[offset .. offset + entry_length]);
            written += entry_length;
        }
        offset += entry_length;
    }
    const section_length = written + 4 - 3;
    out[1] = (out[1] & 0xf0) | @as(u8, @truncate(section_length >> 8));
    out[2] = @truncate(section_length);
    std.mem.writeInt(u32, out[written..][0..4], psi.ts.crc32(out[0..written]), .big);
    return written + 4;
}

pub fn makePmtPacket(packet: *[psi.packet_size]u8, pcr_pid: u16, elementary_pid: u16) void {
    @memset(packet, 0xff);
    packet[0] = 0x47;
    packet[1] = 0x41; // payload-unit start plus PID 0x100
    packet[2] = 0x00;
    packet[3] = 0x10; // payload only
    packet[4] = 0; // pointer field
    var section = [_]u8{
        0x02,               0xb0, 0x12, // PMT, section length 18
        0x00,               0x01, 0xc1,
        0x00,               0x00, 0xe0 | @as(u8, @truncate(pcr_pid >> 8)),
        @truncate(pcr_pid),
        0xf0,                      0x00, // no programme descriptors
        0x1b,                      0xe0 | @as(u8, @truncate(elementary_pid >> 8)),
        @truncate(elementary_pid), 0xf0,
        0x00,                      0x00,
        0x00,                      0x00,
        0x00,
    };
    const crc = psi.ts.crc32(section[0 .. section.len - 4]);
    std.mem.writeInt(u32, section[section.len - 4 ..], crc, .big);
    @memcpy(packet[5 .. 5 + section.len], &section);
}

test "PMT collector selects PCR and elementary stream PIDs" {
    var packet: [psi.packet_size]u8 = undefined;
    makePmtPacket(&packet, 0x0100, 0x0101);
    var collector = PmtCollector{};
    collector.feed(&packet);
    try std.testing.expect(collector.ready);
    try std.testing.expectEqual(@as(usize, 2), collector.pid_count);
    try std.testing.expectEqual(@as(u16, 0x100), collector.pids[0]);
    try std.testing.expectEqual(@as(u16, 0x101), collector.pids[1]);
}

test "PMT collector rejects a corrupt section and recovers on the next repeat" {
    var corrupt: [psi.packet_size]u8 = undefined;
    makePmtPacket(&corrupt, 0x0100, 0x0101);
    corrupt[14] ^= 0x01; // Change PCR without updating the PMT CRC.
    var valid: [psi.packet_size]u8 = undefined;
    makePmtPacket(&valid, 0x0120, 0x0121);

    var collector = PmtCollector{};
    collector.feed(&corrupt);
    try std.testing.expect(!collector.ready);
    try std.testing.expectEqual(@as(usize, 0), collector.pid_count);

    collector.feed(&valid);
    try std.testing.expect(collector.ready);
    try std.testing.expectEqual(@as(usize, 2), collector.pid_count);
    try std.testing.expectEqual(@as(u16, 0x0120), collector.pids[0]);
    try std.testing.expectEqual(@as(u16, 0x0121), collector.pids[1]);
}

test "a changed PMT replaces the published PID set" {
    var first: [psi.packet_size]u8 = undefined;
    makePmtPacket(&first, 0x0100, 0x0101);
    var collector = PmtCollector{};
    try std.testing.expect(collector.feedPacket(&first));
    try std.testing.expectEqual(@as(?u16, 0x0101), collector.video_pid);
    try std.testing.expectEqual(VideoCodec.h264, collector.video_codec);
    // The same version repeating is not news.
    try std.testing.expect(!collector.feedPacket(&first));

    // Version 1 moves the video PID.
    var second: [psi.packet_size]u8 = undefined;
    makePmtPacket(&second, 0x0100, 0x0105);
    second[5 + 5] = 0xc3; // version 1, current
    const crc = psi.ts.crc32(second[5 .. 5 + 21 - 4]);
    std.mem.writeInt(u32, second[5 + 21 - 4 ..][0..4], crc, .big);
    try std.testing.expect(collector.feedPacket(&second));
    try std.testing.expectEqual(@as(u8, 1), collector.version);
    try std.testing.expectEqual(@as(?u16, 0x0105), collector.video_pid);
    try std.testing.expectEqual(@as(u16, 0x0105), collector.pids[1]);
}

/// A 221-byte PMT section: too long for one packet.
fn testLongSection(section: *[221]u8, program: u8, video_pid: u8) void {
    section.* = @splat(0);
    const head = [_]u8{ 0x02, 0xb0, 221 - 3, 0, program, 0xc1, 0, 0, 0xe1, video_pid, 0xf0, 0, 0x1b, 0xe1, video_pid, 0xf0, 200, 0x80, 198 };
    @memcpy(section[0..head.len], &head);
    std.mem.writeInt(u32, section[217..221], psi.ts.crc32(section[0..217]), .big);
}

/// Back-to-back sections, packed with no gap: the second starts in the packet
/// in which the first ends.
fn testPackedPackets(packets: *[3][psi.packet_size]u8, first: *const [221]u8, second: *const [221]u8) void {
    const tail = 221 - 183;
    const room = 183 - tail;
    packets.* = @splat(@splat(0xff));
    packets[0][0..5].* = .{ 0x47, 0x41, 0x00, 0x10, 0 };
    @memcpy(packets[0][5..], first[0..183]);
    packets[1][0..5].* = .{ 0x47, 0x41, 0x00, 0x11, tail };
    @memcpy(packets[1][5..][0..tail], first[183..]);
    @memcpy(packets[1][5 + tail ..], second[0..room]);
    packets[2][0..4].* = .{ 0x47, 0x01, 0x00, 0x12 };
    @memcpy(packets[2][4..][0 .. 221 - room], second[room..]);
}

test "EN 300 468 5.1.2: a section may end in the packet where the next starts" {
    var section: [221]u8 = undefined;
    testLongSection(&section, 1, 5);
    var packets: [3][psi.packet_size]u8 = undefined;
    testPackedPackets(&packets, &section, &section);
    var collector = PmtCollector{};
    try std.testing.expect(!collector.feedPacket(&packets[0]));
    try std.testing.expect(collector.feedPacket(&packets[1]));
    try std.testing.expect(collector.assembling());
    // The finished section is still there to re-emit.
    try std.testing.expectEqualSlices(u8, &section, collector.section_bytes[0..collector.section_length]);
    try std.testing.expect(!collector.feedPacket(&packets[2]));
    try std.testing.expectEqual(@as(u32, 2), collector.sections_seen);
}

test "a PMT PID shared by two services gives each its own" {
    var first: [221]u8 = undefined;
    var second: [221]u8 = undefined;
    testLongSection(&first, 1, 5);
    testLongSection(&second, 2, 9);
    var packets: [3][psi.packet_size]u8 = undefined;
    testPackedPackets(&packets, &first, &second);
    for ([_]u16{ 1, 2 }, [_]u16{ 0x105, 0x109 }) |program, video_pid| {
        var collector = PmtCollector{ .program_number = program };
        for (&packets) |*packet| collector.feed(packet);
        try std.testing.expectEqual(@as(u32, 1), collector.sections_seen);
        try std.testing.expectEqual(@as(?u16, video_pid), collector.video_pid);
    }
}

test "a section of another table ahead of the PMT is skipped" {
    var pmt: [psi.packet_size]u8 = undefined;
    makePmtPacket(&pmt, 0x0100, 0x0101);
    var packet: [psi.packet_size]u8 = @splat(0xff);
    packet[0..10].* = .{ 0x47, 0x41, 0x00, 0x10, 0, 0xc0, 0x30, 0x02, 0xaa, 0xbb };
    @memcpy(packet[10..][0..21], pmt[5..26]);
    var collector = PmtCollector{};
    try std.testing.expect(collector.feedPacket(&packet));
}
