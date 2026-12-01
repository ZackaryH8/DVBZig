//! Warm MUX pins and signal-quality history.

const std = @import("std");
const tuner_ports = @import("../dvb/tuner_ports.zig");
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
    /// The physical tuner. The indexes are only where it was last seen.
    tuner_key: []u8,
    adapter_index: u8,
    frontend_index: u8,
    multiplex_id: []u8,
    multiplex_name: []u8,
    frequency_hz: u32,
    delivery_system: []u8,
    pre_tune: bool,
    created_at: []u8,

    pub fn deinit(self: TunerPin, allocator: std.mem.Allocator) void {
        allocator.free(self.tuner_key);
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
            "m.delivery_system, p.pre_tune, p.created_at, p.tuner_key " ++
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
            .tuner_key = try columnTextDup(self, statement, 8),
        });
    }
    return result.toOwnedSlice(self.allocator);
}

pub fn setTunerPin(self: Database, tuner_key: []const u8, adapter_index: u8, frontend_index: u8, multiplex_id: []const u8, pre_tune: bool) !void {
    const existing = try self.prepare("SELECT 1 FROM tuner_pins WHERE multiplex_id = ? AND tuner_key <> ?;");
    defer _ = c.sqlite3_finalize(existing);
    try bindText(existing, 1, multiplex_id);
    try bindText(existing, 2, tuner_key);
    if (c.sqlite3_step(existing) == c.SQLITE_ROW) return error.MultiplexAlreadyPinned;
    const statement = try self.prepare(
        "INSERT INTO tuner_pins(tuner_key, adapter_index, frontend_index, multiplex_id, pre_tune) VALUES (?, ?, ?, ?, ?) " ++
            "ON CONFLICT(tuner_key) DO UPDATE SET adapter_index = excluded.adapter_index, frontend_index = excluded.frontend_index, " ++
            "multiplex_id = excluded.multiplex_id, pre_tune = excluded.pre_tune, created_at = CURRENT_TIMESTAMP;",
    );
    defer _ = c.sqlite3_finalize(statement);
    try bindText(statement, 1, tuner_key);
    try bindInt(statement, 2, adapter_index);
    try bindInt(statement, 3, frontend_index);
    try bindText(statement, 4, multiplex_id);
    try bindInt(statement, 5, if (pre_tune) 1 else 0);
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
}

/// Record where a tuner is now. A pin made before tuners had keys becomes the
/// pin of the tuner with that number.
pub fn adoptTunerPin(self: Database, tuner_key: []const u8, adapter_index: u8, frontend_index: u8) !void {
    const adopt = try self.prepare("UPDATE OR IGNORE tuner_pins SET tuner_key = ?1 WHERE tuner_key = 'adapter' || ?2 || '/frontend' || ?3;");
    defer _ = c.sqlite3_finalize(adopt);
    const move = try self.prepare("UPDATE tuner_pins SET adapter_index = ?2, frontend_index = ?3 WHERE tuner_key = ?1 AND (adapter_index <> ?2 OR frontend_index <> ?3);");
    defer _ = c.sqlite3_finalize(move);
    for ([_]*c.sqlite3_stmt{ adopt, move }) |statement| {
        try bindText(statement, 1, tuner_key);
        try bindInt(statement, 2, adapter_index);
        try bindInt(statement, 3, frontend_index);
        if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
    }
}

pub const TunerMode = struct {
    tuner_key: []u8,
    mode: []u8,

    pub fn deinit(self: TunerMode, allocator: std.mem.Allocator) void {
        allocator.free(self.tuner_key);
        allocator.free(self.mode);
    }
};

pub fn listTunerModes(self: Database) ![]TunerMode {
    const statement = try self.prepare("SELECT tuner_key, mode FROM tuner_modes ORDER BY tuner_key;");
    defer _ = c.sqlite3_finalize(statement);
    var result: std.ArrayList(TunerMode) = .empty;
    errdefer {
        for (result.items) |item| item.deinit(self.allocator);
        result.deinit(self.allocator);
    }
    while (true) {
        const status = c.sqlite3_step(statement);
        if (status == c.SQLITE_DONE) break;
        if (status != c.SQLITE_ROW) return error.DatabaseError;
        try result.append(self.allocator, .{ .tuner_key = try columnTextDup(self, statement, 0), .mode = try columnTextDup(self, statement, 1) });
    }
    return result.toOwnedSlice(self.allocator);
}

/// A null mode is the default, 'shared'.
pub fn setTunerMode(self: Database, tuner_key: []const u8, mode: ?[]const u8) !void {
    const statement = try self.prepare(if (mode == null)
        "DELETE FROM tuner_modes WHERE tuner_key = ?;"
    else
        "INSERT INTO tuner_modes(tuner_key, mode) VALUES (?, ?) ON CONFLICT(tuner_key) DO UPDATE SET mode = excluded.mode;");
    defer _ = c.sqlite3_finalize(statement);
    try bindText(statement, 1, tuner_key);
    if (mode) |value| try bindText(statement, 2, value);
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
}

pub const TunerPort = struct {
    serial_key: []u8,
    port_key: []u8,
    is_owner: bool,

    pub fn deinit(self: TunerPort, allocator: std.mem.Allocator) void {
        allocator.free(self.serial_key);
        allocator.free(self.port_key);
    }
};

