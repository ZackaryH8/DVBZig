const std = @import("std");

/// Which names DVBZig answers to: the defence against DNS rebinding.
///
/// A web page on the internet can point its own domain at DVBZig's LAN
/// address. The visitor's browser then sends requests from inside the home
/// network, which passes the trusted-network check, but they carry the
/// attacker's domain in `Host`. So a request is served only when `Host` is a
/// name nobody outside the home can make resolve here:
///
/// - an IP address, or `localhost`;
/// - a single-label name (`media-server`), resolved by the local network;
/// - a reserved local suffix: `.local`, `.lan`, `.home`, `.internal`,
///   `.home.arpa`, `.localhost`;
/// - this machine's own host name;
/// - an entry of `DVBZIG_ALLOWED_HOSTS`: `tv.example.com`, `.example.com`
///   (that domain and everything under it), or `*` to turn the check off.
///
/// A request without `Host` (HTTP/1.0) is served: a browser always sends one.
pub fn allowed(host_header: ?[]const u8, machine_name: []const u8, extra: []const u8) bool {
    const raw = host_header orelse return true;
    // The value is copied into playlist and guide links, so beyond naming
    // this server it must be a plain `name[:port]`.
    if (!wellFormed(raw)) return false;
    const host = hostPart(raw) orelse return false;
    if (host.len == 0) return false;
    if (isIpLiteral(host)) return true;

    var lower_buffer: [256]u8 = undefined;
    if (host.len > lower_buffer.len) return false;
    const name = std.mem.trimEnd(u8, std.ascii.lowerString(&lower_buffer, host), ".");
    if (name.len == 0) return false;

    if (std.mem.indexOfScalar(u8, name, '.') == null) return true;
    const local_suffixes = [_][]const u8{ ".localhost", ".local", ".lan", ".home", ".internal", ".home.arpa" };
    for (local_suffixes) |suffix| if (std.mem.endsWith(u8, name, suffix)) return true;
    if (machine_name.len > 0 and std.ascii.eqlIgnoreCase(name, std.mem.trimEnd(u8, machine_name, "."))) return true;

    var entries = std.mem.splitScalar(u8, extra, ',');
    while (entries.next()) |entry_raw| {
        const entry = std.mem.trimEnd(u8, std.mem.trim(u8, entry_raw, " \t"), ".");
        if (entry.len == 0) continue;
        if (std.mem.eql(u8, entry, "*")) return true;
        if (entry[0] == '.') {
            if (std.ascii.eqlIgnoreCase(name, entry[1..])) return true;
            if (name.len > entry.len and std.ascii.eqlIgnoreCase(name[name.len - entry.len ..], entry)) return true;
        } else if (std.ascii.eqlIgnoreCase(name, entry)) return true;
    }
    return false;
}

/// `name:port` → `name`, `[v6]:port` → `v6`. Null for a malformed bracket.
pub fn hostPart(raw: []const u8) ?[]const u8 {
    const value = std.mem.trim(u8, raw, " \t");
    if (value.len > 0 and value[0] == '[') {
        const close = std.mem.indexOfScalar(u8, value, ']') orelse return null;
        return value[1..close];
    }
    const colon = std.mem.indexOfScalar(u8, value, ':') orelse return value;
    // More than one colon: a bare IPv6 address, which has no port to strip.
    if (std.mem.indexOfScalarPos(u8, value, colon + 1, ':') != null) return value;
    return value[0..colon];
}

/// `name`, `name:port`, `[v6]` or `[v6]:port`, with a numeric port and only
/// the characters a host name or address can hold.
fn wellFormed(raw: []const u8) bool {
    const value = std.mem.trim(u8, raw, " \t");
    if (value.len == 0 or value.len > 255) return false;
    var name = value;
    var port: []const u8 = "";
    if (value[0] == '[') {
        const close = std.mem.indexOfScalar(u8, value, ']') orelse return false;
        for (value[1..close]) |c| if (!(std.ascii.isHex(c) or c == ':' or c == '.' or c == '%')) return false;
        const rest = value[close + 1 ..];
        if (rest.len == 0) return true;
        if (rest[0] != ':') return false;
        port = rest[1..];
        name = "";
    } else if (std.mem.indexOfScalar(u8, value, ':')) |colon| {
        if (std.mem.indexOfScalarPos(u8, value, colon + 1, ':') == null) {
            name = value[0..colon];
            port = value[colon + 1 ..];
            if (port.len == 0) return false;
        } else {
            for (value) |c| if (!(std.ascii.isHex(c) or c == ':' or c == '.')) return false;
            return true;
        }
    }
    for (port) |c| if (!std.ascii.isDigit(c)) return false;
    if (port.len > 5) return false;
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_')) return false;
    return true;
}

fn isIpLiteral(host: []const u8) bool {
    if (std.Io.net.Ip4Address.parse(host, 0)) |_| return true else |_| {}
    if (std.Io.net.Ip6Address.parse(host, 0)) |_| return true else |_| {}
    return false;
}

test "addresses and local names are answered" {
    try std.testing.expect(allowed(null, "", ""));
    try std.testing.expect(allowed("192.168.1.20:6565", "", ""));
    try std.testing.expect(allowed("192.168.1.20", "", ""));
    try std.testing.expect(allowed("[::1]:6565", "", ""));
    try std.testing.expect(allowed("[fe80::1]", "", ""));
    try std.testing.expect(allowed("localhost:6565", "", ""));
    try std.testing.expect(allowed("media-server:6565", "", ""));
    try std.testing.expect(allowed("Media-Server.local:6565", "", ""));
    try std.testing.expect(allowed("tv.home.arpa", "", ""));
    try std.testing.expect(allowed("tv.lan.", "", ""));
    try std.testing.expect(allowed("nas.example.org:6565", "nas.example.org", ""));
}

test "rebinding domains are refused" {
    try std.testing.expect(!allowed("attacker.example:6565", "media-server", ""));
    // Wildcard DNS services map a name to any address; it is still a name.
    try std.testing.expect(!allowed("192.168.1.20.nip.io:6565", "", ""));
    try std.testing.expect(!allowed("local.attacker.example", "", ""));
    try std.testing.expect(!allowed("", "", ""));
    try std.testing.expect(!allowed("[::1", "", ""));
    // Anything that could break out of a playlist or guide attribute.
    try std.testing.expect(!allowed("localhost\"onload=x", "", ""));
    try std.testing.expect(!allowed("media-server:65x", "", ""));
    try std.testing.expect(!allowed("media server", "", ""));
}

test "DVBZIG_ALLOWED_HOSTS adds names, domains or everything" {
    const extra = "tv.example.com, .tailnet-1234.ts.net";
    try std.testing.expect(allowed("tv.example.com", "", extra));
    try std.testing.expect(allowed("TV.Example.com:443", "", extra));
    try std.testing.expect(!allowed("other.example.com", "", extra));
    try std.testing.expect(allowed("box.tailnet-1234.ts.net", "", extra));
    try std.testing.expect(allowed("tailnet-1234.ts.net", "", extra));
    try std.testing.expect(!allowed("eviltailnet-1234.ts.net", "", extra));
    try std.testing.expect(allowed("anything.example", "", "*"));
}
