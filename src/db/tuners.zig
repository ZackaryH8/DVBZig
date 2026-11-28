//! Warm MUX pins and signal-quality history.

const std = @import("std");
const c = @import("sqlite.zig");
const Database = @import("Database.zig");
const columnTextDup = @import("Database.zig").columnTextDup;
const bindInt = @import("statement.zig").bindInt;
const bindOptionalInt = @import("statement.zig").bindOptionalInt;
const bindOptionalSignedInt = @import("statement.zig").bindOptionalSignedInt;
const bindText = @import("statement.zig").bindText;

pub const SignalSampleInput = struct {
    adapter_index: u8,
    frontend_index: u8,
    locked: bool,
    strength_percent: ?u8,
    cnr_db_milli: ?i32,
    cnr_percent: ?u8,
    bit_error_rate_ppb: ?u32,
    uncorrected_blocks: ?u32,
};

pub const SignalSample = struct {
    adapter_index: u8,
    frontend_index: u8,
    locked: bool,
    strength_percent: ?u8,
    cnr_db_milli: ?i32,
    cnr_percent: ?u8,
    bit_error_rate_ppb: ?u32,
    uncorrected_blocks: ?u32,
    collected_at: []u8,

    pub fn deinit(self: SignalSample, allocator: std.mem.Allocator) void {
        allocator.free(self.collected_at);
    }
};

/// A durable operator warm-MUX intent. Frontend identity is explicit: an
/// adapter may expose more than one Linux DVB frontend.
pub const TunerPin = struct {
    adapter_index: u8,
    frontend_index: u8,
    multiplex_id: []u8,
    multiplex_name: []u8,
    frequency_hz: u32,
    delivery_system: []u8,
    pre_tune: bool,
    created_at: []u8,

    pub fn deinit(self: TunerPin, allocator: std.mem.Allocator) void {
        allocator.free(self.multiplex_id);
        allocator.free(self.multiplex_name);
        allocator.free(self.delivery_system);
        allocator.free(self.created_at);
    }
};

pub fn recordSignalSamples(self: Database, samples: []const SignalSampleInput) !void {
    const statement = try self.prepare(
        "INSERT INTO tuner_signal_samples(adapter_index, frontend_index, locked, strength_percent, cnr_db_milli, cnr_percent, bit_error_rate_ppb, uncorrected_blocks) " ++
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?);",
    );
    defer _ = c.sqlite3_finalize(statement);
    for (samples) |sample| {
        try bindInt(statement, 1, sample.adapter_index);
        try bindInt(statement, 2, sample.frontend_index);
        try bindInt(statement, 3, if (sample.locked) 1 else 0);
        try bindOptionalInt(statement, 4, sample.strength_percent);
        try bindOptionalSignedInt(statement, 5, sample.cnr_db_milli);
        try bindOptionalInt(statement, 6, sample.cnr_percent);
        try bindOptionalInt(statement, 7, sample.bit_error_rate_ppb);
        try bindOptionalInt(statement, 8, sample.uncorrected_blocks);
        if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
        if (c.sqlite3_reset(statement) != c.SQLITE_OK or c.sqlite3_clear_bindings(statement) != c.SQLITE_OK) return error.DatabaseError;
    }
    // Retain enough operational context for week-over-week investigation,
    // while keeping the embedded database bounded on busy dashboards.
    try self.exec("DELETE FROM tuner_signal_samples WHERE collected_at < datetime('now', '-7 days');");
}

pub fn listSignalSamples(self: Database, hours: u16) ![]SignalSample {
    const statement = try self.prepare(
        "SELECT adapter_index, frontend_index, locked, strength_percent, cnr_db_milli, cnr_percent, bit_error_rate_ppb, uncorrected_blocks, collected_at " ++
            "FROM tuner_signal_samples WHERE collected_at >= datetime('now', ? || ' hours') " ++
            "ORDER BY collected_at ASC, id ASC;",
    );
    defer _ = c.sqlite3_finalize(statement);
    var range: [12]u8 = undefined;
    const range_text = try std.fmt.bufPrint(&range, "-{d}", .{hours});
    try bindText(statement, 1, range_text);
    var result: std.ArrayList(SignalSample) = .empty;
    errdefer {
        for (result.items) |sample| sample.deinit(self.allocator);
        result.deinit(self.allocator);
    }
    while (true) {
        const status = c.sqlite3_step(statement);
        if (status == c.SQLITE_DONE) break;
        if (status != c.SQLITE_ROW) return error.DatabaseError;
        try result.append(self.allocator, .{
            .adapter_index = @intCast(c.sqlite3_column_int(statement, 0)),
            .frontend_index = @intCast(c.sqlite3_column_int(statement, 1)),
            .locked = c.sqlite3_column_int(statement, 2) != 0,
            .strength_percent = if (c.sqlite3_column_type(statement, 3) == c.SQLITE_NULL) null else @intCast(c.sqlite3_column_int(statement, 3)),
            .cnr_db_milli = if (c.sqlite3_column_type(statement, 4) == c.SQLITE_NULL) null else c.sqlite3_column_int(statement, 4),
            .cnr_percent = if (c.sqlite3_column_type(statement, 5) == c.SQLITE_NULL) null else @intCast(c.sqlite3_column_int(statement, 5)),
            .bit_error_rate_ppb = if (c.sqlite3_column_type(statement, 6) == c.SQLITE_NULL) null else @intCast(c.sqlite3_column_int(statement, 6)),
            .uncorrected_blocks = if (c.sqlite3_column_type(statement, 7) == c.SQLITE_NULL) null else @intCast(c.sqlite3_column_int(statement, 7)),
            .collected_at = try columnTextDup(self, statement, 8),
        });
    }
    return result.toOwnedSlice(self.allocator);
}

