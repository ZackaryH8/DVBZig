//! MPEG-2 transport stream packets and PSI section framing.

const std = @import("std");

pub const packet_size = 188;
const max_section_size = 4096;

/// Tracks which sections of a multi-section table have been received for its
/// current version. SDT and NIT routinely span several sections on busy UK
/// multiplexes; treating the first one as the whole table is how a scan used
/// to finish with services but no channel numbers.
pub const TableProgress = struct {
    seen: bool = false,
    version: u8 = 0,
    last_section: u8 = 0,
    sections: std.StaticBitSet(256) = .initEmpty(),

    pub fn record(self: *TableProgress, section: []const u8) void {
        if (section.len < 8) return;
        const version = (section[5] >> 1) & 0x1f;
        const number = section[6];
        const last = section[7];
        if (!self.seen or version != self.version or last != self.last_section) {
            self.* = .{ .seen = true, .version = version, .last_section = last };
        }
        if (number <= last) self.sections.set(number);
    }

    pub fn complete(self: *const TableProgress) bool {
        if (!self.seen) return false;
        var index: usize = 0;
        while (index <= self.last_section) : (index += 1) {
            if (!self.sections.isSet(index)) return false;
        }
        return true;
    }
};

pub const SectionAssembler = struct {
    bytes: [max_section_size]u8 = undefined,
    len: usize = 0,
    expected_len: ?usize = null,
    last_continuity_counter: ?u4 = null,

    pub fn reset(self: *SectionAssembler) void {
        self.len = 0;
        self.expected_len = null;
    }
};

pub fn readU16(bytes: []const u8) u16 {
    return std.mem.readInt(u16, bytes[0..2], .big);
}

/// The 13-bit packet identifier of a transport stream packet.
pub fn packetPid(packet: []const u8) u16 {
    return (@as(u16, packet[1] & 0x1f) << 8) | packet[2];
}

/// The CRC-32 carried by every PSI section (ISO/IEC 13818-1 annex A). Run over
/// a whole section including its trailing CRC, it yields zero when intact.
pub fn crc32(bytes: []const u8) u32 {
    return std.hash.crc.Crc32Mpeg2.hash(bytes);
}

pub fn sectionCrcValid(section: []const u8) bool {
    return section.len >= 4 and crc32(section) == 0;
}

pub fn appendCrc(buffer: []u8, payload_length: usize) usize {
    std.mem.writeInt(u32, buffer[payload_length..][0..4], crc32(buffer[0..payload_length]), .big);
    return payload_length + 4;
}

pub fn packetFor(buffer: *[packet_size]u8, pid: u16, continuity_counter: u4, section: []const u8) void {
    buffer.* = @splat(0xff);
    buffer[0] = 0x47;
    buffer[1] = 0x40 | @as(u8, @truncate(pid >> 8));
    buffer[2] = @truncate(pid);
    buffer[3] = @as(u8, 0x10) | @as(u8, continuity_counter);
    buffer[4] = 0;
    @memcpy(buffer[5 .. 5 + section.len], section);
}
