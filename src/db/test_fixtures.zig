//! Shared helpers for the database tests.

const std = @import("std");
const psi = @import("../psi.zig");
const c = @import("sqlite.zig");
const Database = @import("Database.zig");
const bindText = @import("statement.zig").bindText;

fn testTimestamp(value: []const u8) psi.TimestampText {
    var text = psi.TimestampText{};
    @memcpy(text.bytes[0..value.len], value);
    text.len = @intCast(value.len);
    return text;
}

/// Both retention bounds are relative to the clock, so the fixtures have to be
/// too. Asking SQLite keeps the test's idea of "now" identical to the query's.
pub fn testEvent(database: Database, event_id: u16, starts: []const u8, ends: []const u8) !psi.EitEvent {
    return .{
        .original_network_id = 9018,
        .transport_stream_id = 4175,
        .service_id = 4287,
        .event_id = event_id,
        .table_id = 0x4e,
        .version = 0,
        .running_status = 4,
        .start_at = try testRelativeTimestamp(database, starts),
        .end_at = try testRelativeTimestamp(database, ends),
    };
}

fn testRelativeTimestamp(database: Database, modifier: []const u8) !psi.TimestampText {
    const statement = try database.prepare("SELECT strftime('%Y-%m-%dT%H:%M:%SZ', 'now', ?);");
    defer _ = c.sqlite3_finalize(statement);
    try bindText(statement, 1, modifier);
    if (c.sqlite3_step(statement) != c.SQLITE_ROW) return error.DatabaseError;
    return testTimestamp(std.mem.span(c.sqlite3_column_text(statement, 0) orelse return error.DatabaseError));
}

pub fn testGuideDatabase(path: []const u8) !Database {
    const database = try Database.init(std.testing.allocator, std.testing.io, path);
    errdefer database.deinit();
    var services = [_]psi.Service{.{ .service_id = 4287, .pmt_pid = 4288, .logical_channel_number = 101 }};
    _ = try database.upsertDiscoveredServices(
        .{ .frequency_hz = 482_000_000, .bandwidth_hz = 8_000_000, .delivery_system = "DVB-T" },
        .{ .original_network_id = 9018, .transport_stream_id = 4175, .services = &services },
    );
    return database;
}

/// A settings write with everything but the field under test left at its
/// default, so a test says only what it is actually about.
pub fn testSettings(instance_name: []const u8, retention_hours: u16) Database.AppSettingsUpdate {
    return .{
        .instance_name = instance_name,
        .default_postcode = "SW1A 1AA",
        .guide_window_hours = 8,
        .dashboard_history_hours = 24,
        .epg_retention_hours = retention_hours,
        .epg_refresh_mode = .off,
        .epg_refresh_hour = 3,
        .epg_refresh_minute = 30,
        .epg_refresh_interval_hours = 12,
        .transmitter_site_one_key = null,
        .transmitter_site_two_key = null,
    };
}

pub fn testService(service_id: u16, lcn: ?u16, name: []const u8) psi.Service {
    var service = psi.Service{ .service_id = service_id, .pmt_pid = service_id + 1, .service_type = 1, .logical_channel_number = lcn };
    @memcpy(service.name.bytes[0..name.len], name);
    service.name.len = @intCast(name.len);
    return service;
}
