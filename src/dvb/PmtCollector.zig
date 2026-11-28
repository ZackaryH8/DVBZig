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
/// Length of the section counted last in `sections_seen`. Until the next
/// packet is fed, `bytes[0..section_length]` still holds it, so a filter can
/// re-emit that exact repetition.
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
    if (packet[1] & 0x40 != 0) {
        const pointer = packet[offset];
        if (@as(usize, pointer) >= packet.len - offset) {
            self.resetAssembly();
            return false;
        }
        offset += @as(usize, pointer) + 1;
        self.len = 0;
        self.expected = null;
    } else if (self.len == 0) {
        // A continuation without its start cannot be placed.
        return false;
    }
    if (offset >= packet.len or self.len == self.bytes.len) return false;
    const count = @min(packet.len - offset, self.bytes.len - self.len);
    @memcpy(self.bytes[self.len .. self.len + count], packet[offset .. offset + count]);
    self.len += count;
    if (self.expected == null and self.len >= 3) {
        // PMT carries section syntax and a CRC. Reject an invalid start
        // immediately so the next repeated PMT can begin cleanly.
        if (self.bytes[0] != 0x02 or self.bytes[1] & 0x80 == 0) {
            self.resetAssembly();
            return false;
        }
        self.expected = 3 + (@as(usize, self.bytes[1] & 0x0f) << 8) + self.bytes[2];
        if (self.expected.? < 16 or self.expected.? > self.bytes.len) {
            self.resetAssembly();
            return false;
        }
    }
    const expected = self.expected orelse return false;
    if (self.len < expected) return false;
    const changed = self.parse(expected);
    self.resetAssembly();
    return changed;
}

fn parse(self: *PmtCollector, length: usize) bool {
    if (length < 16 or length > self.len or psi.ts.crc32(self.bytes[0..length]) != 0) return false;
    if (self.bytes[5] & 0x01 == 0) return false; // not yet applicable
    self.sections_seen +%= 1;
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
