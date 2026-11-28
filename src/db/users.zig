//! Operator accounts.

const std = @import("std");
const c = @import("sqlite.zig");
const Database = @import("Database.zig");
const columnTextDup = @import("Database.zig").columnTextDup;
const bindText = @import("statement.zig").bindText;

pub const User = struct {
    username: []u8,
    password_hash: []u8,
    role: Role,
    must_change_password: bool,

    pub fn deinit(self: User, allocator: std.mem.Allocator) void {
        allocator.free(self.username);
        allocator.free(self.password_hash);
    }
};

pub const Role = enum { admin, viewer };

pub const UserAccount = struct {
    username: []u8,
    role: Role,
    must_change_password: bool,
    disabled: bool,
    created_at: []u8,

    pub fn deinit(self: UserAccount, allocator: std.mem.Allocator) void {
        allocator.free(self.username);
        allocator.free(self.created_at);
    }
};

pub fn userCount(self: Database) !usize {
    const statement = try self.prepare("SELECT COUNT(*) FROM users;");
    defer _ = c.sqlite3_finalize(statement);
    if (c.sqlite3_step(statement) != c.SQLITE_ROW) return error.DatabaseError;
    return @intCast(c.sqlite3_column_int(statement, 0));
}

pub fn createBootstrapAdmin(self: Database, password_hash: []const u8) !void {
    if (try self.userCount() != 0) return;
    const statement = try self.prepare("INSERT INTO users(id, username, password_hash, role, must_change_password) VALUES ('bootstrap-admin', 'admin', ?, 'admin', 1);");
    defer _ = c.sqlite3_finalize(statement);
    try bindText(statement, 1, password_hash);
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
}

pub fn findUser(self: Database, username: []const u8) !?User {
    const statement = try self.prepare("SELECT username, password_hash, role, must_change_password FROM users WHERE username = ? AND disabled_at IS NULL;");
    defer _ = c.sqlite3_finalize(statement);
    try bindText(statement, 1, username);
    if (c.sqlite3_step(statement) == c.SQLITE_DONE) return null;
    const username_text = c.sqlite3_column_text(statement, 0) orelse return error.DatabaseError;
    const hash_text = c.sqlite3_column_text(statement, 1) orelse return error.DatabaseError;
    const role_text = std.mem.span(c.sqlite3_column_text(statement, 2) orelse return error.DatabaseError);
    return .{
        .username = try self.allocator.dupe(u8, std.mem.span(username_text)),
        .password_hash = try self.allocator.dupe(u8, std.mem.span(hash_text)),
        .role = if (std.mem.eql(u8, role_text, "admin")) .admin else .viewer,
        .must_change_password = c.sqlite3_column_int(statement, 3) != 0,
    };
}

pub fn changePassword(self: Database, username: []const u8, password_hash: []const u8) !void {
    const statement = try self.prepare("UPDATE users SET password_hash = ?, must_change_password = 0 WHERE username = ? AND disabled_at IS NULL;");
    defer _ = c.sqlite3_finalize(statement);
    try bindText(statement, 1, password_hash);
    try bindText(statement, 2, username);
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
}

pub fn listUsers(self: Database) ![]UserAccount {
    const statement = try self.prepare("SELECT username, role, must_change_password, disabled_at, created_at FROM users ORDER BY username COLLATE NOCASE;");
    defer _ = c.sqlite3_finalize(statement);
    var result: std.ArrayList(UserAccount) = .empty;
    errdefer {
        for (result.items) |user| user.deinit(self.allocator);
        result.deinit(self.allocator);
    }
    while (true) {
        const status = c.sqlite3_step(statement);
        if (status == c.SQLITE_DONE) break;
        if (status != c.SQLITE_ROW) return error.DatabaseError;
        const role_text = std.mem.span(c.sqlite3_column_text(statement, 1) orelse return error.DatabaseError);
        try result.append(self.allocator, .{
            .username = try columnTextDup(self, statement, 0),
            .role = if (std.mem.eql(u8, role_text, "admin")) .admin else .viewer,
            .must_change_password = c.sqlite3_column_int(statement, 2) != 0,
            .disabled = c.sqlite3_column_type(statement, 3) != c.SQLITE_NULL,
            .created_at = try columnTextDup(self, statement, 4),
        });
    }
    return result.toOwnedSlice(self.allocator);
}

pub fn createUser(self: Database, username: []const u8, password_hash: []const u8, role: Role) !void {
    const statement = try self.prepare("INSERT INTO users(id, username, password_hash, role, must_change_password) VALUES ('user-' || ?, ?, ?, ?, 1);");
    defer _ = c.sqlite3_finalize(statement);
    try bindText(statement, 1, username);
    try bindText(statement, 2, username);
    try bindText(statement, 3, password_hash);
    try bindText(statement, 4, @tagName(role));
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
}

pub fn updateUserRole(self: Database, username: []const u8, role: Role) !bool {
    const statement = try self.prepare("UPDATE users SET role = ? WHERE username = ?;");
    defer _ = c.sqlite3_finalize(statement);
    try bindText(statement, 1, @tagName(role));
    try bindText(statement, 2, username);
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
    return self.changesMade();
}

pub fn setUserDisabled(self: Database, username: []const u8, disabled: bool) !bool {
    const statement = try self.prepare(if (disabled) "UPDATE users SET disabled_at = CURRENT_TIMESTAMP WHERE username = ? AND disabled_at IS NULL;" else "UPDATE users SET disabled_at = NULL WHERE username = ? AND disabled_at IS NOT NULL;");
    defer _ = c.sqlite3_finalize(statement);
    try bindText(statement, 1, username);
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
    return self.changesMade();
}

pub fn resetUserPassword(self: Database, username: []const u8, password_hash: []const u8) !bool {
    const statement = try self.prepare("UPDATE users SET password_hash = ?, must_change_password = 1 WHERE username = ? AND disabled_at IS NULL;");
    defer _ = c.sqlite3_finalize(statement);
    try bindText(statement, 1, password_hash);
    try bindText(statement, 2, username);
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
    return self.changesMade();
}

pub fn enabledAdminCount(self: Database) !usize {
    const statement = try self.prepare("SELECT COUNT(*) FROM users WHERE role = 'admin' AND disabled_at IS NULL;");
    defer _ = c.sqlite3_finalize(statement);
    if (c.sqlite3_step(statement) != c.SQLITE_ROW) return error.DatabaseError;
    return @intCast(c.sqlite3_column_int(statement, 0));
}

/// True while the only account is the bootstrap administrator that has
/// not yet chosen its own password -- the one time it is useful for the
/// sign-in page to mention the default credentials.
pub fn bootstrapPending(self: Database) !bool {
    const statement = try self.prepare("SELECT COUNT(*), SUM(must_change_password) FROM users WHERE disabled_at IS NULL;");
    defer _ = c.sqlite3_finalize(statement);
    if (c.sqlite3_step(statement) != c.SQLITE_ROW) return error.DatabaseError;
    return c.sqlite3_column_int(statement, 0) == 1 and c.sqlite3_column_int(statement, 1) == 1;
}
