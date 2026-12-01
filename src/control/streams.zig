const std = @import("std");

pub const max_adapters = 32;
pub const max_frontends = 8;
pub const max_streams = max_adapters * max_frontends;
/// What an administrator can say to a viewer when ending their stream.
pub const max_message_bytes = 512;
pub const max_viewer_bytes = 64;
/// Ended-stream notices kept for their viewers to collect; the oldest goes first.
const max_notices = 32;

/// Why a stream ended, left for the DVBZig TV app that was playing it. The app
/// names itself with a random token in the stream URL; other players have no
/// token and nothing is kept for them.
pub const Notice = struct {
    viewer: [max_viewer_bytes]u8 = @splat(0),
    viewer_len: u8 = 0,
    message: [max_message_bytes]u8 = @splat(0),
    message_len: u16 = 0,

    pub fn messageText(self: *const Notice) []const u8 {
        return self.message[0..self.message_len];
    }
};

/// A viewer token: random, so one viewer cannot ask about another's stream.
pub fn validViewer(token: []const u8) bool {
    if (token.len < 16 or token.len > max_viewer_bytes) return false;
    for (token) |byte| if (!std.ascii.isAlphanumeric(byte)) return false;
    return true;
}

/// An in-memory view of live MPEG-TS responses. The records deliberately end
/// when the socket worker ends: it is an operations view, not a user-tracking
/// archive.
pub const Registry = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    active: [max_streams]?Session = @splat(null),
    next_id: u64 = 1,
    notices: [max_notices]?Notice = @splat(null),
    next_notice: usize = 0,

    pub const Session = struct {
        /// Names this stream for as long as it lives. Slots are reused, so an
        /// administrator's request to end a stream must not go by slot.
        id: u64,
        /// An administrator asked for this stream to end; its worker stops at
        /// its next iteration.
        stop_requested: bool = false,
        /// The TV app's token, or empty for a player that cannot be told why
        /// its stream ended.
        viewer: [max_viewer_bytes]u8 = @splat(0),
        viewer_len: u8 = 0,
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

        pub fn viewerToken(self: *const Session) []const u8 {
            return self.viewer[0..self.viewer_len];
        }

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
        // Ids start from the clock so that a page opened before a restart can
        // never name one of the streams that began after it.
        const now_ms = std.Io.Clock.real.now(io).toMilliseconds();
        return .{ .io = io, .next_id = @intCast(@max(1, now_ms)) };
    }

    pub fn start(self: *Registry, adapter_index: u8, frontend_index: u8, channel_id: []const u8, channel_name: []const u8, client_ip: []const u8, user_agent: []const u8, started_uptime_seconds: u64) ?u16 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const index = for (self.active, 0..) |item, item_index| {
            if (item == null) break item_index;
        } else return null;
        var session = Session{ .id = self.next_id, .adapter_index = adapter_index, .frontend_index = frontend_index, .started_uptime_seconds = started_uptime_seconds };
        copyText(&session.channel_id, &session.channel_id_len, channel_id);
        copyText(&session.channel_name, &session.channel_name_len, channel_name);
        copyText(&session.client_ip, &session.client_ip_len, client_ip);
        var agent_len: u16 = 0;
        copyText(&session.user_agent, &agent_len, user_agent);
        session.user_agent_len = agent_len;
        self.next_id += 1;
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

    /// Record the TV app's token. An app may reopen the same URL (a TV waking
    /// up), so a notice about its earlier stream is dropped.
    pub fn noteViewer(self: *Registry, handle: u16, token: []const u8) void {
        if (handle >= max_streams or !validViewer(token)) return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.active[handle]) |*session| copyText(&session.viewer, &session.viewer_len, token);
        for (&self.notices) |*slot| {
            if (slot.*) |*notice| if (std.mem.eql(u8, notice.viewer[0..notice.viewer_len], token)) {
                slot.* = null;
            };
        }
    }

    pub fn noticeFor(self: *Registry, token: []const u8) ?Notice {
        if (!validViewer(token)) return null;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.notices) |slot| {
            if (slot) |notice| if (std.mem.eql(u8, notice.viewer[0..notice.viewer_len], token)) return notice;
        }
        return null;
    }

    /// Ask the worker of stream `id` to end it, leaving `message` for a viewer
    /// that can collect it. Returns its slot, or null when no such stream is
    /// live. Asking again changes nothing.
    pub fn requestStop(self: *Registry, id: u64, message: []const u8) ?u16 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (&self.active, 0..) |*slot, index| {
            if (slot.*) |*session| if (session.id == id) {
                // Left before the worker can end the response, so it is there
                // by the time the viewer asks.
                if (!session.stop_requested and session.viewer_len > 0) {
                    var notice: Notice = .{};
                    copyText(&notice.viewer, &notice.viewer_len, session.viewerToken());
                    copyText(&notice.message, &notice.message_len, message);
                    self.notices[self.next_notice] = notice;
                    self.next_notice = (self.next_notice + 1) % max_notices;
                }
                session.stop_requested = true;
                return @intCast(index);
            };
        }
        return null;
    }

    pub fn stopRequested(self: *Registry, handle: u16) bool {
        if (handle >= max_streams) return false;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return if (self.active[handle]) |session| session.stop_requested else false;
    }

    pub fn find(self: *Registry, id: u64) ?Session {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.active) |maybe_session| {
            if (maybe_session) |session| if (session.id == id) return session;
        }
        return null;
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

