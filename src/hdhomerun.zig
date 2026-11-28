const std = @import("std");

/// HDHomeRun device emulation, split from the HTTP routes because the protocol
/// has a binary half: Plex finds a tuner by broadcasting on UDP 65001 before it
/// ever makes an HTTP request.
///
/// The goal is only to look like a network tuner well enough for Plex and
/// similar clients to adopt DVBZig as a DVR source. Nothing here talks to DVB
/// hardware; the lineup is resolved from the catalogue by `lineup.zig` and the
/// stream is served by the existing live-stream path.
pub const discovery_port: u16 = 65001;

/// Packet types from libhdhomerun's wire protocol.
pub const type_discover_request: u16 = 0x0002;
pub const type_discover_reply: u16 = 0x0003;

/// TLV tags used by a discovery exchange.
pub const tag_device_type: u8 = 0x01;
pub const tag_device_id: u8 = 0x02;
pub const tag_tuner_count: u8 = 0x10;
pub const tag_device_auth_str: u8 = 0x2B;
pub const tag_base_url: u8 = 0x2A;
pub const tag_lineup_url: u8 = 0x27;

pub const device_type_tuner: u32 = 0x00000001;
pub const device_type_wildcard: u32 = 0xFFFFFFFF;
pub const device_id_wildcard: u32 = 0xFFFFFFFF;

/// libhdhomerun rejects a device id whose nibbles do not XOR to zero under this
/// substitution, and a rejected id makes a client ignore the device outright.
const checksum_lookup = [16]u8{ 0xA, 0x5, 0xF, 0x6, 0x7, 0xC, 0x1, 0xB, 0x9, 0x2, 0x8, 0xD, 0x4, 0x3, 0xE, 0x0 };

pub fn validDeviceId(device_id: u32) bool {
    var checksum: u8 = 0;
    checksum ^= checksum_lookup[(device_id >> 28) & 0x0F];
    checksum ^= @intCast((device_id >> 24) & 0x0F);
    checksum ^= checksum_lookup[(device_id >> 20) & 0x0F];
    checksum ^= @intCast((device_id >> 16) & 0x0F);
    checksum ^= checksum_lookup[(device_id >> 12) & 0x0F];
    checksum ^= @intCast((device_id >> 8) & 0x0F);
    checksum ^= checksum_lookup[(device_id >> 4) & 0x0F];
    checksum ^= @intCast(device_id & 0x0F);
    return checksum == 0;
}

/// Force `seed` into a well-formed device id by rewriting only its low nibble.
/// That nibble contributes to the checksum directly rather than through the
/// lookup table, so the correcting value is just the XOR of the other terms.
pub fn deviceIdFromSeed(seed: u32) u32 {
    const base = seed & 0xFFFFFFF0;
    var checksum: u8 = 0;
    checksum ^= checksum_lookup[(base >> 28) & 0x0F];
    checksum ^= @intCast((base >> 24) & 0x0F);
    checksum ^= checksum_lookup[(base >> 20) & 0x0F];
    checksum ^= @intCast((base >> 16) & 0x0F);
    checksum ^= checksum_lookup[(base >> 12) & 0x0F];
    checksum ^= @intCast((base >> 8) & 0x0F);
    checksum ^= checksum_lookup[(base >> 4) & 0x0F];
    return base | checksum;
}

/// CRC-32/ISO-HDLC, appended little-endian. libhdhomerun computes it over the
/// header and payload but not over the checksum field itself.
pub fn crc32(data: []const u8) u32 {
    return std.hash.Crc32.hash(data);
}

