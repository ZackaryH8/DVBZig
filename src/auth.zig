const std = @import("std");
const db = @import("db.zig");

/// A session ends after this long without use...
pub const idle_timeout_seconds: i64 = 30 * 24 * 60 * 60;
/// ...and after this long regardless, so a stolen cookie cannot live forever.
pub const absolute_timeout_seconds: i64 = 180 * 24 * 60 * 60;
/// Enough for every browser, TV and phone in a household many times over.
/// When it is full the least recently used session is evicted rather than
/// refusing the login: a fixed table that never freed a slot used to lock
/// every account out after 64 sign-ins.
pub const max_sessions = 256;

pub const TokenHash = [32]u8;

pub const Session = struct {
    /// SHA-256 of the cookie token. Only the hash is kept, in memory and in
    /// the database, so a copy of either cannot be replayed as a cookie.
    token_hash: TokenHash = @splat(0),
    username: [64]u8 = @splat(0),
    username_len: u8 = 0,
    role: db.Role = .viewer,
    must_change_password: bool = false,
    active: bool = false,
    created_at: i64 = 0,
    last_seen_at: i64 = 0,
    /// When `last_seen_at` was last written to the database. Touching the row
    /// on every request would turn each poll into a write.
    persisted_seen_at: i64 = 0,

    pub fn userName(session: *const Session) []const u8 {
        return session.username[0..session.username_len];
    }

    pub fn expired(session: *const Session, now: i64) bool {
        return now - session.last_seen_at > idle_timeout_seconds or now - session.created_at > absolute_timeout_seconds;
    }

    /// A short, non-secret identifier for listing and revoking a session.
    pub fn publicId(session: *const Session) [16]u8 {
        var out: [16]u8 = undefined;
        encodeHex(&out, session.token_hash[0..8]);
        return out;
    }
};

pub const Created = struct {
    token: [64]u8,
    session: *Session,
    /// A session that had to be evicted to make room, so its durable copy can
    /// be removed too.
    evicted: ?TokenHash,
};

pub const Store = struct {
    sessions: [max_sessions]Session = @splat(.{}),

    pub fn init() Store {
        return .{};
    }

    /// Creates a new session and returns its 64-character hex cookie token.
    pub fn create(self: *Store, io: std.Io, now: i64, user_name: []const u8, role: db.Role, must_change_password: bool) !Created {
        if (user_name.len > 64) return error.UsernameTooLong;
        var random: [32]u8 = undefined;
        try io.randomSecure(&random);
        var token: [64]u8 = undefined;
        encodeHex(&token, &random);
        const slot = self.freeSlot(now);
        const evicted: ?TokenHash = if (slot.active) slot.token_hash else null;
        slot.* = .{
            .token_hash = hashToken(&token),
            .role = role,
            .must_change_password = must_change_password,
            .active = true,
            .created_at = now,
            .last_seen_at = now,
            .persisted_seen_at = now,
        };
        @memcpy(slot.username[0..user_name.len], user_name);
        slot.username_len = @intCast(user_name.len);
        return .{ .token = token, .session = slot, .evicted = evicted };
    }

    /// Re-admit a session loaded from the database after a restart.
    pub fn restore(self: *Store, token_hash: TokenHash, user_name: []const u8, role: db.Role, must_change_password: bool, created_at: i64, last_seen_at: i64, now: i64) void {
        if (user_name.len > 64) return;
        const slot = self.freeSlot(now);
        slot.* = .{
            .token_hash = token_hash,
            .role = role,
            .must_change_password = must_change_password,
            .active = true,
            .created_at = created_at,
            .last_seen_at = last_seen_at,
            .persisted_seen_at = last_seen_at,
        };
        @memcpy(slot.username[0..user_name.len], user_name);
        slot.username_len = @intCast(user_name.len);
    }

    /// An inactive or expired slot, or else the least recently used one.
    fn freeSlot(self: *Store, now: i64) *Session {
        var oldest: *Session = &self.sessions[0];
        for (&self.sessions) |*candidate| {
            if (!candidate.active) return candidate;
            if (candidate.expired(now)) {
                candidate.active = false;
                return candidate;
            }
            if (candidate.last_seen_at < oldest.last_seen_at) oldest = candidate;
        }
        return oldest;
    }

    pub fn find(self: *Store, token: []const u8, now: i64) ?*Session {
        if (token.len != 64) return null;
        const wanted = hashToken(token[0..64]);
        for (&self.sessions) |*session| {
            if (!session.active or !std.crypto.timing_safe.eql(TokenHash, session.token_hash, wanted)) continue;
            if (session.expired(now)) {
                session.active = false;
                return null;
            }
            session.last_seen_at = now;
            return session;
        }
        return null;
    }

    pub fn findById(self: *Store, public_id: []const u8) ?*Session {
        for (&self.sessions) |*session| {
            if (session.active and std.mem.eql(u8, &session.publicId(), public_id)) return session;
        }
        return null;
    }

    pub fn remove(self: *Store, token: []const u8) ?TokenHash {
        if (token.len != 64) return null;
        const wanted = hashToken(token[0..64]);
        for (&self.sessions) |*session| {
            if (session.active and std.crypto.timing_safe.eql(TokenHash, session.token_hash, wanted)) {
                session.active = false;
                return wanted;
            }
        }
        return null;
    }

    /// End every session of `username` except, optionally, one to keep.
    pub fn invalidateUser(self: *Store, username: []const u8, keep: ?TokenHash) void {
        for (&self.sessions) |*session| {
            if (!session.active or !std.mem.eql(u8, session.userName(), username)) continue;
            if (keep) |hash| if (std.mem.eql(u8, &hash, &session.token_hash)) continue;
            session.active = false;
        }
    }

    pub fn countFor(self: *const Store, username: []const u8, now: i64) usize {
        var count: usize = 0;
        for (&self.sessions) |*session| {
            if (session.active and !session.expired(now) and std.mem.eql(u8, session.userName(), username)) count += 1;
        }
        return count;
    }
};

