//! Instance-wide settings and the EPG refresh schedule.

const std = @import("std");
const hdhomerun = @import("../hdhomerun.zig");
const c = @import("sqlite.zig");
const Database = @import("Database.zig");
const columnTextDup = @import("Database.zig").columnTextDup;
const bindInt = @import("statement.zig").bindInt;
const bindOptionalText = @import("statement.zig").bindOptionalText;
const bindText = @import("statement.zig").bindText;
const testSettings = @import("test_fixtures.zig").testSettings;

/// How unattended EIT collection is timed. `daily` is a local wall-clock time
/// so "the early hours" stays the early hours across a British Summer Time
/// change; `interval` counts from the moment the previous run started.
pub const EpgRefreshMode = enum {
    off,
    daily,
    interval,

    pub fn parse(value: []const u8) ?EpgRefreshMode {
        return std.meta.stringToEnum(EpgRefreshMode, value);
    }
};

pub const AppSettings = struct {
    instance_name: []u8,
    default_postcode: []u8,
    guide_window_hours: u8,
    dashboard_history_hours: u8,
    epg_retention_hours: u16,
    epg_refresh_mode: EpgRefreshMode,
    epg_refresh_hour: u8,
    epg_refresh_minute: u8,
    epg_refresh_interval_hours: u16,
    transmitter_site_one_key: ?[]u8,
    transmitter_site_two_key: ?[]u8,
    updated_at: []u8,

    pub fn deinit(self: AppSettings, allocator: std.mem.Allocator) void {
        allocator.free(self.instance_name);
        allocator.free(self.default_postcode);
        if (self.transmitter_site_one_key) |value| allocator.free(value);
        if (self.transmitter_site_two_key) |value| allocator.free(value);
        allocator.free(self.updated_at);
    }
};

pub fn appSettings(self: Database) !AppSettings {
    const statement = try self.prepare("SELECT instance_name, default_postcode, guide_window_hours, dashboard_history_hours, transmitter_site_one_key, transmitter_site_two_key, updated_at, epg_retention_hours, epg_refresh_mode, epg_refresh_hour, epg_refresh_minute, epg_refresh_interval_hours FROM app_settings WHERE id = 1;");
    defer _ = c.sqlite3_finalize(statement);
    if (c.sqlite3_step(statement) != c.SQLITE_ROW) return error.DatabaseError;
    const mode_text = std.mem.span(c.sqlite3_column_text(statement, 8) orelse "off");
    return .{
        .instance_name = try columnTextDup(self, statement, 0),
        .default_postcode = try columnTextDup(self, statement, 1),
        .guide_window_hours = @intCast(c.sqlite3_column_int(statement, 2)),
        .dashboard_history_hours = @intCast(c.sqlite3_column_int(statement, 3)),
        .transmitter_site_one_key = if (c.sqlite3_column_type(statement, 4) == c.SQLITE_NULL) null else try columnTextDup(self, statement, 4),
        .transmitter_site_two_key = if (c.sqlite3_column_type(statement, 5) == c.SQLITE_NULL) null else try columnTextDup(self, statement, 5),
        .updated_at = try columnTextDup(self, statement, 6),
        .epg_retention_hours = @intCast(c.sqlite3_column_int(statement, 7)),
        .epg_refresh_mode = EpgRefreshMode.parse(mode_text) orelse .off,
        .epg_refresh_hour = @intCast(c.sqlite3_column_int(statement, 9)),
        .epg_refresh_minute = @intCast(c.sqlite3_column_int(statement, 10)),
        .epg_refresh_interval_hours = @intCast(c.sqlite3_column_int(statement, 11)),
    };
}

/// Everything an operator can change about this installation, written in one
/// statement. Passed as a struct because a positional list this long is
/// where two same-typed hour settings quietly swap places.
pub const AppSettingsUpdate = struct {
    instance_name: []const u8,
    default_postcode: []const u8,
    guide_window_hours: u8,
    dashboard_history_hours: u8,
    epg_retention_hours: u16,
    epg_refresh_mode: EpgRefreshMode,
    epg_refresh_hour: u8,
    epg_refresh_minute: u8,
    epg_refresh_interval_hours: u16,
    transmitter_site_one_key: ?[]const u8,
    transmitter_site_two_key: ?[]const u8,
};

