//! Schema upgrades for databases created by older builds.

const std = @import("std");
const c = @import("sqlite.zig");
const Database = @import("Database.zig");
const bindInt = @import("statement.zig").bindInt;

const Migration = struct {
    version: u32,
    apply: *const fn (Database) anyerror!void,
};

/// Ordered, recorded schema changes. Each runs once, inside a transaction,
/// and is recorded in `schema_migrations` so it is never repeated. The
/// older `...IfNeeded` helpers above predate this list and stay idempotent
/// on every start; new changes belong here.
///
/// Numbering starts at 100. Builds before this list recorded versions 1-5
/// with no fixed meaning (an installed database carries a version 5 that
/// no current code wrote), so reusing that range would skip a migration
/// on exactly the databases that need it. Every step must still be safe
/// to run against a schema that already has its change.
const migrations = [_]Migration{
    .{ .version = 100, .apply = addChannelLifecycleColumns },
    .{ .version = 101, .apply = addDefaultPlaylistColumn },
    .{ .version = 102, .apply = addCridColumns },
    .{ .version = 103, .apply = addChannelDisplayNameColumn },
    .{ .version = 104, .apply = addTunerLingerColumn },
    .{ .version = 105, .apply = dropEpgSeenIndex },
};

/// Nothing queries programmes by when they were last seen, and an EIT
/// refresh no longer rewrites unchanged rows to bump that time, so the index
/// was only ever extra writes.
pub fn dropEpgSeenIndex(self: Database) !void {
    try self.exec("DROP INDEX IF EXISTS epg_programmes_source_seen;");
}

pub fn runMigrations(self: Database) !void {
    for (migrations) |migration| {
        {
            const statement = try self.prepare("SELECT 1 FROM schema_migrations WHERE version = ?;");
            defer _ = c.sqlite3_finalize(statement);
            try bindInt(statement, 1, migration.version);
            if (c.sqlite3_step(statement) == c.SQLITE_ROW) continue;
        }
        try self.exec("BEGIN IMMEDIATE;");
        errdefer self.exec("ROLLBACK;") catch {};
        try migration.apply(self);
        const record = try self.prepare("INSERT INTO schema_migrations(version) VALUES (?);");
        defer _ = c.sqlite3_finalize(record);
        try bindInt(record, 1, migration.version);
        if (c.sqlite3_step(record) != c.SQLITE_DONE) return error.DatabaseError;
        try self.exec("COMMIT;");
    }
}

pub fn addChannelLifecycleColumns(self: Database) !void {
    var present: [3]bool = @splat(false);
    const columns = [_][]const u8{ "is_stale", "broadcast_visible", "is_hidden" };
    {
        const statement = try self.prepare("PRAGMA table_info(channels);");
        defer _ = c.sqlite3_finalize(statement);
        while (c.sqlite3_step(statement) == c.SQLITE_ROW) {
            const name = std.mem.span(c.sqlite3_column_text(statement, 1) orelse return error.DatabaseError);
            for (columns, 0..) |column, index| {
                if (std.mem.eql(u8, name, column)) present[index] = true;
            }
        }
    }
    if (!present[0]) try self.exec("ALTER TABLE channels ADD COLUMN is_stale INTEGER NOT NULL DEFAULT 0;");
    if (!present[1]) try self.exec("ALTER TABLE channels ADD COLUMN broadcast_visible INTEGER NOT NULL DEFAULT 1;");
    if (!present[2]) try self.exec("ALTER TABLE channels ADD COLUMN is_hidden INTEGER NOT NULL DEFAULT 0;");
}

pub fn addDefaultPlaylistColumn(self: Database) !void {
    {
        const statement = try self.prepare("PRAGMA table_info(app_settings);");
        defer _ = c.sqlite3_finalize(statement);
        while (c.sqlite3_step(statement) == c.SQLITE_ROW) {
            const name = std.mem.span(c.sqlite3_column_text(statement, 1) orelse return error.DatabaseError);
            if (std.mem.eql(u8, name, "default_playlist_id")) return;
        }
    }
    try self.exec("ALTER TABLE app_settings ADD COLUMN default_playlist_id INTEGER REFERENCES playlists(id) ON DELETE SET NULL;");
}

fn hasColumn(self: Database, comptime table: []const u8, wanted: []const u8) !bool {
    const statement = try self.prepare("PRAGMA table_info(" ++ table ++ ");");
    defer _ = c.sqlite3_finalize(statement);
    while (c.sqlite3_step(statement) == c.SQLITE_ROW) {
        const name = std.mem.span(c.sqlite3_column_text(statement, 1) orelse return error.DatabaseError);
        if (std.mem.eql(u8, name, wanted)) return true;
    }
    return false;
}

