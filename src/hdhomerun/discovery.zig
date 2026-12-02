const std = @import("std");
const thread_name = @import("../thread_name.zig");

const log = std.log.scoped(.discovery);
const hdhomerun = @import("../hdhomerun.zig");
const trusted_network = @import("../http/trusted_network.zig");
const tuner = @import("../control/tuner_manager.zig");
const ssdp = @import("ssdp.zig");

/// What the operations UI shows about discovery, instead of a hard-coded
/// "ready".
pub const Status = struct {
    listening: bool = false,
    error_name: [32]u8 = @splat(0),
    error_len: u8 = 0,
    replies: u64 = 0,
    last_peer: [48]u8 = @splat(0),
    last_peer_len: u8 = 0,
    /// Unix seconds, 0 when nothing has asked yet.
    last_reply_at: i64 = 0,

    pub fn errorName(self: *const Status) []const u8 {
        return self.error_name[0..self.error_len];
    }

    pub fn lastPeer(self: *const Status) []const u8 {
        return self.last_peer[0..self.last_peer_len];
    }
};

/// Answers the UDP broadcast a client sends to find network tuners.
///
/// Plex will not discover a DVR over HTTP alone: it broadcasts to UDP 65001 and
/// adopts whatever replies. The reply carries the base URL the client then uses
/// for `/discover.json`, so that URL must be an address the *client* can route
/// to — not a loopback or a wildcard.
pub const Responder = struct {
    io: std.Io,
    device_id: u32,
    tuner_count: u8,
    http_port: u16,
    /// Same allow-list as the HTTP surface. A discovery reply reveals the
    /// device and its lineup URL, so it gets the same boundary.
    trusted_networks: []const u8,
    /// Live frontend count; the startup count goes stale on a hot-plug.
    tuners: ?*tuner.Manager = null,
    mutex: std.Io.Mutex = .init,
    running: bool = false,
    worker: ?std.Thread = null,
    status: Status = .{},
    /// UPnP announcements, started and stopped with this responder.
    ssdp: ?ssdp.Advertiser = null,

    pub fn snapshot(self: *Responder) Status {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.status;
    }

    fn setError(self: *Responder, name: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.status.listening = false;
        const length = @min(name.len, self.status.error_name.len);
        @memcpy(self.status.error_name[0..length], name[0..length]);
        self.status.error_len = @intCast(length);
    }

    pub fn init(io: std.Io, device_id: u32, tuner_count: u8, http_port: u16, trusted_networks: []const u8) Responder {
        return .{
            .io = io,
            .device_id = device_id,
            .tuner_count = tuner_count,
            .http_port = http_port,
            .trusted_networks = trusted_networks,
        };
    }

    /// A configuration restore can bring back an earlier device id, so that
    /// Plex keeps recognising the DVR. The worker reads it per request.
    pub fn setDeviceId(self: *Responder, device_id: u32) void {
        @atomicStore(u32, &self.device_id, device_id, .release);
        log.info("HDHomeRun device id is now {X:0>8}", .{device_id});
    }

    pub fn start(self: *Responder) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.running) return;
        self.running = true;
        self.worker = std.Thread.spawn(.{}, workerMain, .{self}) catch |err| {
            self.running = false;
            return err;
        };
        // `self` is heap-allocated by the App, so the advertiser may keep a
        // pointer to the device id for as long as this responder lives.
        self.ssdp = .{ .http_port = self.http_port, .trusted_networks = self.trusted_networks, .device_id = &self.device_id };
        self.ssdp.?.start() catch |err| {
            log.warn("unable to start SSDP: {s}", .{@errorName(err)});
            self.ssdp = null;
        };
    }

    pub fn deinit(self: *Responder) void {
        self.mutex.lockUncancelable(self.io);
        self.running = false;
        const worker = self.worker;
        self.worker = null;
        self.mutex.unlock(self.io);
        if (worker) |thread| thread.join();
        if (self.ssdp) |*advertiser| advertiser.stop();
        self.ssdp = null;
    }

    fn isRunning(self: *Responder) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.running;
    }

    fn workerMain(self: *Responder) void {
        thread_name.set("hdhr-discovery", .{});
        const address: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 0, 0, 0, 0 }, .port = hdhomerun.discovery_port } };
        const socket = std.Io.net.IpAddress.bind(&address, self.io, .{
            .mode = .dgram,
        }) catch |err| {
            // Losing the port is not fatal: the HTTP surface still works, and a
            // client can be pointed at the device by address instead.
            log.warn("HDHomeRun discovery is unavailable on UDP {d}: {s}", .{ hdhomerun.discovery_port, @errorName(err) });
            self.setError(@errorName(err));
            return;
        };
        defer socket.close(self.io);
        self.mutex.lockUncancelable(self.io);
        self.status.listening = true;
        self.status.error_len = 0;
        self.mutex.unlock(self.io);
        defer {
            self.mutex.lockUncancelable(self.io);
            self.status.listening = false;
            self.mutex.unlock(self.io);
        }
        log.info("HDHomeRun discovery listening on UDP {d} as device {X:0>8}", .{ hdhomerun.discovery_port, @atomicLoad(u32, &self.device_id, .acquire) });

        var datagram: [1500]u8 = undefined;
        while (self.isRunning()) {
            // The timeout is what lets `deinit` stop this thread: a blocking
            // receive would hold the socket until the next stray datagram.
            const message = socket.receiveTimeout(self.io, &datagram, .{
                .duration = .{ .raw = std.Io.Duration.fromMilliseconds(500), .clock = .awake },
            }) catch |err| switch (err) {
                error.Timeout => continue,
                else => {
                    log.warn("HDHomeRun discovery receive failed: {s}", .{@errorName(err)});
                    self.setError(@errorName(err));
                    return;
                },
            };
            self.respond(&socket, message) catch |err| {
                log.warn("HDHomeRun discovery reply failed: {s}", .{@errorName(err)});
            };
        }
    }

    fn respond(self: *Responder, socket: *const std.Io.net.Socket, message: std.Io.net.IncomingMessage) !void {
        if (!trusted_network.contains(self.trusted_networks, addressBytes(message.from))) return;
        const request = hdhomerun.parseRequest(message.data) orelse return;
        const device_id = @atomicLoad(u32, &self.device_id, .acquire);
        if (!hdhomerun.matches(request, device_id)) return;

        var host_buffer: [64]u8 = undefined;
        const host = localHostFor(message.from, &host_buffer) orelse return;
        var url_buffer: [96]u8 = undefined;
        const base_url = try std.fmt.bufPrint(&url_buffer, "http://{s}:{d}", .{ host, self.http_port });

        const tuner_count = if (self.tuners) |manager| @max(manager.usableCount(), 1) else self.tuner_count;
        var reply_buffer: [256]u8 = undefined;
        const reply = try hdhomerun.buildReply(&reply_buffer, device_id, tuner_count, base_url);
        try socket.send(self.io, &message.from, reply);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.status.replies +|= 1;
        self.status.last_reply_at = std.Io.Clock.real.now(self.io).toSeconds();
        const peer = std.fmt.bufPrint(&self.status.last_peer, "{f}", .{message.from}) catch "";
        self.status.last_peer_len = @intCast(peer.len);
    }
};