/// Builds a discovery packet into `buffer`: a 2-byte type, a 2-byte payload
/// length, the TLV payload, then the CRC.
pub const Builder = struct {
    buffer: []u8,
    length: usize = 4,

    pub fn init(buffer: []u8) Builder {
        return .{ .buffer = buffer };
    }

    pub fn addU8(self: *Builder, tag: u8, value: u8) !void {
        if (self.length + 3 > self.buffer.len) return error.NoSpaceLeft;
        self.buffer[self.length] = tag;
        self.buffer[self.length + 1] = 1;
        self.buffer[self.length + 2] = value;
        self.length += 3;
    }

    pub fn addU32(self: *Builder, tag: u8, value: u32) !void {
        if (self.length + 6 > self.buffer.len) return error.NoSpaceLeft;
        self.buffer[self.length] = tag;
        self.buffer[self.length + 1] = 4;
        std.mem.writeInt(u32, self.buffer[self.length + 2 ..][0..4], value, .big);
        self.length += 6;
    }

    /// Only lengths below 128 are emitted; every string this device sends (a
    /// base URL) is far shorter, and the multi-byte length form would otherwise
    /// need handling on both sides.
    pub fn addString(self: *Builder, tag: u8, value: []const u8) !void {
        if (value.len > 127) return error.StringTooLong;
        if (self.length + 2 + value.len > self.buffer.len) return error.NoSpaceLeft;
        self.buffer[self.length] = tag;
        self.buffer[self.length + 1] = @intCast(value.len);
        @memcpy(self.buffer[self.length + 2 ..][0..value.len], value);
        self.length += 2 + value.len;
    }

    pub fn finish(self: *Builder, packet_type: u16) ![]const u8 {
        if (self.length + 4 > self.buffer.len) return error.NoSpaceLeft;
        const payload_length: u16 = @intCast(self.length - 4);
        std.mem.writeInt(u16, self.buffer[0..2], packet_type, .big);
        std.mem.writeInt(u16, self.buffer[2..4], payload_length, .big);
        const crc = crc32(self.buffer[0..self.length]);
        std.mem.writeInt(u32, self.buffer[self.length..][0..4], crc, .little);
        self.length += 4;
        return self.buffer[0..self.length];
    }
};

pub const Request = struct {
    device_type: u32 = device_type_wildcard,
    device_id: u32 = device_id_wildcard,
};

/// Parses a discovery request, rejecting anything whose framing or CRC does not
/// hold. A malformed datagram on a LAN port is not worth guessing about.
pub fn parseRequest(datagram: []const u8) ?Request {
    if (datagram.len < 8) return null;
    const packet_type = std.mem.readInt(u16, datagram[0..2], .big);
    if (packet_type != type_discover_request) return null;
    const payload_length = std.mem.readInt(u16, datagram[2..4], .big);
    const total = 4 + @as(usize, payload_length);
    if (total + 4 > datagram.len) return null;
    const expected = std.mem.readInt(u32, datagram[total..][0..4], .little);
    if (crc32(datagram[0..total]) != expected) return null;

    var request = Request{};
    var index: usize = 4;
    while (index + 2 <= total) {
        const tag = datagram[index];
        const length = datagram[index + 1];
        // The multi-byte length form is unused by real discovery requests.
        if (length > 127) return null;
        const value_start = index + 2;
        const value_end = value_start + length;
        if (value_end > total) return null;
        const value = datagram[value_start..value_end];
        switch (tag) {
            tag_device_type => if (length == 4) {
                request.device_type = std.mem.readInt(u32, value[0..4], .big);
            },
            tag_device_id => if (length == 4) {
                request.device_id = std.mem.readInt(u32, value[0..4], .big);
            },
            else => {},
        }
        index = value_end;
    }
    return request;
}

/// Whether a parsed request is asking for this device.
pub fn matches(request: Request, device_id: u32) bool {
    const type_ok = request.device_type == device_type_wildcard or request.device_type == device_type_tuner;
    const id_ok = request.device_id == device_id_wildcard or request.device_id == device_id;
    return type_ok and id_ok;
}

pub fn buildReply(buffer: []u8, device_id: u32, tuner_count: u8, base_url: []const u8) ![]const u8 {
    var builder = Builder.init(buffer);
    try builder.addU32(tag_device_type, device_type_tuner);
    try builder.addU32(tag_device_id, device_id);
    try builder.addString(tag_base_url, base_url);
    try builder.addU8(tag_tuner_count, tuner_count);
    return builder.finish(type_discover_reply);
}

