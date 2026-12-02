//! SSDP (UPnP 1.0 discovery) so DVBZig shows up in generic network browsers:
//! Windows' Network folder, VLC's UPnP list, router device tables, and so on,
//! each linking to the web console.
//!
//! HDHomeRun clients (Plex, Channels, Jellyfin) do not need this: they find
//! tuners with the UDP 65001 protocol in `discovery.zig`. So DVBZig advertises
//! itself as a plain `Basic:1` device with a presentation URL, and not as a
//! `MediaServer:1`. That type promises a ContentDirectory service, which DVBZig
//! does not have.
//!
//! Port 1900 is normally shared with other UPnP software on the same host
//! (Plex Media Server binds it too). The socket is opened with SO_REUSEADDR,
//! which `std.Io.net` cannot set, so this file uses Linux sockets directly. If
//! the port still cannot be had, SSDP is skipped with a warning.

const std = @import("std");
const thread_name = @import("../thread_name.zig");
const linux = std.os.linux;
const config = @import("../config.zig");
const trusted_network = @import("../http/trusted_network.zig");
const discovery = @import("discovery.zig");

const log = std.log.scoped(.discovery);

pub const port: u16 = 1900;
const multicast_group = [4]u8{ 239, 255, 255, 250 };
pub const device_type = "urn:schemas-upnp-org:device:Basic:1";
const max_age_seconds = 1800;
/// Re-announce well inside `max_age_seconds`, as UPnP 1.0 asks.
const notify_interval_ms: i64 = 600 * std.time.ms_per_s;

/// The UDN for a device id. It is derived, not stored, so it stays the same
/// across restarts and follows the device id when a backup restores one.
pub fn uuidFor(buffer: *[36]u8, device_id: u32) []const u8 {
    return std.fmt.bufPrint(buffer, "d7b2a5e0-1d0c-4c5e-9a00-0000{X:0>8}", .{device_id}) catch unreachable;
}

pub const Advertiser = struct {
    http_port: u16,
    trusted_networks: []const u8,
    device_id: *const u32,
    running: std.atomic.Value(bool) = .init(false),
    worker: ?std.Thread = null,

    pub fn start(self: *Advertiser) !void {
        if (self.running.swap(true, .acq_rel)) return;
        self.worker = std.Thread.spawn(.{}, workerMain, .{self}) catch |err| {
            self.running.store(false, .release);
            return err;
        };
    }

    pub fn stop(self: *Advertiser) void {
        self.running.store(false, .release);
        if (self.worker) |thread| thread.join();
        self.worker = null;
    }

    fn deviceId(self: *const Advertiser) u32 {
        return @atomicLoad(u32, self.device_id, .acquire);
    }

    fn workerMain(self: *Advertiser) void {
        thread_name.set("ssdp", .{});
        const fd = openSocket() catch |err| {
            log.warn("SSDP is unavailable on UDP {d}: {s}", .{ port, @errorName(err) });
            return;
        };
        defer _ = linux.close(fd);
        log.info("SSDP advertising on UDP {d}", .{port});

        self.notify(fd, .alive);
        defer self.notify(fd, .byebye);
        var last_notify_ms = monotonicMs();
        var datagram: [1500]u8 = undefined;
        while (self.running.load(.acquire)) {
            var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
            const ready = linux.poll(&fds, 1, 500);
            if (monotonicMs() - last_notify_ms >= notify_interval_ms) {
                self.notify(fd, .alive);
                last_notify_ms = monotonicMs();
            }
            if (linux.errno(ready) != .SUCCESS or ready == 0) continue;
            var from: linux.sockaddr.in = undefined;
            var from_len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
            const received = linux.recvfrom(fd, &datagram, datagram.len, 0, @ptrCast(&from), &from_len);
            if (linux.errno(received) != .SUCCESS) continue;
            self.answer(fd, datagram[0..received], from);
        }
    }

    fn answer(self: *Advertiser, fd: i32, message: []const u8, from: linux.sockaddr.in) void {
        const peer: [4]u8 = @bitCast(from.addr);
        const peer_address: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = peer, .port = std.mem.bigToNative(u16, from.port) } };
        if (!trusted_network.contains(self.trusted_networks, std.Io.net.Ip6Address.fromIp4(peer_address.ip4).bytes)) return;
        const search_target = parseSearch(message) orelse return;
        var uuid_buffer: [36]u8 = undefined;
        const uuid = uuidFor(&uuid_buffer, self.deviceId());
        var host_buffer: [64]u8 = undefined;
        const host = discovery.localHostFor(peer_address, &host_buffer) orelse return;

        var targets: [3][]const u8 = undefined;
        var uuid_target_buffer: [41]u8 = undefined;
        const uuid_target = std.fmt.bufPrint(&uuid_target_buffer, "uuid:{s}", .{uuid}) catch return;
        const count = matchTargets(search_target, uuid_target, &targets);
        for (targets[0..count]) |target| {
            var reply_buffer: [512]u8 = undefined;
            const reply = searchReply(&reply_buffer, host, self.http_port, uuid, target) catch continue;
            _ = linux.sendto(fd, reply.ptr, reply.len, 0, @ptrCast(&from), @sizeOf(linux.sockaddr.in));
        }
    }

    const Notification = enum { alive, byebye };

    fn notify(self: *Advertiser, fd: i32, kind: Notification) void {
        var uuid_buffer: [36]u8 = undefined;
        const uuid = uuidFor(&uuid_buffer, self.deviceId());
        // Multicast leaves through the default interface, so advertise the
        // address a peer on that link would use. `localHostFor` with no
        // matching subnet returns the first non-loopback IPv4 address.
        var host_buffer: [64]u8 = undefined;
        const host = discovery.localHostFor(.{ .ip4 = .{ .bytes = multicast_group, .port = port } }, &host_buffer) orelse return;
        var uuid_target_buffer: [41]u8 = undefined;
        const uuid_target = std.fmt.bufPrint(&uuid_target_buffer, "uuid:{s}", .{uuid}) catch return;
        const group: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = @bitCast(multicast_group) };
        for ([_][]const u8{ "upnp:rootdevice", uuid_target, device_type }) |target| {
            var buffer: [512]u8 = undefined;
            const message = notifyMessage(&buffer, kind, host, self.http_port, uuid, target) catch continue;
            _ = linux.sendto(fd, message.ptr, message.len, 0, @ptrCast(&group), @sizeOf(linux.sockaddr.in));
        }
    }
};