fn addressBytes(address: std.Io.net.IpAddress) [16]u8 {
    return switch (address) {
        .ip4 => |ip4| std.Io.net.Ip6Address.fromIp4(ip4).bytes,
        .ip6 => |ip6| ip6.bytes,
    };
}

const AF_INET: u16 = 2;

pub const sockaddr_in = extern struct {
    family: u16,
    port: u16,
    address: [4]u8,
    zero: [8]u8,
};

pub const ifaddrs = extern struct {
    next: ?*ifaddrs,
    name: [*:0]u8,
    flags: c_uint,
    address: ?*sockaddr_in,
    netmask: ?*sockaddr_in,
    destination: ?*anyopaque,
    data: ?*anyopaque,
};

pub extern fn getifaddrs(list: *?*ifaddrs) c_int;
pub extern fn freeifaddrs(list: ?*ifaddrs) void;

/// Which of this host's addresses can the requester reach us on?
///
/// A wildcard-bound socket cannot answer that, so the interface list is walked
/// and the address sharing a subnet with the requester wins. That is the one
/// the reply must advertise; anything else sends the client to an address it
/// cannot route to. A non-loopback address is used as a fallback when no
/// interface matches, which covers a routed (non-broadcast) request.
pub fn localHostFor(requester: std.Io.net.IpAddress, buffer: []u8) ?[]const u8 {
    const peer: ?[4]u8 = switch (requester) {
        .ip4 => |ip4| ip4.bytes,
        // A v4-mapped IPv6 requester is still an IPv4 peer on the wire.
        .ip6 => |ip6| if (std.mem.startsWith(u8, &ip6.bytes, &.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff }))
            ip6.bytes[12..16].*
        else
            null,
    };

    var list: ?*ifaddrs = null;
    if (getifaddrs(&list) != 0) return null;
    defer freeifaddrs(list);

    var fallback: ?[4]u8 = null;
    var node = list;
    while (node) |entry| : (node = entry.next) {
        const address = entry.address orelse continue;
        if (address.family != AF_INET) continue;
        const octets = address.address;
        if (octets[0] == 127) continue;
        if (fallback == null) fallback = octets;
        const netmask = entry.netmask orelse continue;
        const peer_octets = peer orelse continue;
        var same_subnet = true;
        for (octets, netmask.address, peer_octets) |local, mask, remote| {
            if ((local & mask) != (remote & mask)) same_subnet = false;
        }
        if (same_subnet) return formatIp4(octets, buffer);
    }
    if (fallback) |octets| return formatIp4(octets, buffer);
    return null;
}

fn formatIp4(octets: [4]u8, buffer: []u8) ?[]const u8 {
    return std.fmt.bufPrint(buffer, "{d}.{d}.{d}.{d}", .{ octets[0], octets[1], octets[2], octets[3] }) catch null;
}

test "responder can be constructed without binding a port" {
    var responder = Responder.init(std.testing.io, 0x10345678, 3, 6565, "127.0.0.1/32");
    responder.deinit();
}

test "a local address is discoverable for a loopback peer" {
    // No subnet will match loopback, so this exercises the fallback path. A
    // host with only a loopback interface legitimately has no answer.
    var buffer: [64]u8 = undefined;
    const host = localHostFor(.{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } }, &buffer);
    if (host) |text| {
        try std.testing.expect(text.len >= 7);
        try std.testing.expect(!std.mem.startsWith(u8, text, "127."));
    }
}
