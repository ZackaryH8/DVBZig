//! Operator changes to the scan plan: muxes added by hand, targets switched
//! off, and tuners limited to one delivery system.

const std = @import("std");
const c = @import("sqlite.zig");
const Database = @import("Database.zig");
const columnTextDup = @import("Database.zig").columnTextDup;
const bindInt = @import("statement.zig").bindInt;
const bindOptionalInt = @import("statement.zig").bindOptionalInt;
const bindText = @import("statement.zig").bindText;

pub const ManualMultiplex = struct {
    id: u32,
    frequency_hz: u32,
    bandwidth_hz: u32,
    /// "DVB-T" or "DVB-T2".
    delivery_system: []u8,
    plp_id: ?u32,

    pub fn deinit(self: ManualMultiplex, allocator: std.mem.Allocator) void {
        allocator.free(self.delivery_system);
    }
};

pub fn listManualMultiplexes(self: Database) ![]ManualMultiplex {
    const statement = try self.prepare("SELECT id, frequency_hz, bandwidth_hz, delivery_system, plp_id FROM manual_multiplexes ORDER BY frequency_hz, delivery_system;");
    defer _ = c.sqlite3_finalize(statement);
    var result: std.ArrayList(ManualMultiplex) = .empty;
    errdefer {
        for (result.items) |item| item.deinit(self.allocator);
        result.deinit(self.allocator);
    }
    while (true) {
        const status = c.sqlite3_step(statement);
        if (status == c.SQLITE_DONE) break;
        if (status != c.SQLITE_ROW) return error.DatabaseError;
        try result.append(self.allocator, .{
            .id = @intCast(c.sqlite3_column_int(statement, 0)),
            .frequency_hz = @intCast(c.sqlite3_column_int64(statement, 1)),
            .bandwidth_hz = @intCast(c.sqlite3_column_int64(statement, 2)),
            .delivery_system = try columnTextDup(self, statement, 3),
            .plp_id = if (c.sqlite3_column_type(statement, 4) == c.SQLITE_NULL) null else @intCast(c.sqlite3_column_int(statement, 4)),
        });
    }
    return result.toOwnedSlice(self.allocator);
}

/// Returns false when that frequency and system are already listed.
pub fn addManualMultiplex(self: Database, frequency_hz: u32, bandwidth_hz: u32, delivery_system: []const u8, plp_id: ?u32) !bool {
    const statement = try self.prepare("INSERT OR IGNORE INTO manual_multiplexes(frequency_hz, bandwidth_hz, delivery_system, plp_id) VALUES (?, ?, ?, ?);");
    defer _ = c.sqlite3_finalize(statement);
    try bindInt(statement, 1, frequency_hz);
    try bindInt(statement, 2, bandwidth_hz);
    try bindText(statement, 3, delivery_system);
    try bindOptionalInt(statement, 4, plp_id);
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
    return c.sqlite3_changes(self.handle) > 0;
}

pub fn removeManualMultiplex(self: Database, id: u32) !bool {
    const statement = try self.prepare("DELETE FROM manual_multiplexes WHERE id = ?;");
    defer _ = c.sqlite3_finalize(statement);
    try bindInt(statement, 1, id);
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
    return c.sqlite3_changes(self.handle) > 0;
}

pub const ScanTargetKey = struct {
    frequency_hz: u32,
    delivery_system: []u8,

    pub fn deinit(self: ScanTargetKey, allocator: std.mem.Allocator) void {
        allocator.free(self.delivery_system);
    }
};

pub fn listDisabledScanTargets(self: Database) ![]ScanTargetKey {
    const statement = try self.prepare("SELECT frequency_hz, delivery_system FROM disabled_scan_targets ORDER BY frequency_hz;");
    defer _ = c.sqlite3_finalize(statement);
    var result: std.ArrayList(ScanTargetKey) = .empty;
    errdefer {
        for (result.items) |item| item.deinit(self.allocator);
        result.deinit(self.allocator);
    }
    while (true) {
        const status = c.sqlite3_step(statement);
        if (status == c.SQLITE_DONE) break;
        if (status != c.SQLITE_ROW) return error.DatabaseError;
        try result.append(self.allocator, .{
            .frequency_hz = @intCast(c.sqlite3_column_int64(statement, 0)),
            .delivery_system = try columnTextDup(self, statement, 1),
        });
    }
    return result.toOwnedSlice(self.allocator);
}