pub fn updateAppSettings(self: Database, update: AppSettingsUpdate) !void {
    const statement = try self.prepare("UPDATE app_settings SET instance_name = ?, default_postcode = ?, guide_window_hours = ?, dashboard_history_hours = ?, epg_retention_hours = ?, epg_refresh_mode = ?, epg_refresh_hour = ?, epg_refresh_minute = ?, epg_refresh_interval_hours = ?, transmitter_site_one_key = ?, transmitter_site_two_key = ?, updated_at = CURRENT_TIMESTAMP WHERE id = 1;");
    defer _ = c.sqlite3_finalize(statement);
    try bindText(statement, 1, update.instance_name);
    try bindText(statement, 2, update.default_postcode);
    try bindInt(statement, 3, update.guide_window_hours);
    try bindInt(statement, 4, update.dashboard_history_hours);
    try bindInt(statement, 5, update.epg_retention_hours);
    try bindText(statement, 6, @tagName(update.epg_refresh_mode));
    try bindInt(statement, 7, update.epg_refresh_hour);
    try bindInt(statement, 8, update.epg_refresh_minute);
    try bindInt(statement, 9, update.epg_refresh_interval_hours);
    try bindOptionalText(statement, 10, update.transmitter_site_one_key);
    try bindOptionalText(statement, 11, update.transmitter_site_two_key);
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
}

/// The name a fresh deployment starts with, taken from
/// `DVBZIG_INSTANCE_NAME`. The stored setting is the live one — it is what
/// the UI edits and what `/discover.json` publishes — so this only fills in
/// a name that has never been chosen, identified by the row still holding
/// the schema default. Applying it unconditionally would silently undo a
/// rename on every restart, which is why the environment seeds rather than
/// overrides. Returns true when it wrote.
pub fn seedInstanceName(self: Database, instance_name: []const u8) !bool {
    if (instance_name.len == 0 or instance_name.len > 80) return false;
    const statement = try self.prepare("UPDATE app_settings SET instance_name = ? WHERE id = 1 AND instance_name = 'DVBZig';");
    defer _ = c.sqlite3_finalize(statement);
    try bindText(statement, 1, instance_name);
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
    return c.sqlite3_changes(self.handle) > 0;
}

/// Null when the environment decides.
pub fn tunerLingerSeconds(self: Database) !?u32 {
    const statement = try self.prepare("SELECT tuner_linger_seconds FROM app_settings WHERE id = 1;");
    defer _ = c.sqlite3_finalize(statement);
    if (c.sqlite3_step(statement) != c.SQLITE_ROW) return error.DatabaseError;
    if (c.sqlite3_column_type(statement, 0) == c.SQLITE_NULL) return null;
    return @intCast(std.math.clamp(c.sqlite3_column_int(statement, 0), 0, 3600));
}

pub fn setTunerLingerSeconds(self: Database, seconds: ?u32) !void {
    const statement = try self.prepare("UPDATE app_settings SET tuner_linger_seconds = ? WHERE id = 1;");
    defer _ = c.sqlite3_finalize(statement);
    if (seconds) |value| {
        if (c.sqlite3_bind_int(statement, 1, @intCast(value)) != c.SQLITE_OK) return error.DatabaseError;
    }
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
}

pub fn updateTransmitterSites(self: Database, transmitter_site_one_key: ?[]const u8, transmitter_site_two_key: ?[]const u8) !void {
    const statement = try self.prepare("UPDATE app_settings SET transmitter_site_one_key = ?, transmitter_site_two_key = ?, updated_at = CURRENT_TIMESTAMP WHERE id = 1;");
    defer _ = c.sqlite3_finalize(statement);
    try bindOptionalText(statement, 1, transmitter_site_one_key);
    try bindOptionalText(statement, 2, transmitter_site_two_key);
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
}

pub const EpgRefreshSchedule = struct {
    mode: EpgRefreshMode,
    hour: u8,
    minute: u8,
    interval_hours: u16,
    /// True when the configured moment has passed and no run has covered
    /// it yet. Only the scheduler consults this; a manual refresh ignores
    /// the schedule entirely.
    due: bool,
    /// UTC 'YYYY-MM-DD HH:MM:SS', or empty when a grab has never started.
    last_refresh_at: []u8,
    /// The same shape, or empty when unattended collection is off.
    next_refresh_at: []u8,

    pub fn deinit(self: EpgRefreshSchedule, allocator: std.mem.Allocator) void {
        allocator.free(self.last_refresh_at);
        allocator.free(self.next_refresh_at);
    }
};