/// TV-Anytime CRIDs: the channel's default authority and each programme's
/// episode and series identifiers, so a client can find other showings of a
/// programme and every episode of a series.
pub fn addCridColumns(self: Database) !void {
    if (!try hasColumn(self, "channels", "default_authority")) try self.exec("ALTER TABLE channels ADD COLUMN default_authority TEXT;");
    if (!try hasColumn(self, "epg_programmes", "programme_crid")) try self.exec("ALTER TABLE epg_programmes ADD COLUMN programme_crid TEXT;");
    if (!try hasColumn(self, "epg_programmes", "series_crid")) try self.exec("ALTER TABLE epg_programmes ADD COLUMN series_crid TEXT;");
    try self.exec("CREATE INDEX IF NOT EXISTS epg_programmes_programme_crid ON epg_programmes(programme_crid, start_at) WHERE programme_crid IS NOT NULL;");
    try self.exec("CREATE INDEX IF NOT EXISTS epg_programmes_series_crid ON epg_programmes(series_crid, start_at) WHERE series_crid IS NOT NULL;");
}

/// The operator's name for a service. `channel_alternates` needs no step: the
/// schema creates it with `IF NOT EXISTS` on every start.
pub fn addChannelDisplayNameColumn(self: Database) !void {
    if (!try hasColumn(self, "channels", "display_name")) try self.exec("ALTER TABLE channels ADD COLUMN display_name TEXT;");
}

/// How long a multiplex stays tuned after its last viewer. NULL follows
/// DVBZIG_TUNER_LINGER_SECONDS.
pub fn addTunerLingerColumn(self: Database) !void {
    if (!try hasColumn(self, "app_settings", "tuner_linger_seconds")) try self.exec("ALTER TABLE app_settings ADD COLUMN tuner_linger_seconds INTEGER;");
}

/// Key pins by physical tuner. Existing ones know only an adapter number, so
/// they get a key saying that until `adoptTunerPins` sees what is there.
pub fn addTunerPinKeyIfNeeded(self: Database) !void {
    if (try hasTunerPinColumn(self, "tuner_key")) return;
    try self.exec("BEGIN IMMEDIATE;");
    errdefer self.exec("ROLLBACK;") catch {};
    try self.exec("ALTER TABLE tuner_pins RENAME TO tuner_pins_by_number;");
    try self.exec(
        "CREATE TABLE tuner_pins (tuner_key TEXT PRIMARY KEY, adapter_index INTEGER NOT NULL, " ++
            "frontend_index INTEGER NOT NULL DEFAULT 0, multiplex_id TEXT NOT NULL REFERENCES multiplexes(id), " ++
            "pre_tune INTEGER NOT NULL DEFAULT 1, created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP, UNIQUE(multiplex_id));",
    );
    try self.exec(
        "INSERT INTO tuner_pins(tuner_key, adapter_index, frontend_index, multiplex_id, pre_tune, created_at) " ++
            "SELECT 'adapter' || adapter_index || '/frontend' || frontend_index, adapter_index, frontend_index, multiplex_id, pre_tune, created_at FROM tuner_pins_by_number;",
    );
    try self.exec("DROP TABLE tuner_pins_by_number;");
    try self.exec("COMMIT;");
}

pub fn addTunerPinPreTuneColumnIfNeeded(self: Database) !void {
    const statement = try self.prepare("PRAGMA table_info(tuner_pins);");
    defer _ = c.sqlite3_finalize(statement);
    while (c.sqlite3_step(statement) == c.SQLITE_ROW) {
        const name = std.mem.span(c.sqlite3_column_text(statement, 1) orelse return error.DatabaseError);
        if (std.mem.eql(u8, name, "pre_tune")) return;
    }
    try self.exec("ALTER TABLE tuner_pins ADD COLUMN pre_tune INTEGER NOT NULL DEFAULT 1;");
}