pub fn setScanTargetDisabled(self: Database, frequency_hz: u32, delivery_system: []const u8, disabled: bool) !void {
    const statement = try self.prepare(if (disabled)
        "INSERT OR IGNORE INTO disabled_scan_targets(frequency_hz, delivery_system) VALUES (?, ?);"
    else
        "DELETE FROM disabled_scan_targets WHERE frequency_hz = ? AND delivery_system = ?;");
    defer _ = c.sqlite3_finalize(statement);
    try bindInt(statement, 1, frequency_hz);
    try bindText(statement, 2, delivery_system);
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
}

pub const TunerSystems = struct {
    tuner_key: []u8,
    systems: []u8,

    pub fn deinit(self: TunerSystems, allocator: std.mem.Allocator) void {
        allocator.free(self.tuner_key);
        allocator.free(self.systems);
    }
};

pub fn listTunerSystems(self: Database) ![]TunerSystems {
    const statement = try self.prepare("SELECT tuner_key, systems FROM tuner_systems ORDER BY tuner_key;");
    defer _ = c.sqlite3_finalize(statement);
    var result: std.ArrayList(TunerSystems) = .empty;
    errdefer {
        for (result.items) |item| item.deinit(self.allocator);
        result.deinit(self.allocator);
    }
    while (true) {
        const status = c.sqlite3_step(statement);
        if (status == c.SQLITE_DONE) break;
        if (status != c.SQLITE_ROW) return error.DatabaseError;
        try result.append(self.allocator, .{ .tuner_key = try columnTextDup(self, statement, 0), .systems = try columnTextDup(self, statement, 1) });
    }
    return result.toOwnedSlice(self.allocator);
}

/// A null value removes the restriction.
pub fn setTunerSystems(self: Database, tuner_key: []const u8, systems: ?[]const u8) !void {
    const statement = try self.prepare(if (systems == null)
        "DELETE FROM tuner_systems WHERE tuner_key = ?;"
    else
        "INSERT INTO tuner_systems(tuner_key, systems) VALUES (?, ?) ON CONFLICT(tuner_key) DO UPDATE SET systems = excluded.systems;");
    defer _ = c.sqlite3_finalize(statement);
    try bindText(statement, 1, tuner_key);
    if (systems) |value| try bindText(statement, 2, value);
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
}

test "manual muxes, disabled targets and tuner systems round-trip" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const db = try Database.init(std.testing.allocator, std.testing.io, path_buffer[0..path_len]);
    defer db.deinit();
    try std.testing.expect(try addManualMultiplex(db, 562_000_000, 8_000_000, "DVB-T", null));
    try std.testing.expect(!try addManualMultiplex(db, 562_000_000, 8_000_000, "DVB-T", null));
    const manual = try listManualMultiplexes(db);
    defer {
        for (manual) |item| item.deinit(std.testing.allocator);
        std.testing.allocator.free(manual);
    }
    try std.testing.expectEqual(@as(usize, 1), manual.len);
    try std.testing.expectEqual(@as(u32, 562_000_000), manual[0].frequency_hz);

    try setScanTargetDisabled(db, 482_000_000, "DVB-T", true);
    try setScanTargetDisabled(db, 482_000_000, "DVB-T", true);
    const disabled = try listDisabledScanTargets(db);
    defer {
        for (disabled) |item| item.deinit(std.testing.allocator);
        std.testing.allocator.free(disabled);
    }
    try std.testing.expectEqual(@as(usize, 1), disabled.len);

    try setTunerSystems(db, "usb:1", "DVB-T2");
    try setTunerSystems(db, "usb:1", null);
    const systems = try listTunerSystems(db);
    defer std.testing.allocator.free(systems);
    try std.testing.expectEqual(@as(usize, 0), systems.len);
    try std.testing.expect(try removeManualMultiplex(db, manual[0].id));
}