pub fn hashToken(token: *const [64]u8) TokenHash {
    var out: TokenHash = undefined;
    std.crypto.hash.sha2.Sha256.hash(token, &out, .{});
    return out;
}

pub fn hashHex(hash: TokenHash) [64]u8 {
    var out: [64]u8 = undefined;
    encodeHex(&out, &hash);
    return out;
}

pub fn parseHashHex(text: []const u8) ?TokenHash {
    if (text.len != 64) return null;
    var out: TokenHash = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch return null;
    return out;
}

/// Throttles password guessing per client address. Hashing a password is
/// deliberately expensive, so unthrottled guessing is also a way to occupy the
/// server; a locked-out address is refused before any hashing happens.
pub const LoginLimiter = struct {
    pub const max_failures: u8 = 10;
    pub const window_seconds: i64 = 15 * 60;
    pub const lockout_seconds: i64 = 5 * 60;

    mutex: std.Io.Mutex = .init,
    entries: [128]Entry = @splat(.{}),

    const Entry = struct {
        used: bool = false,
        address: [16]u8 = @splat(0),
        failures: u8 = 0,
        window_start: i64 = 0,
        locked_until: i64 = 0,
        last_seen: i64 = 0,
    };

    /// Seconds until this address may try again, or null when it may now.
    pub fn retryAfter(self: *LoginLimiter, io: std.Io, address: [16]u8, now: i64) ?i64 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const entry = self.lookup(key(address)) orelse return null;
        if (entry.locked_until > now) return entry.locked_until - now;
        return null;
    }

    pub fn recordFailure(self: *LoginLimiter, io: std.Io, address: [16]u8, now: i64) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const entry = self.lookup(key(address)) orelse self.claim(key(address), now);
        if (now - entry.window_start > window_seconds) {
            entry.window_start = now;
            entry.failures = 0;
        }
        entry.failures +|= 1;
        entry.last_seen = now;
        if (entry.failures >= max_failures) {
            entry.locked_until = now + lockout_seconds;
            entry.failures = 0;
            entry.window_start = now;
        }
    }

    pub fn recordSuccess(self: *LoginLimiter, io: std.Io, address: [16]u8) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.lookup(key(address))) |entry| entry.* = .{};
    }

    fn lookup(self: *LoginLimiter, address: [16]u8) ?*Entry {
        for (&self.entries) |*entry| {
            if (entry.used and std.mem.eql(u8, &entry.address, &address)) return entry;
        }
        return null;
    }

    /// A free slot, else the least recently seen address that is not locked
    /// out: cycling through addresses must not push a lockout out of the
    /// table. Only when every slot is locked does the oldest one go.
    fn claim(self: *LoginLimiter, address: [16]u8, now: i64) *Entry {
        var oldest: ?*Entry = null;
        var oldest_locked = &self.entries[0];
        for (&self.entries) |*entry| {
            if (!entry.used) {
                oldest = entry;
                break;
            }
            if (entry.locked_until > now) {
                if (entry.last_seen < oldest_locked.last_seen or oldest_locked.locked_until <= now) oldest_locked = entry;
                continue;
            }
            if (oldest == null or entry.last_seen < oldest.?.last_seen) oldest = entry;
        }
        const slot = oldest orelse oldest_locked;
        slot.* = .{ .used = true, .address = address, .window_start = now, .last_seen = now };
        return slot;
    }

    /// One device on IPv6 usually holds a whole /64, so that is what is
    /// counted; IPv4 (stored IPv4-mapped) is counted per address.
    fn key(address: [16]u8) [16]u8 {
        const mapped_prefix = [_]u8{0} ** 10 ++ [_]u8{ 0xff, 0xff };
        if (std.mem.eql(u8, address[0..12], &mapped_prefix)) return address;
        var out = address;
        @memset(out[8..], 0);
        return out;
    }
};