/// Upgrade the original adapter-only pin table without losing an existing
/// operator's warm-MUX intent. SQLite cannot alter a primary key in place,
/// so copy through a short transaction and map every legacy row to
/// frontend 0, which is exactly what the previous runtime used. Broken
/// legacy rows that pin the same MUX more than once keep the lowest tuner
/// index; the choice and the table replacement are both transactional.
pub fn migrateTunerPinsToFrontendIdentityIfNeeded(self: Database) !void {
    if (!(try hasTunerPinColumn(self, "tuner_index"))) return;
    const has_pre_tune = try hasTunerPinColumn(self, "pre_tune");
    const has_created_at = try hasTunerPinColumn(self, "created_at");
    try self.exec("BEGIN IMMEDIATE;");
    errdefer self.exec("ROLLBACK;") catch {};
    try self.exec(
        "CREATE TABLE tuner_pins_frontend_migration (" ++
            "adapter_index INTEGER NOT NULL, " ++
            "frontend_index INTEGER NOT NULL DEFAULT 0, " ++
            "multiplex_id TEXT NOT NULL REFERENCES multiplexes(id), " ++
            "pre_tune INTEGER NOT NULL DEFAULT 1, " ++
            "created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP, " ++
            "PRIMARY KEY(adapter_index, frontend_index), " ++
            "UNIQUE(multiplex_id));",
    );
    const pre_tune_expression: []const u8 = if (has_pre_tune) "source.pre_tune" else "1";
    const created_at_expression: []const u8 = if (has_created_at) "source.created_at" else "CURRENT_TIMESTAMP";
    const copy_sql = try std.fmt.allocPrint(
        self.allocator,
        "INSERT INTO tuner_pins_frontend_migration(adapter_index, frontend_index, multiplex_id, pre_tune, created_at) " ++
            "SELECT source.tuner_index, 0, source.multiplex_id, {s}, {s} " ++
            "FROM tuner_pins AS source " ++
            "WHERE source.tuner_index = (" ++
            "SELECT MIN(candidate.tuner_index) FROM tuner_pins AS candidate " ++
            "WHERE candidate.multiplex_id = source.multiplex_id) " ++
            "ORDER BY source.tuner_index;",
        .{ pre_tune_expression, created_at_expression },
    );
    defer self.allocator.free(copy_sql);
    try self.exec(copy_sql);
    try self.exec("DROP TABLE tuner_pins;");
    try self.exec("ALTER TABLE tuner_pins_frontend_migration RENAME TO tuner_pins;");
    try self.exec("COMMIT;");
}

pub fn hasTunerPinColumn(self: Database, wanted: []const u8) !bool {
    const statement = try self.prepare("PRAGMA table_info(tuner_pins);");
    defer _ = c.sqlite3_finalize(statement);
    while (c.sqlite3_step(statement) == c.SQLITE_ROW) {
        const name = std.mem.span(c.sqlite3_column_text(statement, 1) orelse return error.DatabaseError);
        if (std.mem.eql(u8, name, wanted)) return true;
    }
    return false;
}

pub fn addTransmitterSelectionColumnsIfNeeded(self: Database) !void {
    const statement = try self.prepare("PRAGMA table_info(app_settings);");
    defer _ = c.sqlite3_finalize(statement);
    var has_one = false;
    var has_two = false;
    while (c.sqlite3_step(statement) == c.SQLITE_ROW) {
        const name = std.mem.span(c.sqlite3_column_text(statement, 1) orelse return error.DatabaseError);
        has_one = has_one or std.mem.eql(u8, name, "transmitter_site_one_key");
        has_two = has_two or std.mem.eql(u8, name, "transmitter_site_two_key");
    }
    if (!has_one) try self.exec("ALTER TABLE app_settings ADD COLUMN transmitter_site_one_key TEXT;");
    if (!has_two) try self.exec("ALTER TABLE app_settings ADD COLUMN transmitter_site_two_key TEXT;");
}

pub fn addEpgRetentionColumnIfNeeded(self: Database) !void {
    const statement = try self.prepare("PRAGMA table_info(app_settings);");
    defer _ = c.sqlite3_finalize(statement);
    while (c.sqlite3_step(statement) == c.SQLITE_ROW) {
        const name = std.mem.span(c.sqlite3_column_text(statement, 1) orelse return error.DatabaseError);
        if (std.mem.eql(u8, name, "epg_retention_hours")) return;
    }
    // An added column cannot carry the CHECK the schema declares, so the
    // range is enforced by the settings route on the way in.
    try self.exec("ALTER TABLE app_settings ADD COLUMN epg_retention_hours INTEGER NOT NULL DEFAULT 24;");
}

pub fn addEpgScheduleColumnsIfNeeded(self: Database) !void {
    const statement = try self.prepare("PRAGMA table_info(app_settings);");
    defer _ = c.sqlite3_finalize(statement);
    var present: [5]bool = @splat(false);
    const columns = [_][]const u8{ "epg_refresh_mode", "epg_refresh_hour", "epg_refresh_minute", "epg_refresh_interval_hours", "epg_last_refresh_at" };
    while (c.sqlite3_step(statement) == c.SQLITE_ROW) {
        const name = std.mem.span(c.sqlite3_column_text(statement, 1) orelse return error.DatabaseError);
        for (columns, 0..) |column, index| {
            if (std.mem.eql(u8, name, column)) present[index] = true;
        }
    }
    // As with the retention column, an added column cannot carry the CHECK
    // the schema declares; the settings route enforces the same ranges.
    if (!present[0]) try self.exec("ALTER TABLE app_settings ADD COLUMN epg_refresh_mode TEXT NOT NULL DEFAULT 'off';");
    if (!present[1]) try self.exec("ALTER TABLE app_settings ADD COLUMN epg_refresh_hour INTEGER NOT NULL DEFAULT 3;");
    if (!present[2]) try self.exec("ALTER TABLE app_settings ADD COLUMN epg_refresh_minute INTEGER NOT NULL DEFAULT 30;");
    if (!present[3]) try self.exec("ALTER TABLE app_settings ADD COLUMN epg_refresh_interval_hours INTEGER NOT NULL DEFAULT 12;");
    if (!present[4]) try self.exec("ALTER TABLE app_settings ADD COLUMN epg_last_refresh_at TEXT;");
}