pub fn listTunerPins(self: Database) ![]TunerPin {
    const statement = try self.prepare(
        "SELECT p.adapter_index, p.frontend_index, p.multiplex_id, COALESCE(m.name, ''), m.frequency_hz, " ++
            "m.delivery_system, p.pre_tune, p.created_at " ++
            "FROM tuner_pins AS p JOIN multiplexes AS m ON m.id = p.multiplex_id " ++
            "ORDER BY p.adapter_index, p.frontend_index;",
    );
    defer _ = c.sqlite3_finalize(statement);
    var result: std.ArrayList(TunerPin) = .empty;
    errdefer {
        for (result.items) |pin| pin.deinit(self.allocator);
        result.deinit(self.allocator);
    }
    while (true) {
        const status = c.sqlite3_step(statement);
        if (status == c.SQLITE_DONE) break;
        if (status != c.SQLITE_ROW) return error.DatabaseError;
        try result.append(self.allocator, .{
            .adapter_index = @intCast(c.sqlite3_column_int(statement, 0)),
            .frontend_index = @intCast(c.sqlite3_column_int(statement, 1)),
            .multiplex_id = try columnTextDup(self, statement, 2),
            .multiplex_name = try columnTextDup(self, statement, 3),
            .frequency_hz = @intCast(c.sqlite3_column_int(statement, 4)),
            .delivery_system = try columnTextDup(self, statement, 5),
            .pre_tune = c.sqlite3_column_int(statement, 6) != 0,
            .created_at = try columnTextDup(self, statement, 7),
        });
    }
    return result.toOwnedSlice(self.allocator);
}

pub fn setTunerPin(self: Database, adapter_index: u8, frontend_index: u8, multiplex_id: []const u8, pre_tune: bool) !void {
    const existing = try self.prepare("SELECT adapter_index, frontend_index FROM tuner_pins WHERE multiplex_id = ?;");
    defer _ = c.sqlite3_finalize(existing);
    try bindText(existing, 1, multiplex_id);
    if (c.sqlite3_step(existing) == c.SQLITE_ROW) {
        const existing_adapter: u8 = @intCast(c.sqlite3_column_int(existing, 0));
        const existing_frontend: u8 = @intCast(c.sqlite3_column_int(existing, 1));
        if (existing_adapter != adapter_index or existing_frontend != frontend_index) return error.MultiplexAlreadyPinned;
    }
    const statement = try self.prepare(
        "INSERT INTO tuner_pins(adapter_index, frontend_index, multiplex_id, pre_tune) VALUES (?, ?, ?, ?) " ++
            "ON CONFLICT(adapter_index, frontend_index) DO UPDATE SET multiplex_id = excluded.multiplex_id, " ++
            "pre_tune = excluded.pre_tune, created_at = CURRENT_TIMESTAMP;",
    );
    defer _ = c.sqlite3_finalize(statement);
    try bindInt(statement, 1, adapter_index);
    try bindInt(statement, 2, frontend_index);
    try bindText(statement, 3, multiplex_id);
    try bindInt(statement, 4, if (pre_tune) 1 else 0);
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
}

pub fn removeTunerPin(self: Database, adapter_index: u8, frontend_index: u8) !bool {
    const statement = try self.prepare("DELETE FROM tuner_pins WHERE adapter_index = ? AND frontend_index = ?;");
    defer _ = c.sqlite3_finalize(statement);
    try bindInt(statement, 1, adapter_index);
    try bindInt(statement, 2, frontend_index);
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
    // `changes()` is connection-local and tells callers whether a durable
    // reservation existed before this idempotent release.
    const changed = try self.prepare("SELECT changes();");
    defer _ = c.sqlite3_finalize(changed);
    if (c.sqlite3_step(changed) != c.SQLITE_ROW) return error.DatabaseError;
    return c.sqlite3_column_int(changed, 0) != 0;
}