pub fn hashPassword(allocator: std.mem.Allocator, io: std.Io, password: []const u8) ![]u8 {
    var output: [256]u8 = undefined;
    const encoded = try std.crypto.pwhash.argon2.strHash(password, .{
        .allocator = allocator,
        .params = std.crypto.pwhash.argon2.Params.interactive_2id,
        .mode = .argon2id,
    }, &output, io);
    return allocator.dupe(u8, encoded);
}

pub fn verifyPassword(allocator: std.mem.Allocator, io: std.Io, encoded: []const u8, password: []const u8) bool {
    std.crypto.pwhash.argon2.strVerify(encoded, password, .{ .allocator = allocator }, io) catch return false;
    return true;
}

fn encodeHex(out: []u8, input: []const u8) void {
    const alphabet = "0123456789abcdef";
    for (input, 0..) |byte, index| {
        out[index * 2] = alphabet[byte >> 4];
        out[index * 2 + 1] = alphabet[byte & 0x0f];
    }
}

test "session tokens are opaque fixed-width cookie values" {
    var store = Store.init();
    const created = try store.create(std.testing.io, 1000, "admin", .admin, true);
    try std.testing.expectEqual(@as(usize, 64), created.token.len);
    try std.testing.expect(store.find(&created.token, 1001) != null);
    try std.testing.expect(store.remove(&created.token) != null);
    try std.testing.expect(store.find(&created.token, 1002) == null);
}

test "a full session table evicts the least recently used session instead of refusing logins" {
    var store = Store.init();
    var first: [64]u8 = undefined;
    for (0..max_sessions) |index| {
        const created = try store.create(std.testing.io, @intCast(1000 + index), "viewer", .viewer, false);
        if (index == 0) first = created.token;
        try std.testing.expect(created.evicted == null);
    }
    const extra = try store.create(std.testing.io, 5000, "admin", .admin, false);
    try std.testing.expect(extra.evicted != null);
    try std.testing.expect(store.find(&extra.token, 5001) != null);
    // The oldest session made room.
    try std.testing.expect(store.find(&first, 5001) == null);
}

test "sessions expire when idle and after their absolute lifetime" {
    var store = Store.init();
    const created = try store.create(std.testing.io, 0, "admin", .admin, false);
    try std.testing.expect(store.find(&created.token, idle_timeout_seconds) != null);
    try std.testing.expect(store.find(&created.token, 2 * idle_timeout_seconds + 1) == null);

    const kept = try store.create(std.testing.io, 0, "admin", .admin, false);
    var now: i64 = 0;
    while (now < absolute_timeout_seconds) : (now += idle_timeout_seconds / 2) {
        try std.testing.expect(store.find(&kept.token, now) != null);
    }
    try std.testing.expect(store.find(&kept.token, absolute_timeout_seconds + 1) == null);
}

test "a password change can keep the current session and end the others" {
    var store = Store.init();
    const current = try store.create(std.testing.io, 10, "admin", .admin, false);
    const other = try store.create(std.testing.io, 10, "admin", .admin, false);
    store.invalidateUser("admin", hashToken(&current.token));
    try std.testing.expect(store.find(&current.token, 11) != null);
    try std.testing.expect(store.find(&other.token, 11) == null);
}

test "repeated failures lock out one address without affecting others" {
    var limiter = LoginLimiter{};
    const attacker: [16]u8 = @splat(1);
    const neighbour: [16]u8 = @splat(2);
    var attempt: u8 = 0;
    while (attempt < LoginLimiter.max_failures) : (attempt += 1) {
        try std.testing.expect(limiter.retryAfter(std.testing.io, attacker, 100) == null);
        limiter.recordFailure(std.testing.io, attacker, 100);
    }
    try std.testing.expect(limiter.retryAfter(std.testing.io, attacker, 101) != null);
    try std.testing.expect(limiter.retryAfter(std.testing.io, neighbour, 101) == null);
    try std.testing.expect(limiter.retryAfter(std.testing.io, attacker, 101 + LoginLimiter.lockout_seconds) == null);
}

test "a lockout survives a flood of other addresses and covers an IPv6 /64" {
    var limiter = LoginLimiter{};
    var attacker: [16]u8 = @splat(0);
    attacker[0] = 0x20;
    attacker[1] = 0x01;
    for (0..LoginLimiter.max_failures) |_| limiter.recordFailure(std.testing.io, attacker, 100);
    try std.testing.expect(limiter.retryAfter(std.testing.io, attacker, 101) != null);
    // Another address in the same /64 is the same device.
    var sibling = attacker;
    sibling[15] = 0x99;
    try std.testing.expect(limiter.retryAfter(std.testing.io, sibling, 101) != null);
    // Hundreds of fresh addresses do not evict the lockout.
    for (0..1000) |index| {
        var other: [16]u8 = @splat(0);
        other[10] = 0xff;
        other[11] = 0xff;
        std.mem.writeInt(u32, other[12..16], @intCast(index + 1), .big);
        limiter.recordFailure(std.testing.io, other, 101);
    }
    try std.testing.expect(limiter.retryAfter(std.testing.io, attacker, 102) != null);
}