pub fn listTunerPorts(self: Database) ![]TunerPort {
    const statement = try self.prepare("SELECT serial_key, port_key, is_owner FROM tuner_ports ORDER BY rowid;");
    defer _ = c.sqlite3_finalize(statement);
    var result: std.ArrayList(TunerPort) = .empty;
    errdefer {
        for (result.items) |item| item.deinit(self.allocator);
        result.deinit(self.allocator);
    }
    while (true) {
        const status = c.sqlite3_step(statement);
        if (status == c.SQLITE_DONE) break;
        if (status != c.SQLITE_ROW) return error.DatabaseError;
        const serial_key = try columnTextDup(self, statement, 0);
        errdefer self.allocator.free(serial_key);
        const port_key = try columnTextDup(self, statement, 1);
        errdefer self.allocator.free(port_key);
        try result.append(self.allocator, .{ .serial_key = serial_key, .port_key = port_key, .is_owner = c.sqlite3_column_int(statement, 2) != 0 });
    }
    return result.toOwnedSlice(self.allocator);
}

/// Replace what is stored with `bindings`.
pub fn saveTunerPorts(self: Database, bindings: []const tuner_ports.Binding) !void {
    try self.exec("BEGIN IMMEDIATE;");
    errdefer self.exec("ROLLBACK;") catch {};
    try self.exec("DELETE FROM tuner_ports;");
    for (bindings) |*binding| {
        const statement = try self.prepare("INSERT INTO tuner_ports(serial_key, port_key, is_owner) VALUES (?, ?, ?);");
        defer _ = c.sqlite3_finalize(statement);
        try bindText(statement, 1, binding.serial_key.slice());
        try bindText(statement, 2, binding.port_key.slice());
        try bindInt(statement, 3, @intFromBool(binding.owner));
        if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
    }
    try self.exec("COMMIT;");
}

pub fn removeTunerPin(self: Database, tuner_key: []const u8) !bool {
    const statement = try self.prepare("DELETE FROM tuner_pins WHERE tuner_key = ?;");
    defer _ = c.sqlite3_finalize(statement);
    try bindText(statement, 1, tuner_key);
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
    try database.setTunerPin("t0.0", 0, 0, "mux-DVB-T-482000000-8000000", true);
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
    try std.testing.expect(try database.removeTunerPin("t0.0"));
    try database.setTunerPin("t0.1", 0, 1, "mux-DVB-T-482000000-8000000", true);
    try std.testing.expectError(error.MultiplexAlreadyPinned, database.setTunerPin("t1.0", 1, 0, "mux-DVB-T-482000000-8000000", true));
    try std.testing.expect(try database.removeTunerPin("t0.1"));
    try database.setTunerPin("t2.0", 2, 0, "mux-DVB-T-482000000-8000000", true);
    try std.testing.expect(try database.removeTunerPin("t2.0"));
    try std.testing.expect(!(try database.removeTunerPin("t0.0")));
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
    try std.testing.expectEqualStrings("adapter0/frontend0", pins[0].tuner_key);

    // Found on adapter 0 at the first start, then on adapter 2 later.
    try database.adoptTunerPin("usb:a/0.0", 0, 0);
    try database.adoptTunerPin("usb:a/0.0", 2, 0);
    const adopted = try database.listTunerPins();
    defer {
        for (adopted) |pin| pin.deinit(std.testing.allocator);
        std.testing.allocator.free(adopted);
    }
    try std.testing.expectEqual(@as(usize, 1), adopted.len);
    try std.testing.expectEqualStrings("usb:a/0.0", adopted[0].tuner_key);
    try std.testing.expectEqual(@as(u8, 2), adopted[0].adapter_index);
}

test "tuner modes and the linger override are stored and cleared" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const database = try Database.init(std.testing.allocator, std.testing.io, path_buffer[0..path_len]);
    defer database.deinit();
    try database.setTunerMode("usb:a", "reserved");
    try database.setTunerMode("usb:a", "disabled");
    try database.setTunerMode("usb:b", "reserved");
    try database.setTunerMode("usb:b", null);
    const modes = try database.listTunerModes();
    defer {
        for (modes) |item| item.deinit(std.testing.allocator);
        std.testing.allocator.free(modes);
    }
    try std.testing.expectEqual(@as(usize, 1), modes.len);
    try std.testing.expectEqualStrings("disabled", modes[0].mode);

    try std.testing.expectEqual(@as(?u32, null), try database.tunerLingerSeconds());
    try database.setTunerLingerSeconds(600);
    try std.testing.expectEqual(@as(?u32, 600), try database.tunerLingerSeconds());
    try database.setTunerLingerSeconds(null);
    try std.testing.expectEqual(@as(?u32, null), try database.tunerLingerSeconds());
}

test "which port owns a tuner serial is stored and replaced" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const database = try Database.init(std.testing.allocator, std.testing.io, path_buffer[0..path_len]);
    defer database.deinit();
    var ports = tuner_ports.Registry{};
    try std.testing.expect(ports.add("usb:a", "usb@1", true));
    try std.testing.expect(ports.add("usb:a", "usb@2", false));
    for (0..2) |_| try database.saveTunerPorts(ports.bindings[0..ports.count]);
    const stored = try database.listTunerPorts();
    defer {
        for (stored) |item| item.deinit(std.testing.allocator);
        std.testing.allocator.free(stored);
    }
    try std.testing.expectEqual(@as(usize, 2), stored.len);
    try std.testing.expectEqualStrings("usb@1", stored[0].port_key);
    try std.testing.expect(stored[0].is_owner and !stored[1].is_owner);
}
