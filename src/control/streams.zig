const std = @import("std");

pub const max_adapters = 32;
pub const max_frontends = 8;
pub const max_streams = max_adapters * max_frontends;

/// An in-memory view of live MPEG-TS responses. The records deliberately end
/// when the socket worker ends: it is an operations view, not a user-tracking
/// archive.
pub const Registry = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    active: [max_streams]?Session = @splat(null),

    pub const Session = struct {
        adapter_index: u8,
        frontend_index: u8,
        channel_id: [96]u8 = @splat(0),
        channel_id_len: u8 = 0,
        channel_name: [96]u8 = @splat(0),
        channel_name_len: u8 = 0,
        /// Set when failover served a different service than the one asked
        /// for: which service, and from which transmitter.
        served_by: [96]u8 = @splat(0),
        served_by_len: u8 = 0,
        client_ip: [64]u8 = @splat(0),
        client_ip_len: u8 = 0,
        user_agent: [256]u8 = @splat(0),
        user_agent_len: u16 = 0,
        started_uptime_seconds: u64,
        bytes_sent: u64 = 0,
        /// Continuity-counter gaps seen in what this client was sent: packets
        /// the tuner, demux or a slow reader lost before they reached it.
        continuity_errors: u64 = 0,
        /// Bytes delivered instantly from the hub's history at start.
        fast_start_bytes: u64 = 0,
        /// Milliseconds from the request arriving to the first byte written.
        first_byte_ms: u32 = 0,

        pub fn channelId(self: *const Session) []const u8 {
            return self.channel_id[0..self.channel_id_len];
        }

        pub fn channelName(self: *const Session) []const u8 {
            return self.channel_name[0..self.channel_name_len];
        }

        pub fn servedBy(self: *const Session) []const u8 {
            return self.served_by[0..self.served_by_len];
        }

        pub fn clientIp(self: *const Session) []const u8 {
            return self.client_ip[0..self.client_ip_len];
        }

        pub fn userAgent(self: *const Session) []const u8 {
            return self.user_agent[0..self.user_agent_len];
        }
    };

    pub fn init(io: std.Io) Registry {
        return .{ .io = io };
    }

    pub fn start(self: *Registry, adapter_index: u8, frontend_index: u8, channel_id: []const u8, channel_name: []const u8, client_ip: []const u8, user_agent: []const u8, started_uptime_seconds: u64) ?u16 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const index = for (self.active, 0..) |item, item_index| {
            if (item == null) break item_index;
        } else return null;
        var session = Session{ .adapter_index = adapter_index, .frontend_index = frontend_index, .started_uptime_seconds = started_uptime_seconds };
        copyText(&session.channel_id, &session.channel_id_len, channel_id);
        copyText(&session.channel_name, &session.channel_name_len, channel_name);
        copyText(&session.client_ip, &session.client_ip_len, client_ip);
        var agent_len: u16 = 0;
        copyText(&session.user_agent, &agent_len, user_agent);
        session.user_agent_len = agent_len;
        self.active[index] = session;
        return @intCast(index);
    }

    pub fn noteServedBy(self: *Registry, handle: u16, served_by: []const u8) void {
        if (handle >= max_streams) return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.active[handle]) |*session| copyText(&session.served_by, &session.served_by_len, served_by);
    }

    pub fn finish(self: *Registry, handle: u16) void {
        if (handle >= max_streams) return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.active[handle] = null;
    }

    pub fn addBytes(self: *Registry, handle: u16, count: usize, continuity_errors: u32) void {
        if (handle >= max_streams) return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.active[handle]) |*session| {
            session.bytes_sent +|= count;
            session.continuity_errors +|= continuity_errors;
        }
    }

    pub fn noteStart(self: *Registry, handle: u16, fast_start_bytes: usize, first_byte_ms: u32) void {
        if (handle >= max_streams) return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.active[handle]) |*session| {
            session.fast_start_bytes = fast_start_bytes;
            session.first_byte_ms = first_byte_ms;
        }
    }

    pub fn snapshot(self: *Registry, destination: *[max_streams]Session) []const Session {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var count: usize = 0;
        for (self.active) |maybe_session| {
            if (maybe_session) |session| {
                destination[count] = session;
                count += 1;
            }
        }
        return destination[0..count];
    }
};

fn copyText(destination: anytype, length: anytype, source: []const u8) void {
    var count = @min(destination.len, source.len);
    // Never cut a UTF-8 sequence in half.
    if (count < source.len) {
        while (count > 0 and source[count] & 0xc0 == 0x80) count -= 1;
    }
    @memcpy(destination[0..count], source[0..count]);
    length.* = @intCast(count);
}

test "stream registry exposes only active session state" {
    var registry = Registry.init(std.testing.io);
    const handle = registry.start(1, 1, "service-1", "BBC One", "192.168.1.4", "VLC", 12) orelse return error.TestUnexpectedResult;
    registry.addBytes(handle, 188, 0);
    var items: [max_streams]Registry.Session = undefined;
    const live = registry.snapshot(&items);
    try std.testing.expectEqual(@as(usize, 1), live.len);
    try std.testing.expectEqualStrings("192.168.1.4", live[0].clientIp());
    try std.testing.expectEqualStrings("BBC One", live[0].channelName());
    try std.testing.expectEqual(@as(u8, 1), live[0].frontend_index);
    try std.testing.expectEqual(@as(u64, 188), live[0].bytes_sent);
    registry.finish(handle);
    try std.testing.expectEqual(@as(usize, 0), registry.snapshot(&items).len);
}

// The stream route must learn about saturation *before* it commits an HTTP
// response: once the socket is disowned it can no longer report an error.
test "stream registry reports saturation instead of overwriting a session" {
    var registry = Registry.init(std.testing.io);
    for (0..max_streams) |index| {
        _ = registry.start(1, 1, "service-1", "BBC One", "192.168.1.4", "VLC", @intCast(index)) orelse
            return error.TestUnexpectedResult;
    }
    try std.testing.expect(registry.start(1, 1, "service-2", "BBC Two", "192.168.1.5", "VLC", 0) == null);
    var items: [max_streams]Registry.Session = undefined;
    try std.testing.expectEqual(@as(usize, max_streams), registry.snapshot(&items).len);
}