fn monotonicMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * std.time.ms_per_s + @divTrunc(@as(i64, ts.nsec), std.time.ns_per_ms);
}

fn check(rc: usize) !void {
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .ADDRINUSE => return error.AddressInUse,
        .ACCES, .PERM => return error.AccessDenied,
        else => return error.SocketFailed,
    }
}

fn openSocket() !i32 {
    const rc = linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, linux.IPPROTO.UDP);
    try check(rc);
    const fd: i32 = @intCast(rc);
    errdefer _ = linux.close(fd);
    const one: c_int = 1;
    try check(linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, std.mem.asBytes(&one), @sizeOf(c_int)));
    const address: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = 0 };
    try check(linux.bind(fd, @ptrCast(&address), @sizeOf(linux.sockaddr.in)));
    // Join the group on every IPv4 interface, so a search from any attached
    // network is heard, not only one from the default route's.
    var joined: usize = 0;
    var list: ?*discovery.ifaddrs = null;
    if (discovery.getifaddrs(&list) == 0) {
        defer discovery.freeifaddrs(list);
        var node = list;
        while (node) |entry| : (node = entry.next) {
            const local = entry.address orelse continue;
            if (local.family != linux.AF.INET or local.address[0] == 127) continue;
            const request = extern struct { multiaddr: [4]u8, interface: [4]u8 }{ .multiaddr = multicast_group, .interface = local.address };
            if (linux.errno(linux.setsockopt(fd, linux.IPPROTO.IP, linux.IP.ADD_MEMBERSHIP, std.mem.asBytes(&request), @sizeOf(@TypeOf(request)))) == .SUCCESS) joined += 1;
        }
    }
    if (joined == 0) return error.NoMulticastInterface;
    return fd;
}

/// The ST of an `M-SEARCH` with `MAN: "ssdp:discover"`, or null for anything
/// else (including NOTIFYs from other devices, which share the group).
pub fn parseSearch(message: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, message, "\r\n");
    const request_line = lines.next() orelse return null;
    if (!std.ascii.startsWithIgnoreCase(request_line, "M-SEARCH * HTTP/1.1")) return null;
    var search_target: ?[]const u8 = null;
    var discover = false;
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "ST")) search_target = value;
        if (std.ascii.eqlIgnoreCase(name, "MAN")) discover = std.mem.eql(u8, std.mem.trim(u8, value, "\""), "ssdp:discover");
    }
    if (!discover) return null;
    return search_target;
}

/// Which of our targets a search asks for. `ssdp:all` gets all three.
fn matchTargets(search_target: []const u8, uuid_target: []const u8, out: *[3][]const u8) usize {
    if (std.mem.eql(u8, search_target, "ssdp:all")) {
        out.* = .{ "upnp:rootdevice", uuid_target, device_type };
        return 3;
    }
    for ([_][]const u8{ "upnp:rootdevice", uuid_target, device_type }) |target| {
        if (std.ascii.eqlIgnoreCase(search_target, target)) {
            out[0] = target;
            return 1;
        }
    }
    return 0;
}

