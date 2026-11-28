//! The subset of the SQLite C API that DVBZig uses.

pub const sqlite3 = opaque {};
pub const sqlite3_stmt = opaque {};

pub extern fn sqlite3_open_v2(filename: [*:0]const u8, database: *?*sqlite3, flags: c_int, vfs: ?[*:0]const u8) c_int;
pub extern fn sqlite3_close_v2(database: *sqlite3) c_int;
pub extern fn sqlite3_exec(database: *sqlite3, sql: [*:0]const u8, callback: ?*const anyopaque, callback_arg: ?*anyopaque, error_message: ?*?[*:0]u8) c_int;
pub extern fn sqlite3_free(pointer: ?*anyopaque) void;
pub extern fn sqlite3_errmsg(database: *sqlite3) [*:0]const u8;
pub extern fn sqlite3_prepare_v2(database: *sqlite3, sql: [*:0]const u8, length: c_int, statement: *?*sqlite3_stmt, tail: ?*?[*:0]const u8) c_int;
pub extern fn sqlite3_finalize(statement: *sqlite3_stmt) c_int;
pub extern fn sqlite3_step(statement: *sqlite3_stmt) c_int;
pub extern fn sqlite3_bind_text(statement: *sqlite3_stmt, index: c_int, value: [*]const u8, length: c_int, destructor: ?*const anyopaque) c_int;
pub extern fn sqlite3_bind_null(statement: *sqlite3_stmt, index: c_int) c_int;
pub extern fn sqlite3_bind_int(statement: *sqlite3_stmt, index: c_int, value: c_int) c_int;
pub extern fn sqlite3_column_text(statement: *sqlite3_stmt, column: c_int) ?[*:0]const u8;
pub extern fn sqlite3_column_bytes(statement: *sqlite3_stmt, column: c_int) c_int;
pub extern fn sqlite3_column_int(statement: *sqlite3_stmt, column: c_int) c_int;
pub extern fn sqlite3_column_int64(statement: *sqlite3_stmt, column: c_int) i64;
pub extern fn sqlite3_bind_int64(statement: *sqlite3_stmt, index: c_int, value: i64) c_int;
pub extern fn sqlite3_column_type(statement: *sqlite3_stmt, column: c_int) c_int;
pub extern fn sqlite3_changes(database: *sqlite3) c_int;
pub extern fn sqlite3_reset(statement: *sqlite3_stmt) c_int;
pub extern fn sqlite3_clear_bindings(statement: *sqlite3_stmt) c_int;

pub const SQLITE_OK = 0;
pub const SQLITE_ROW = 100;
pub const SQLITE_DONE = 101;
pub const SQLITE_CONSTRAINT = 19;
pub const SQLITE_MISMATCH = 20;
pub const SQLITE_INTEGER = 1;
pub const SQLITE_NULL = 5;
pub const SQLITE_OPEN_READWRITE = 0x00000002;
pub const SQLITE_OPEN_CREATE = 0x00000004;
pub const SQLITE_TRANSIENT: ?*const anyopaque = @ptrFromInt(@as(usize, @bitCast(@as(isize, -1))));
