//! Login sessions and the last media client seen.

const std = @import("std");
const c = @import("sqlite.zig");
const Database = @import("Database.zig");
const columnTextDup = @import("Database.zig").columnTextDup;
const bindInt64 = @import("statement.zig").bindInt64;
const bindOptionalText = @import("statement.zig").bindOptionalText;
const bindText = @import("statement.zig").bindText;
const Role = @import("users.zig").Role;

pub const StoredSession = struct {
    token_hash: []u8,
    username: []u8,
    role: Role,
    must_change_password: bool,
    created_at: i64,
    last_seen_at: i64,

    pub fn deinit(self: StoredSession, allocator: std.mem.Allocator) void {
        allocator.free(self.token_hash);
        allocator.free(self.username);
    }
};

pub fn insertSession(self: Database, token_hash_hex: []const u8, username: []const u8, created_at: i64) !void {
    const statement = try self.prepare("INSERT OR REPLACE INTO sessions(token_hash, username, created_at, last_seen_at) VALUES (?, ?, ?, ?);");
    defer _ = c.sqlite3_finalize(statement);
    try bindText(statement, 1, token_hash_hex);
    try bindText(statement, 2, username);
    try bindInt64(statement, 3, created_at);
    try bindInt64(statement, 4, created_at);
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
}

pub fn touchSession(self: Database, token_hash_hex: []const u8, last_seen_at: i64) !void {
    const statement = try self.prepare("UPDATE sessions SET last_seen_at = ? WHERE token_hash = ?;");
    defer _ = c.sqlite3_finalize(statement);
    try bindInt64(statement, 1, last_seen_at);
    try bindText(statement, 2, token_hash_hex);
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
}

pub fn deleteSession(self: Database, token_hash_hex: []const u8) !void {
    const statement = try self.prepare("DELETE FROM sessions WHERE token_hash = ?;");
    defer _ = c.sqlite3_finalize(statement);
    try bindText(statement, 1, token_hash_hex);
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
}

/// Remove every stored session of a user, except optionally one.
pub fn deleteSessionsForUser(self: Database, username: []const u8, keep_hash_hex: ?[]const u8) !void {
    const statement = try self.prepare("DELETE FROM sessions WHERE username = ? AND token_hash != COALESCE(?, '');");
    defer _ = c.sqlite3_finalize(statement);
    try bindText(statement, 1, username);
    try bindOptionalText(statement, 2, keep_hash_hex);
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
}

pub const MediaContact = struct {
    client: []u8,
    path: []u8,
    user_agent: []u8,
    seen_at: i64,

    pub fn deinit(self: MediaContact, allocator: std.mem.Allocator) void {
        allocator.free(self.client);
        allocator.free(self.path);
        allocator.free(self.user_agent);
    }
};

/// The last client that reached the Plex/HDHomeRun surface, as recorded
/// before the previous shutdown. Null on an installation nothing has used.
pub fn loadMediaContact(self: Database) !?MediaContact {
    const statement = try self.prepare("SELECT client, path, user_agent, seen_at FROM media_contact WHERE id = 1;");
    defer _ = c.sqlite3_finalize(statement);
    const status = c.sqlite3_step(statement);
    if (status == c.SQLITE_DONE) return null;
    if (status != c.SQLITE_ROW) return error.DatabaseError;
    const client = try columnTextDup(self, statement, 0);
    errdefer self.allocator.free(client);
    const path = try columnTextDup(self, statement, 1);
    errdefer self.allocator.free(path);
    const user_agent = try columnTextDup(self, statement, 2);
    return .{ .client = client, .path = path, .user_agent = user_agent, .seen_at = c.sqlite3_column_int64(statement, 3) };
}

pub fn saveMediaContact(self: Database, client: []const u8, path: []const u8, user_agent: []const u8, seen_at: i64) !void {
    const statement = try self.prepare(
        "INSERT INTO media_contact(id, client, path, user_agent, seen_at) VALUES (1, ?, ?, ?, ?) " ++
            "ON CONFLICT(id) DO UPDATE SET client = excluded.client, path = excluded.path, user_agent = excluded.user_agent, seen_at = excluded.seen_at;",
    );
    defer _ = c.sqlite3_finalize(statement);
    try bindText(statement, 1, client);
    try bindText(statement, 2, path);
    try bindText(statement, 3, user_agent);
    try bindInt64(statement, 4, seen_at);
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
}