test "a stop request never reaches a later stream in the same slot" {
    var registry = Registry.init(std.testing.io);
    const first = registry.start(1, 1, "service-1", "BBC One", "192.168.1.4", "VLC", 12) orelse return error.TestUnexpectedResult;
    const other = registry.start(1, 1, "service-1", "BBC One", "192.168.1.5", "VLC", 12) orelse return error.TestUnexpectedResult;
    var items: [max_streams]Registry.Session = undefined;
    const first_id = registry.snapshot(&items)[0].id;
    try std.testing.expectEqual(first, registry.requestStop(first_id, "").?);
    try std.testing.expect(registry.stopRequested(first));
    try std.testing.expect(!registry.stopRequested(other));
    registry.finish(first);
    try std.testing.expect(registry.find(first_id) == null);

    const reused = registry.start(1, 1, "service-2", "BBC Two", "192.168.1.6", "VLC", 13) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(first, reused);
    try std.testing.expect(registry.requestStop(first_id, "") == null);
    try std.testing.expect(!registry.stopRequested(reused));
}

test "an ended stream leaves its message for its own viewer only" {
    var registry = Registry.init(std.testing.io);
    const token = "0123456789abcdef";
    const with = registry.start(1, 1, "service-1", "BBC One", "192.168.1.4", "TV", 12) orelse return error.TestUnexpectedResult;
    const without = registry.start(1, 1, "service-1", "BBC One", "192.168.1.5", "Plex", 12) orelse return error.TestUnexpectedResult;
    registry.noteViewer(with, token);
    registry.noteViewer(without, "bad token");
    try std.testing.expect(registry.noticeFor(token) == null);
    var items: [max_streams]Registry.Session = undefined;
    for (registry.snapshot(&items)) |item| {
        _ = registry.requestStop(item.id, "Bedtime");
        // The retry that shuts down a blocked socket must not replace it.
        _ = registry.requestStop(item.id, "");
    }
    const notice = registry.noticeFor(token) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Bedtime", notice.messageText());
    try std.testing.expect(registry.noticeFor("fedcba9876543210") == null);
    try std.testing.expect(registry.notices[1] == null);

    // Playing again with the same token starts afresh.
    registry.finish(with);
    const again = registry.start(1, 1, "service-1", "BBC One", "192.168.1.4", "TV", 13) orelse return error.TestUnexpectedResult;
    registry.noteViewer(again, token);
    try std.testing.expect(registry.noticeFor(token) == null);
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
