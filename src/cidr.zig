const std = @import("std");

/// One `address/prefix` entry of `DVBZIG_TRUSTED_NETWORKS`, held in the IPv6
/// address space: an IPv4 network is mapped to `::ffff:0:0/96` so one
/// comparison serves both families.
pub const Network = struct {
    bytes: [16]u8,
    prefix_bits: u8,

    pub fn contains(self: Network, client: [16]u8) bool {
        const whole_bytes = self.prefix_bits / 8;
        if (!std.mem.eql(u8, client[0..whole_bytes], self.bytes[0..whole_bytes])) return false;
        const remaining_bits: u3 = @intCast(self.prefix_bits % 8);
        if (remaining_bits == 0) return true;
        const mask: u8 = @truncate(@as(u16, 0xff00) >> remaining_bits);
        return (client[whole_bytes] & mask) == (self.bytes[whole_bytes] & mask);
    }
};

/// Parse one entry, or return null when it is not a CIDR. A bare address with
/// no prefix is refused rather than read as a single host, so a typo can never
/// quietly mean something other than what the operator wrote.
pub fn parse(untrimmed: []const u8) ?Network {
    const entry = std.mem.trim(u8, untrimmed, " \t");
    const slash = std.mem.indexOfScalar(u8, entry, '/') orelse return null;
    const address = entry[0..slash];
    const declared = std.fmt.parseInt(u8, entry[slash + 1 ..], 10) catch return null;
    if (std.mem.indexOfScalar(u8, address, ':') != null) {
        if (declared > 128) return null;
        const network = std.Io.net.Ip6Address.parse(address, 0) catch return null;
        return .{ .bytes = network.bytes, .prefix_bits = declared };
    }
    if (declared > 32) return null;
    const network = std.Io.net.Ip4Address.parse(address, 0) catch return null;
    return .{ .bytes = std.Io.net.Ip6Address.fromIp4(network).bytes, .prefix_bits = 96 + declared };
}

/// Blank entries (a trailing comma, say) are allowed and ignored.
pub fn isBlank(entry: []const u8) bool {
    return std.mem.trim(u8, entry, " \t").len == 0;
}

/// The first entry of a comma-separated list that is not a valid CIDR, so
/// startup can name it. Null when every entry parses.
pub fn firstInvalid(list: []const u8) ?[]const u8 {
    var entries = std.mem.splitScalar(u8, list, ',');
    while (entries.next()) |entry| {
        if (isBlank(entry)) continue;
        if (parse(entry) == null) return std.mem.trim(u8, entry, " \t");
    }
    return null;
}

test "every documented form parses and typos are named" {
    try std.testing.expect(firstInvalid("127.0.0.0/8, ::1/128,192.168.0.0/16,fc00::/7,") == null);
    try std.testing.expectEqualStrings("192.168.1.0", firstInvalid("10.0.0.0/8,192.168.1.0").?);
    try std.testing.expectEqualStrings("192.168.0.0/33", firstInvalid("192.168.0.0/33").?);
    try std.testing.expectEqualStrings("lan", firstInvalid(" lan ").?);
    try std.testing.expect(firstInvalid("") == null);
}