/// Sessions still within both lifetimes, for enabled accounts, with each
/// account's current role. Expired and orphaned rows are deleted first.
pub fn loadSessions(self: Database, idle_floor: i64, absolute_floor: i64) ![]StoredSession {
    {
        const prune = try self.prepare("DELETE FROM sessions WHERE last_seen_at < ? OR created_at < ? OR username NOT IN (SELECT username FROM users WHERE disabled_at IS NULL);");
        defer _ = c.sqlite3_finalize(prune);
        try bindInt64(prune, 1, idle_floor);
        try bindInt64(prune, 2, absolute_floor);
        if (c.sqlite3_step(prune) != c.SQLITE_DONE) return error.DatabaseError;
    }
    const statement = try self.prepare("SELECT s.token_hash, u.username, u.role, u.must_change_password, s.created_at, s.last_seen_at FROM sessions AS s JOIN users AS u ON u.username = s.username AND u.disabled_at IS NULL ORDER BY s.last_seen_at DESC LIMIT 256;");
    defer _ = c.sqlite3_finalize(statement);
    var result: std.ArrayList(StoredSession) = .empty;
    errdefer {
        for (result.items) |item| item.deinit(self.allocator);
        result.deinit(self.allocator);
    }
    while (true) {
        const status = c.sqlite3_step(statement);
        if (status == c.SQLITE_DONE) break;
        if (status != c.SQLITE_ROW) return error.DatabaseError;
        const role_text = std.mem.span(c.sqlite3_column_text(statement, 2) orelse return error.DatabaseError);
        try result.append(self.allocator, .{
            .token_hash = try columnTextDup(self, statement, 0),
            .username = try columnTextDup(self, statement, 1),
            .role = if (std.mem.eql(u8, role_text, "admin")) .admin else .viewer,
            .must_change_password = c.sqlite3_column_int(statement, 3) != 0,
            .created_at = c.sqlite3_column_int64(statement, 4),
            .last_seen_at = c.sqlite3_column_int64(statement, 5),
        });
    }
    return result.toOwnedSlice(self.allocator);
}

test "the last media client survives a reopen and is overwritten in place" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    {
        const database = try Database.init(std.testing.allocator, std.testing.io, path_buffer[0..path_len]);
        defer database.deinit();
        try std.testing.expect(try database.loadMediaContact() == null);
        try database.saveMediaContact("127.0.0.1:1", "discover.json", "PlexMediaServer/1", 100);
        try database.saveMediaContact("127.0.0.1:2", "stream", "", 200);
    }
    const database = try Database.init(std.testing.allocator, std.testing.io, path_buffer[0..path_len]);
    defer database.deinit();
    const stored = (try database.loadMediaContact()).?;
    defer stored.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("127.0.0.1:2", stored.client);
    try std.testing.expectEqualStrings("stream", stored.path);
    try std.testing.expectEqualStrings("", stored.user_agent);
    try std.testing.expectEqual(@as(i64, 200), stored.seen_at);
}

test "sessions persist by token hash and are pruned with their account" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const database = try Database.init(std.testing.allocator, std.testing.io, path_buffer[0..path_len]);
    defer database.deinit();
    try database.createBootstrapAdmin("hash");
    try std.testing.expect(try database.bootstrapPending());
    try database.insertSession("a" ** 64, "admin", 1000);
    try database.insertSession("b" ** 64, "admin", 10);
    try database.insertSession("c" ** 64, "ghost", 1000);
    // "b" is past its idle floor; "ghost" has no account.
    const loaded = try database.loadSessions(500, 0);
    defer {
        for (loaded) |item| item.deinit(std.testing.allocator);
        std.testing.allocator.free(loaded);
    }
    try std.testing.expectEqual(@as(usize, 1), loaded.len);
    try std.testing.expectEqualStrings("a" ** 64, loaded[0].token_hash);
    try std.testing.expectEqual(Role.admin, loaded[0].role);
    try database.deleteSessionsForUser("admin", null);
    const after = try database.loadSessions(0, 0);
    defer std.testing.allocator.free(after);
    try std.testing.expectEqual(@as(usize, 0), after.len);
    try database.changePassword("admin", "new-hash");
    try std.testing.expect(!try database.bootstrapPending());
}