fn usn(buffer: []u8, uuid: []const u8, target: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, target, "uuid:")) return std.fmt.bufPrint(buffer, "uuid:{s}", .{uuid});
    return std.fmt.bufPrint(buffer, "uuid:{s}::{s}", .{ uuid, target });
}

const server_header = "Linux/1.0 UPnP/1.0 DVBZig/" ++ config.version;

pub fn searchReply(buffer: []u8, host: []const u8, http_port: u16, uuid: []const u8, target: []const u8) ![]const u8 {
    var usn_buffer: [160]u8 = undefined;
    return std.fmt.bufPrint(buffer, "HTTP/1.1 200 OK\r\n" ++
        "CACHE-CONTROL: max-age={d}\r\n" ++
        "EXT:\r\n" ++
        "LOCATION: http://{s}:{d}/device.xml\r\n" ++
        "SERVER: " ++ server_header ++ "\r\n" ++
        "ST: {s}\r\n" ++
        "USN: {s}\r\n\r\n", .{ max_age_seconds, host, http_port, target, try usn(&usn_buffer, uuid, target) });
}

fn notifyMessage(buffer: []u8, kind: Advertiser.Notification, host: []const u8, http_port: u16, uuid: []const u8, target: []const u8) ![]const u8 {
    var usn_buffer: [160]u8 = undefined;
    const unique = try usn(&usn_buffer, uuid, target);
    return switch (kind) {
        .alive => std.fmt.bufPrint(buffer, "NOTIFY * HTTP/1.1\r\n" ++
            "HOST: 239.255.255.250:1900\r\n" ++
            "CACHE-CONTROL: max-age={d}\r\n" ++
            "LOCATION: http://{s}:{d}/device.xml\r\n" ++
            "NT: {s}\r\n" ++
            "NTS: ssdp:alive\r\n" ++
            "SERVER: " ++ server_header ++ "\r\n" ++
            "USN: {s}\r\n\r\n", .{ max_age_seconds, host, http_port, target, unique }),
        .byebye => std.fmt.bufPrint(buffer, "NOTIFY * HTTP/1.1\r\n" ++
            "HOST: 239.255.255.250:1900\r\n" ++
            "NT: {s}\r\n" ++
            "NTS: ssdp:byebye\r\n" ++
            "USN: {s}\r\n\r\n", .{ target, unique }),
    };
}

test "only discovery M-SEARCHes are answered" {
    try std.testing.expectEqualStrings("ssdp:all", parseSearch("M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\nST: ssdp:all\r\n\r\n").?);
    try std.testing.expectEqualStrings("upnp:rootdevice", parseSearch("m-search * HTTP/1.1\r\nst:upnp:rootdevice\r\nman:\"ssdp:discover\"\r\n\r\n").?);
    try std.testing.expect(parseSearch("NOTIFY * HTTP/1.1\r\nNT: upnp:rootdevice\r\nNTS: ssdp:alive\r\n\r\n") == null);
    try std.testing.expect(parseSearch("M-SEARCH * HTTP/1.1\r\nST: ssdp:all\r\n\r\n") == null);
}

test "search targets map to our three advertisements" {
    var out: [3][]const u8 = undefined;
    const uuid_target = "uuid:d7b2a5e0-1d0c-4c5e-9a00-000012345678";
    try std.testing.expectEqual(@as(usize, 3), matchTargets("ssdp:all", uuid_target, &out));
    try std.testing.expectEqual(@as(usize, 1), matchTargets(device_type, uuid_target, &out));
    try std.testing.expectEqual(@as(usize, 1), matchTargets(uuid_target, uuid_target, &out));
    try std.testing.expectEqual(@as(usize, 0), matchTargets("urn:schemas-upnp-org:device:MediaServer:1", uuid_target, &out));
}

test "a search reply names the description URL and a well-formed USN" {
    var uuid_buffer: [36]u8 = undefined;
    const uuid = uuidFor(&uuid_buffer, 0x1234ABCD);
    try std.testing.expectEqualStrings("d7b2a5e0-1d0c-4c5e-9a00-00001234ABCD", uuid);
    var buffer: [512]u8 = undefined;
    const reply = try searchReply(&buffer, "192.168.1.10", 6565, uuid, "upnp:rootdevice");
    try std.testing.expect(std.mem.indexOf(u8, reply, "LOCATION: http://192.168.1.10:6565/device.xml\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, reply, "USN: uuid:d7b2a5e0-1d0c-4c5e-9a00-00001234ABCD::upnp:rootdevice\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, reply, "\r\n\r\n"));
}