/// Whether a scheduled grab is owed, and when the next one falls due.
///
/// The arithmetic is left to SQLite rather than done in Zig: `daily` is a
/// local wall-clock time, and SQLite already knows this host's offset,
/// including the day a British Summer Time change makes 23 or 25 hours
/// long. `next_refresh_at` is converted back to UTC so every timestamp
/// this API publishes means the same thing.
pub fn epgRefreshSchedule(self: Database) !EpgRefreshSchedule {
    const local_target = "(date('now','localtime') || ' ' || printf('%02d:%02d:00', epg_refresh_hour, epg_refresh_minute))";
    const statement = try self.prepare("SELECT epg_refresh_mode, epg_refresh_hour, epg_refresh_minute, epg_refresh_interval_hours, " ++
        "COALESCE(epg_last_refresh_at, ''), " ++
        "CASE epg_refresh_mode " ++
        "WHEN 'interval' THEN (epg_last_refresh_at IS NULL OR datetime(epg_last_refresh_at, '+' || epg_refresh_interval_hours || ' hours') <= datetime('now')) " ++
        "WHEN 'daily' THEN (datetime('now','localtime') >= " ++ local_target ++ " AND (epg_last_refresh_at IS NULL OR datetime(epg_last_refresh_at,'localtime') < " ++ local_target ++ ")) " ++
        "ELSE 0 END, " ++
        "CASE epg_refresh_mode " ++
        "WHEN 'interval' THEN strftime('%Y-%m-%d %H:%M:%S', COALESCE(epg_last_refresh_at, datetime('now', '-' || epg_refresh_interval_hours || ' hours')), '+' || epg_refresh_interval_hours || ' hours') " ++
        "WHEN 'daily' THEN strftime('%Y-%m-%d %H:%M:%S', CASE WHEN datetime('now','localtime') < " ++ local_target ++ " THEN " ++ local_target ++ " ELSE datetime(" ++ local_target ++ ", '+1 day') END, 'utc') " ++
        "ELSE '' END " ++
        "FROM app_settings WHERE id = 1;");
    defer _ = c.sqlite3_finalize(statement);
    if (c.sqlite3_step(statement) != c.SQLITE_ROW) return error.DatabaseError;
    const mode_text = std.mem.span(c.sqlite3_column_text(statement, 0) orelse "off");
    const last_refresh_at = try columnTextDup(self, statement, 4);
    errdefer self.allocator.free(last_refresh_at);
    return .{
        .mode = EpgRefreshMode.parse(mode_text) orelse .off,
        .hour = @intCast(c.sqlite3_column_int(statement, 1)),
        .minute = @intCast(c.sqlite3_column_int(statement, 2)),
        .interval_hours = @intCast(c.sqlite3_column_int(statement, 3)),
        .last_refresh_at = last_refresh_at,
        .due = c.sqlite3_column_int(statement, 5) != 0,
        .next_refresh_at = try columnTextDup(self, statement, 6),
    };
}

/// Claim the current slot before a grab begins. Recording the start rather
/// than the finish keeps a run that fails, or one the operator cancels,
/// from being retried on the very next scheduler tick. `updated_at` is
/// deliberately left alone: this is not an operator edit.
pub fn markEpgRefreshStarted(self: Database) !void {
    try self.exec("UPDATE app_settings SET epg_last_refresh_at = CURRENT_TIMESTAMP WHERE id = 1;");
}

/// Surface a failed grab on the source itself, where the Guide page already
/// reads status from. A later successful ingest clears it.
pub fn recordEpgRefreshError(self: Database, message: []const u8) !void {
    const statement = try self.prepare("UPDATE epg_sources SET last_refresh_at = CURRENT_TIMESTAMP, last_error = ? WHERE id = 'broadcast-eit';");
    defer _ = c.sqlite3_finalize(statement);
    try bindText(statement, 1, message);
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
}

