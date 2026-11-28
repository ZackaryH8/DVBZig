const std = @import("std");
const httpz = @import("httpz");
const App = @import("app.zig").App;
const cidr = @import("../cidr.zig");

/// The LAN allow-list that guards every endpoint a media player opens outside
/// the browser cookie jar: the raw transport stream and the whole HDHomeRun
/// surface.  `DVBZIG_TRUSTED_NETWORKS` is the only boundary those endpoints
/// have, so it is shared here rather than duplicated per router.
pub fn allows(app: *App, req: *httpz.Request) bool {
    return contains(app.settings.trusted_networks, clientBytes(req));
}

pub fn clientBytes(req: *httpz.Request) [16]u8 {
    return switch (req.address) {
        .ip4 => |ip4| std.Io.net.Ip6Address.fromIp4(ip4).bytes,
        .ip6 => |ip6| ip6.bytes,
    };
}

/// Both families are compared in the IPv6 address space, with IPv4 entries and
/// IPv4 clients mapped to `::ffff:0:0/96`. A v4-mapped client therefore still
/// matches an IPv4 CIDR, while a real IPv6 client (a browser or player reaching
/// `localhost` over `::1`) is no longer rejected outright.
pub fn contains(trusted_networks: []const u8, client: [16]u8) bool {
    var entries = std.mem.splitScalar(u8, trusted_networks, ',');
    while (entries.next()) |entry| {
        const network = cidr.parse(entry) orelse continue;
        if (network.contains(client)) return true;
    }
    return false;
}

fn ip4Client(text: []const u8) [16]u8 {
    return std.Io.net.Ip6Address.fromIp4(std.Io.net.Ip4Address.parse(text, 0) catch unreachable).bytes;
}

fn ip6Client(text: []const u8) [16]u8 {
    return (std.Io.net.Ip6Address.parse(text, 0) catch unreachable).bytes;
}

test "trusted networks admit both address families" {
    const defaults = "127.0.0.1/32,::1/128,192.168.0.0/16";
    try std.testing.expect(contains(defaults, ip4Client("127.0.0.1")));
    try std.testing.expect(contains(defaults, ip4Client("192.168.1.40")));
    // A browser or player resolving `localhost` reaches the socket over ::1.
    try std.testing.expect(contains(defaults, ip6Client("::1")));
    // IPv4-mapped clients must still match the plain IPv4 entries.
    try std.testing.expect(contains(defaults, ip6Client("::ffff:192.168.1.40")));
    try std.testing.expect(!contains(defaults, ip4Client("10.0.0.5")));
    try std.testing.expect(!contains(defaults, ip6Client("fe80::1")));
    // An IPv6 loopback must not be reachable through an IPv4-only allow-list.
    try std.testing.expect(!contains("127.0.0.1/32", ip6Client("::1")));
}

test "trusted network prefixes mask partial bytes" {
    try std.testing.expect(contains("192.168.4.0/22", ip4Client("192.168.7.255")));
    try std.testing.expect(!contains("192.168.4.0/22", ip4Client("192.168.8.0")));
    try std.testing.expect(contains("2001:db8::/32", ip6Client("2001:db8:1234::9")));
    try std.testing.expect(!contains("2001:db8::/32", ip6Client("2001:db9::1")));
    // An IPv4 default route covers every IPv4 client but no native IPv6 one;
    // only an IPv6 default route spans the whole address space.
    try std.testing.expect(contains("0.0.0.0/0", ip4Client("8.8.8.8")));
    try std.testing.expect(!contains("0.0.0.0/0", ip6Client("fe80::1")));
    try std.testing.expect(contains("::/0", ip6Client("fe80::1")));
    // Malformed or over-wide prefixes are ignored rather than widening access.
    try std.testing.expect(!contains("192.168.0.0/33, nonsense, 10.0.0.1", ip4Client("192.168.0.1")));
}