test "signal samples are retained and returned in time order" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const database = try Database.init(std.testing.allocator, std.testing.io, path_buffer[0..path_len]);
    defer database.deinit();
    try database.recordSignalSamples(&.{.{
        .adapter_index = 0,
        .frontend_index = 0,
        .locked = true,
        .strength_percent = 78,
        .cnr_db_milli = 26_400,
        .cnr_percent = null,
        .bit_error_rate_ppb = 0,
        .uncorrected_blocks = 0,
    }});
    const samples = try database.listSignalSamples(1);
    defer {
        for (samples) |sample| sample.deinit(std.testing.allocator);
        std.testing.allocator.free(samples);
    }
    try std.testing.expectEqual(@as(usize, 1), samples.len);
    try std.testing.expect(samples[0].locked);
    try std.testing.expectEqual(@as(?u8, 78), samples[0].strength_percent);
}

test "warm MUX pins are exclusive, durable, and frontend-specific" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const database = try Database.init(std.testing.allocator, std.testing.io, path_buffer[0..path_len]);
    defer database.deinit();

    try database.upsertMultiplex(.{
        .frequency_hz = 482_000_000,
        .bandwidth_hz = 8_000_000,
        .delivery_system = "DVB-T",
        .name = "C22 BBC A",
    });
    try database.setTunerPin(0, 0, "mux-DVB-T-482000000-8000000", true);
    const pins = try database.listTunerPins();
    defer {
        for (pins) |pin| pin.deinit(std.testing.allocator);
        std.testing.allocator.free(pins);
    }
    try std.testing.expectEqual(@as(usize, 1), pins.len);
    try std.testing.expectEqual(@as(u8, 0), pins[0].adapter_index);
    try std.testing.expectEqual(@as(u8, 0), pins[0].frontend_index);
    try std.testing.expect(pins[0].pre_tune);
    try std.testing.expectEqualStrings("C22 BBC A", pins[0].multiplex_name);
    try std.testing.expect(try database.removeTunerPin(0, 0));
    try database.setTunerPin(0, 1, "mux-DVB-T-482000000-8000000", true);
    try std.testing.expectError(error.MultiplexAlreadyPinned, database.setTunerPin(1, 0, "mux-DVB-T-482000000-8000000", true));
    try std.testing.expect(try database.removeTunerPin(0, 1));
    try database.setTunerPin(2, 0, "mux-DVB-T-482000000-8000000", true);
    try std.testing.expect(try database.removeTunerPin(2, 0));
    try std.testing.expect(!(try database.removeTunerPin(0, 0)));
}

test "legacy duplicate tuner reservations migrate atomically to the lowest tuner index" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const data_dir = path_buffer[0..path_len];

    var database = try Database.init(std.testing.allocator, std.testing.io, data_dir);
    try database.upsertMultiplex(.{
        .frequency_hz = 482_000_000,
        .bandwidth_hz = 8_000_000,
        .delivery_system = "DVB-T",
        .name = "C22 BBC A",
    });
    try database.exec("DROP TABLE tuner_pins;");
    try database.exec(
        "CREATE TABLE tuner_pins (" ++
            "tuner_index INTEGER PRIMARY KEY, multiplex_id TEXT NOT NULL REFERENCES multiplexes(id), " ++
            "pre_tune INTEGER NOT NULL DEFAULT 1, created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP);",
    );
    try database.exec(
        "INSERT INTO tuner_pins(tuner_index, multiplex_id, pre_tune, created_at) VALUES " ++
            "(0, 'mux-DVB-T-482000000-8000000', 0, '2024-01-02 03:04:05'), " ++
            "(1, 'mux-DVB-T-482000000-8000000', 1, '2025-06-07 08:09:10');",
    );
    database.deinit();

    database = try Database.init(std.testing.allocator, std.testing.io, data_dir);
    defer database.deinit();
    const pins = try database.listTunerPins();
    defer {
        for (pins) |pin| pin.deinit(std.testing.allocator);
        std.testing.allocator.free(pins);
    }
    try std.testing.expectEqual(@as(usize, 1), pins.len);
    try std.testing.expectEqual(@as(u8, 0), pins[0].adapter_index);
    try std.testing.expectEqual(@as(u8, 0), pins[0].frontend_index);
    try std.testing.expect(!pins[0].pre_tune);
    try std.testing.expectEqualStrings("2024-01-02 03:04:05", pins[0].created_at);
}