/// The device id a client remembers this tuner by. It must survive restarts
/// or Plex re-adopts the device as a new DVR, so it is generated once and
/// persisted. `seed` supplies entropy only on first call.
pub fn hdhomerunDeviceId(self: Database, seed: u32) !u32 {
    {
        const statement = try self.prepare("SELECT hdhomerun_device_id FROM app_settings WHERE id = 1;");
        defer _ = c.sqlite3_finalize(statement);
        if (c.sqlite3_step(statement) == c.SQLITE_ROW and c.sqlite3_column_type(statement, 0) != c.SQLITE_NULL) {
            return @bitCast(c.sqlite3_column_int(statement, 0));
        }
    }
    const device_id = hdhomerun.deviceIdFromSeed(seed);
    const statement = try self.prepare("UPDATE app_settings SET hdhomerun_device_id = ? WHERE id = 1;");
    defer _ = c.sqlite3_finalize(statement);
    if (c.sqlite3_bind_int(statement, 1, @bitCast(device_id)) != c.SQLITE_OK) return error.DatabaseError;
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
    return device_id;
}

test "the environment names a new instance but never renames a configured one" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const database = try Database.init(std.testing.allocator, std.testing.io, path_buffer[0..path_len]);
    defer database.deinit();

    // A fresh database still holds the schema default, so the seed applies.
    try std.testing.expect(try database.seedInstanceName("Loft tuner"));
    {
        const settings = try database.appSettings();
        defer settings.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("Loft tuner", settings.instance_name);
    }

    // A restart must not re-seed over the name that is now stored.
    try std.testing.expect(!try database.seedInstanceName("Something else"));
    {
        const settings = try database.appSettings();
        defer settings.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("Loft tuner", settings.instance_name);
    }

    // Nor may it overwrite a name the operator set in the UI.
    try database.updateAppSettings(testSettings("Front room", 24));
    try std.testing.expect(!try database.seedInstanceName("Something else"));
    const settings = try database.appSettings();
    defer settings.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("Front room", settings.instance_name);
}

test "unattended collection is off until an operator asks for it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const database = try Database.init(std.testing.allocator, std.testing.io, path_buffer[0..path_len]);
    defer database.deinit();

    const schedule = try database.epgRefreshSchedule();
    defer schedule.deinit(std.testing.allocator);
    try std.testing.expectEqual(EpgRefreshMode.off, schedule.mode);
    try std.testing.expect(!schedule.due);
    // Nothing is owed and nothing is coming, so there is no next time to show.
    try std.testing.expectEqualStrings("", schedule.next_refresh_at);
    try std.testing.expectEqualStrings("", schedule.last_refresh_at);
}

test "an interval grab falls due, and starting one settles it for that interval" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const database = try Database.init(std.testing.allocator, std.testing.io, path_buffer[0..path_len]);
    defer database.deinit();

    var update = testSettings("DVBZig", 24);
    update.epg_refresh_mode = .interval;
    update.epg_refresh_interval_hours = 6;
    try database.updateAppSettings(update);

    // An installation that has never collected is owed one immediately.
    {
        const schedule = try database.epgRefreshSchedule();
        defer schedule.deinit(std.testing.allocator);
        try std.testing.expectEqual(EpgRefreshMode.interval, schedule.mode);
        try std.testing.expect(schedule.due);
        try std.testing.expectEqualStrings("", schedule.last_refresh_at);
    }

    // Starting one claims the slot, whatever the run goes on to collect.
    try database.markEpgRefreshStarted();
    const schedule = try database.epgRefreshSchedule();
    defer schedule.deinit(std.testing.allocator);
    try std.testing.expect(!schedule.due);
    try std.testing.expect(schedule.last_refresh_at.len > 0);
    // The next one is due six hours after the run that just started, so it has
    // to be dated later than that run.
    try std.testing.expect(std.mem.order(u8, schedule.last_refresh_at, schedule.next_refresh_at) == .lt);
}

test "a daily grab is owed once its time has passed, and not again that day" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const database = try Database.init(std.testing.allocator, std.testing.io, path_buffer[0..path_len]);
    defer database.deinit();

    // Midnight local time has always passed by the time a test runs today.
    var update = testSettings("DVBZig", 24);
    update.epg_refresh_mode = .daily;
    update.epg_refresh_hour = 0;
    update.epg_refresh_minute = 0;
    try database.updateAppSettings(update);
    {
        const schedule = try database.epgRefreshSchedule();
        defer schedule.deinit(std.testing.allocator);
        try std.testing.expect(schedule.due);
    }

    // Having collected since today's time, the next one belongs to tomorrow.
    try database.markEpgRefreshStarted();
    const schedule = try database.epgRefreshSchedule();
    defer schedule.deinit(std.testing.allocator);
    try std.testing.expect(!schedule.due);
    try std.testing.expect(std.mem.order(u8, schedule.last_refresh_at, schedule.next_refresh_at) == .lt);
}