test "device ids are corrected to a valid checksum" {
    try std.testing.expect(validDeviceId(deviceIdFromSeed(0x12345678)));
    try std.testing.expect(validDeviceId(deviceIdFromSeed(0x00000000)));
    try std.testing.expect(validDeviceId(deviceIdFromSeed(0xFFFFFFFF)));
    // Correction must not disturb the high 28 bits, which carry the identity.
    try std.testing.expectEqual(@as(u32, 0x12345670), deviceIdFromSeed(0x12345678) & 0xFFFFFFF0);
}

test "crc32 matches the standard vector" {
    // "123456789" is the conventional CRC-32/ISO-HDLC check value.
    try std.testing.expectEqual(@as(u32, 0xCBF43926), crc32("123456789"));
}

test "a built reply parses back with an intact crc" {
    var buffer: [256]u8 = undefined;
    const reply = try buildReply(&buffer, 0x10345678, 3, "http://192.168.1.10:6565");
    try std.testing.expectEqual(@as(u16, type_discover_reply), std.mem.readInt(u16, reply[0..2], .big));
    const payload_length = std.mem.readInt(u16, reply[2..4], .big);
    try std.testing.expectEqual(reply.len, 4 + @as(usize, payload_length) + 4);
    const crc = std.mem.readInt(u32, reply[reply.len - 4 ..][0..4], .little);
    try std.testing.expectEqual(crc32(reply[0 .. reply.len - 4]), crc);
}

test "a wildcard request matches any tuner" {
    var buffer: [64]u8 = undefined;
    var builder = Builder.init(&buffer);
    try builder.addU32(tag_device_type, device_type_wildcard);
    try builder.addU32(tag_device_id, device_id_wildcard);
    const datagram = try builder.finish(type_discover_request);

    const request = parseRequest(datagram) orelse return error.TestUnexpectedResult;
    try std.testing.expect(matches(request, 0x10345678));
}

test "a request aimed at another device is ignored" {
    var buffer: [64]u8 = undefined;
    var builder = Builder.init(&buffer);
    try builder.addU32(tag_device_type, device_type_tuner);
    try builder.addU32(tag_device_id, 0xAABBCCDD);
    const datagram = try builder.finish(type_discover_request);

    const request = parseRequest(datagram) orelse return error.TestUnexpectedResult;
    try std.testing.expect(!matches(request, 0x10345678));
}

test "corrupt datagrams are rejected rather than guessed at" {
    var buffer: [64]u8 = undefined;
    var builder = Builder.init(&buffer);
    try builder.addU32(tag_device_type, device_type_wildcard);
    const datagram = try builder.finish(type_discover_request);
    try std.testing.expect(parseRequest(datagram) != null);

    // A flipped payload byte must fail the CRC.
    var corrupted: [64]u8 = undefined;
    @memcpy(corrupted[0..datagram.len], datagram);
    corrupted[5] ^= 0xFF;
    try std.testing.expect(parseRequest(corrupted[0..datagram.len]) == null);

    // A truncated datagram has no CRC to check.
    try std.testing.expect(parseRequest(datagram[0 .. datagram.len - 2]) == null);

    // A reply is not a request.
    const reply = try buildReply(&buffer, 0x10345678, 1, "http://127.0.0.1:6565");
    try std.testing.expect(parseRequest(reply) == null);
}

test "a declared length running past the packet is rejected" {
    var buffer: [64]u8 = undefined;
    std.mem.writeInt(u16, buffer[0..2], type_discover_request, .big);
    std.mem.writeInt(u16, buffer[2..4], 6, .big);
    buffer[4] = tag_device_type;
    // Claims 32 bytes of value inside a 6-byte payload.
    buffer[5] = 32;
    @memset(buffer[6..10], 0);
    const crc = crc32(buffer[0..10]);
    std.mem.writeInt(u32, buffer[10..14], crc, .little);
    try std.testing.expect(parseRequest(buffer[0..14]) == null);
}

test {
    _ = @import("hdhomerun/discovery.zig");
    _ = @import("hdhomerun/ssdp.zig");
}
