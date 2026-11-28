//! Binding parameters to, and reading columns from, prepared statements.

const std = @import("std");
const c = @import("sqlite.zig");

pub fn resetStatement(statement: *c.sqlite3_stmt) !void {
    if (c.sqlite3_reset(statement) != c.SQLITE_OK) return error.DatabaseError;
    if (c.sqlite3_clear_bindings(statement) != c.SQLITE_OK) return error.DatabaseError;
}

pub fn bindText(statement: *c.sqlite3_stmt, index: c_int, value: []const u8) !void {
    if (c.sqlite3_bind_text(statement, index, value.ptr, @intCast(value.len), c.SQLITE_TRANSIENT) != c.SQLITE_OK) return error.DatabaseError;
}

pub fn bindInt(statement: *c.sqlite3_stmt, index: c_int, value: u32) !void {
    if (c.sqlite3_bind_int(statement, index, @intCast(value)) != c.SQLITE_OK) return error.DatabaseError;
}

pub fn bindInt64(statement: *c.sqlite3_stmt, index: c_int, value: i64) !void {
    if (c.sqlite3_bind_int64(statement, index, value) != c.SQLITE_OK) return error.DatabaseError;
}

pub fn bindOptionalInt(statement: *c.sqlite3_stmt, index: c_int, value: anytype) !void {
    if (value) |integer| return bindInt(statement, index, integer);
    if (c.sqlite3_bind_null(statement, index) != c.SQLITE_OK) return error.DatabaseError;
}

pub fn bindOptionalText(statement: *c.sqlite3_stmt, index: c_int, value: ?[]const u8) !void {
    if (value) |text| {
        try bindText(statement, index, text);
    } else if (c.sqlite3_bind_null(statement, index) != c.SQLITE_OK) {
        return error.DatabaseError;
    }
}

pub fn bindOptionalSignedInt(statement: *c.sqlite3_stmt, index: c_int, value: ?i32) !void {
    if (value) |integer| {
        if (c.sqlite3_bind_int(statement, index, integer) != c.SQLITE_OK) return error.DatabaseError;
        return;
    }
    if (c.sqlite3_bind_null(statement, index) != c.SQLITE_OK) return error.DatabaseError;
}

pub fn columnOptionalU32(statement: *c.sqlite3_stmt, column: c_int) ?u32 {
    if (c.sqlite3_column_type(statement, column) == c.SQLITE_NULL) return null;
    return @intCast(c.sqlite3_column_int(statement, column));
}

pub fn columnTextAlloc(allocator: std.mem.Allocator, statement: *c.sqlite3_stmt, column: c_int) ![]u8 {
    return allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(statement, column) orelse return error.DatabaseError));
}