pub fn addHdhomerunDeviceIdColumnIfNeeded(self: Database) !void {
    const statement = try self.prepare("PRAGMA table_info(app_settings);");
    defer _ = c.sqlite3_finalize(statement);
    while (c.sqlite3_step(statement) == c.SQLITE_ROW) {
        const name = std.mem.span(c.sqlite3_column_text(statement, 1) orelse return error.DatabaseError);
        if (std.mem.eql(u8, name, "hdhomerun_device_id")) return;
    }
    try self.exec("ALTER TABLE app_settings ADD COLUMN hdhomerun_device_id INTEGER;");
}

pub fn addMultiplexTransmitterSiteColumnIfNeeded(self: Database) !void {
    const statement = try self.prepare("PRAGMA table_info(multiplexes);");
    defer _ = c.sqlite3_finalize(statement);
    while (c.sqlite3_step(statement) == c.SQLITE_ROW) {
        const name = std.mem.span(c.sqlite3_column_text(statement, 1) orelse return error.DatabaseError);
        if (std.mem.eql(u8, name, "transmitter_site")) return;
    }
    try self.exec("ALTER TABLE multiplexes ADD COLUMN transmitter_site TEXT;");
}

/// Current frontend-keyed tables should be protected by a `UNIQUE`
/// constraint. This only repairs malformed current tables; legacy tables
/// are intentionally left to `migrateTunerPinsToFrontendIdentityIfNeeded`
/// so their de-duplication and replacement remain one atomic operation.
pub fn removeDuplicateFrontendTunerPinsIfNeeded(self: Database) !void {
    {
        const table = try self.prepare("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'tuner_pins';");
        defer _ = c.sqlite3_finalize(table);
        if (c.sqlite3_step(table) != c.SQLITE_ROW) return;
    }
    if (try hasTunerPinColumn(self, "tuner_index")) return;
    {
        const duplicates = try self.prepare("SELECT 1 FROM tuner_pins GROUP BY multiplex_id HAVING COUNT(*) > 1 LIMIT 1;");
        defer _ = c.sqlite3_finalize(duplicates);
        if (c.sqlite3_step(duplicates) != c.SQLITE_ROW) return;
    }

    // The current table has a composite primary key. `rowid` is only used
    // as a deterministic tie-breaker for a malformed pre-upgrade
    // database; healthy current tables cannot contain this duplicate.
    try self.exec(
        "DELETE FROM tuner_pins WHERE rowid NOT IN " ++
            "(SELECT MIN(rowid) FROM tuner_pins GROUP BY multiplex_id);",
    );
}

test "a database carrying an unrelated old version 5 still gets the channel columns" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    {
        const database = try Database.init(std.testing.allocator, std.testing.io, path_buffer[0..path_len]);
        defer database.deinit();
        // Recreate the shape of an installed pre-migration database: an old
        // build's version 5 row, and a channels table without the columns.
        try database.exec("DELETE FROM schema_migrations WHERE version >= 100;");
        try database.exec("INSERT OR IGNORE INTO schema_migrations(version) VALUES (5);");
        try database.exec("ALTER TABLE channels DROP COLUMN is_stale;");
        try database.exec("ALTER TABLE channels DROP COLUMN broadcast_visible;");
        try database.exec("ALTER TABLE channels DROP COLUMN is_hidden;");
        try database.exec("ALTER TABLE channels DROP COLUMN display_name;");
    }
    const database = try Database.init(std.testing.allocator, std.testing.io, path_buffer[0..path_len]);
    defer database.deinit();
    const channels = try database.listChannels();
    std.testing.allocator.free(channels);
}

test "ordered migrations are recorded and not repeated" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    {
        const database = try Database.init(std.testing.allocator, std.testing.io, path_buffer[0..path_len]);
        database.deinit();
    }
    // A second start must find the migration recorded and leave it alone.
    const database = try Database.init(std.testing.allocator, std.testing.io, path_buffer[0..path_len]);
    defer database.deinit();
    const statement = try database.prepare("SELECT COUNT(*) FROM schema_migrations WHERE version = 100;");
    defer _ = c.sqlite3_finalize(statement);
    try std.testing.expectEqual(@as(c_int, c.SQLITE_ROW), c.sqlite3_step(statement));
    try std.testing.expectEqual(@as(c_int, 1), c.sqlite3_column_int(statement, 0));
}
