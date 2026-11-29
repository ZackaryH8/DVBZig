//! Configuration backup and restore.
//!
//! A backup is one JSON document holding what an operator configured, not
//! what the tuners found: instance settings, the HDHomeRun device id (so Plex
//! keeps recognising the DVR), user accounts, playlists, per-channel
//! hide/region choices and names, and the operator's failover fallbacks.
//! Uploaded logo files are not included: they live in the data directory's
//! `logos/` folder, which is copied separately if wanted. The channel catalogue and the guide are left out; a
//! rescan rebuilds them, and channel ids are the stable DVB triple, so the
//! per-channel parts of a backup still apply after one.
//!
//! The document is built and read by SQLite's JSON functions, so a restore is
//! a handful of set-based statements in one transaction. The schema's CHECK
//! and foreign-key constraints validate the values: a document that breaks
//! any of them rolls back and leaves the configuration as it was.
//!
//! Every top-level section is optional on restore. A section that is absent
//! is left alone; one that is present replaces what is stored.

const std = @import("std");
const c = @import("sqlite.zig");
const Database = @import("Database.zig");
const bindText = @import("statement.zig").bindText;
const resetStatement = @import("statement.zig").resetStatement;

pub const format_name = "dvbzig-backup";
pub const format_version = 1;

/// Restored settings columns. The order is also the export order.
const settings_columns = [_][]const u8{
    "instance_name",            "default_postcode",         "guide_window_hours",
    "dashboard_history_hours",  "epg_retention_hours",      "epg_refresh_mode",
    "epg_refresh_hour",         "epg_refresh_minute",       "epg_refresh_interval_hours",
    "transmitter_site_one_key", "transmitter_site_two_key", "hdhomerun_device_id",
    "default_playlist_id",
};

const playlist_columns = [_][]const u8{
    "id",         "slug",       "name",          "position", "kind",   "numbering",  "number_start",
    "include_sd", "include_hd", "include_radio", "lcn_from", "lcn_to", "match_text",
};

fn jsonObjectArgs(comptime prefix: []const u8, comptime columns: []const []const u8) []const u8 {
    comptime {
        var out: []const u8 = "";
        for (columns, 0..) |column, index| {
            if (index > 0) out = out ++ ", ";
            out = out ++ "'" ++ column ++ "', " ++ prefix ++ column;
        }
        return out;
    }
}

fn columnList(comptime columns: []const []const u8) []const u8 {
    comptime {
        var out: []const u8 = "";
        for (columns, 0..) |column, index| {
            if (index > 0) out = out ++ ", ";
            out = out ++ column;
        }
        return out;
    }
}

fn extractList(comptime source: []const u8, comptime columns: []const []const u8) []const u8 {
    comptime {
        var out: []const u8 = "";
        for (columns, 0..) |column, index| {
            if (index > 0) out = out ++ ", ";
            out = out ++ "json_extract(" ++ source ++ ", '$." ++ column ++ "')";
        }
        return out;
    }
}

/// A key that is missing keeps the stored value; a key that is present,
/// including as `null`, replaces it. Older backups therefore restore cleanly
/// onto newer builds that have grown settings.
fn settingsAssignments() []const u8 {
    comptime {
        var out: []const u8 = "";
        for (settings_columns, 0..) |column, index| {
            if (index > 0) out = out ++ ", ";
            out = out ++ column ++ " = CASE WHEN json_type(?1, '$.settings." ++ column ++ "') IS NULL THEN " ++
                column ++ " ELSE json_extract(?1, '$.settings." ++ column ++ "') END";
        }
        return out;
    }
}

const export_sql =
    "SELECT json_object(" ++
    "'format', '" ++ format_name ++ "', " ++
    "'version', " ++ std.fmt.comptimePrint("{d}", .{format_version}) ++ ", " ++
    "'created_at', strftime('%Y-%m-%dT%H:%M:%SZ', 'now'), " ++
    "'settings', (SELECT json_object(" ++ jsonObjectArgs("", &settings_columns) ++ ") FROM app_settings WHERE id = 1), " ++
    "'users', CASE WHEN ?1 THEN (SELECT json_group_array(json_object(" ++
    "'id', id, 'username', username, 'password_hash', password_hash, 'role', role, " ++
    "'must_change_password', must_change_password, 'created_at', created_at, 'disabled_at', disabled_at)) " ++
    "FROM (SELECT * FROM users ORDER BY username)) ELSE NULL END, " ++
    "'playlists', (SELECT json_group_array(json_object(" ++ jsonObjectArgs("p.", &playlist_columns) ++ ", " ++
    "'channels', (SELECT json_group_array(json_object('channel_id', pc.channel_id, 'position', pc.position, 'number', pc.number)) " ++
    "FROM (SELECT * FROM playlist_channels WHERE playlist_id = p.id ORDER BY position) AS pc))) " ++
    "FROM (SELECT * FROM playlists ORDER BY position, id) AS p), " ++
    // Only channels the operator changed: a default row restores nothing.
    "'channels', (SELECT json_group_array(json_object('id', id, 'is_hidden', is_hidden, 'is_preferred_region', is_preferred_region, 'display_name', display_name)) " ++
    "FROM (SELECT * FROM channels WHERE is_hidden != 0 OR is_preferred_region != 0 OR display_name IS NOT NULL ORDER BY id)), " ++
    "'channel_alternates', (SELECT json_group_array(json_object('channel_id', channel_id, 'alternate_id', alternate_id, 'position', position)) " ++
    "FROM (SELECT * FROM channel_alternates ORDER BY channel_id, position))" ++
    ");";

/// The backup document. `include_users` adds the accounts with their password
/// hashes; the caller owns the result.
pub fn exportBackup(self: Database, allocator: std.mem.Allocator, include_users: bool) ![]u8 {
    const statement = try self.prepare(export_sql);
    defer _ = c.sqlite3_finalize(statement);
    if (c.sqlite3_bind_int(statement, 1, if (include_users) 1 else 0) != c.SQLITE_OK) return error.DatabaseError;
    if (c.sqlite3_step(statement) != c.SQLITE_ROW) return error.DatabaseError;
    const text = c.sqlite3_column_text(statement, 0) orelse return error.DatabaseError;
    const len: usize = @intCast(c.sqlite3_column_bytes(statement, 0));
    return allocator.dupe(u8, text[0..len]);
}

pub const RestoreStats = struct {
    settings: bool = false,
    users: ?u32 = null,
    playlists: ?u32 = null,
    /// Playlist entries naming a channel this catalogue does not have yet.
    /// They are dropped; a scan first, then a restore, keeps them.
    playlist_channels_skipped: u32 = 0,
    channels: ?u32 = null,
    channels_skipped: u32 = 0,
    channel_alternates: ?u32 = null,
    /// Fallbacks naming a service this catalogue does not have yet.
    channel_alternates_skipped: u32 = 0,
};

/// Checks a restored value the schema cannot: a transmitter key, a device id.
/// Called inside the transaction; returning false rolls the restore back.
pub const Validator = struct {
    context: *const anyopaque = undefined,
    transmitterSite: *const fn (context: *const anyopaque, key: []const u8) bool,
    deviceId: *const fn (context: *const anyopaque, id: u32) bool,
};

pub const RestoreError = error{
    /// Not JSON, or not a DVBZig backup of a version this build reads.
    InvalidBackup,
    /// A value broke a schema constraint or failed the validator.
    InvalidValue,
    /// The restored accounts would leave nobody able to administer DVBZig.
    NoAdministrator,
} || error{DatabaseError};

pub fn restoreBackup(self: Database, document: []const u8, validator: Validator) RestoreError!RestoreStats {
    {
        const check = self.prepare(
            "SELECT json_valid(?1) AND json_extract(?1, '$.format') = '" ++ format_name ++ "' " ++
                "AND json_extract(?1, '$.version') BETWEEN 1 AND " ++ std.fmt.comptimePrint("{d}", .{format_version}) ++ ";",
        ) catch return error.DatabaseError;
        defer _ = c.sqlite3_finalize(check);
        try bindText(check, 1, document);
        if (c.sqlite3_step(check) != c.SQLITE_ROW or c.sqlite3_column_int(check, 0) != 1) return error.InvalidBackup;
    }

    self.exec("BEGIN IMMEDIATE;") catch return error.DatabaseError;
    errdefer self.exec("ROLLBACK;") catch {};
    var stats: RestoreStats = .{};

    if (try sectionIs(self, document, "playlists", "array")) {
        // Replaced first and with their original ids, so the restored
        // `default_playlist_id` below points at the right playlist.
        _ = try run(self, "UPDATE app_settings SET default_playlist_id = NULL WHERE id = 1;", null);
        _ = try run(self, "DELETE FROM playlist_channels;", null);
        _ = try run(self, "DELETE FROM playlists;", null);
        stats.playlists = try run(self, "INSERT INTO playlists(" ++ comptime columnList(&playlist_columns) ++ ") " ++
            "SELECT " ++ extractList("value", &playlist_columns) ++ " FROM json_each(?1, '$.playlists');", document);
        const wanted = try scalar(self, "SELECT COUNT(*) FROM json_each(?1, '$.playlists') AS p, json_each(p.value, '$.channels');", document);
        const restored = try run(self, "INSERT INTO playlist_channels(playlist_id, channel_id, position, number) " ++
            "SELECT json_extract(p.value, '$.id'), json_extract(e.value, '$.channel_id'), " ++
            "json_extract(e.value, '$.position'), json_extract(e.value, '$.number') " ++
            "FROM json_each(?1, '$.playlists') AS p, json_each(p.value, '$.channels') AS e " ++
            "WHERE EXISTS (SELECT 1 FROM channels WHERE id = json_extract(e.value, '$.channel_id'));", document);
        stats.playlist_channels_skipped = wanted -| restored;
    }

    if (try sectionIs(self, document, "settings", "object")) {
        // A default playlist that the backup names but no longer has (or a
        // backup without playlists, restored over different ones) falls back
        // to the Freeview lineup instead of failing the restore.
        _ = try run(self, "UPDATE app_settings SET " ++ comptime settingsAssignments() ++ " WHERE id = 1;", document);
        _ = try run(self, "UPDATE app_settings SET default_playlist_id = NULL WHERE id = 1 AND default_playlist_id IS NOT NULL " ++
            "AND NOT EXISTS (SELECT 1 FROM playlists WHERE id = app_settings.default_playlist_id);", null);
        _ = try run(self, "UPDATE app_settings SET updated_at = CURRENT_TIMESTAMP WHERE id = 1;", null);
        try validateSettings(self, validator);
        stats.settings = true;
    }

    if (try sectionIs(self, document, "users", "array")) {
        _ = try run(self, "DELETE FROM users;", null);
        stats.users = try run(self, "INSERT INTO users(id, username, password_hash, role, must_change_password, created_at, disabled_at) " ++
            "SELECT json_extract(value, '$.id'), json_extract(value, '$.username'), json_extract(value, '$.password_hash'), " ++
            "json_extract(value, '$.role'), COALESCE(json_extract(value, '$.must_change_password'), 0), " ++
            "COALESCE(json_extract(value, '$.created_at'), CURRENT_TIMESTAMP), json_extract(value, '$.disabled_at') " ++
            "FROM json_each(?1, '$.users');", document);
        if (try scalar(self, "SELECT COUNT(*) FROM users WHERE role = 'admin' AND disabled_at IS NULL;", null) == 0) return error.NoAdministrator;
        _ = try run(self, "DELETE FROM sessions WHERE username NOT IN (SELECT username FROM users WHERE disabled_at IS NULL);", null);
    }

    if (try sectionIs(self, document, "channels", "array")) {
        const wanted = try scalar(self, "SELECT json_array_length(?1, '$.channels');", document);
        // The backup lists every channel the operator changed, so anything
        // it does not list goes back to the default.
        _ = try run(self, "UPDATE channels SET is_hidden = 0, is_preferred_region = 0, display_name = NULL;", null);
        const restored = try run(self, "UPDATE channels SET " ++
            "is_hidden = COALESCE(json_extract(e.value, '$.is_hidden'), 0), " ++
            "is_preferred_region = COALESCE(json_extract(e.value, '$.is_preferred_region'), 0), " ++
            "display_name = json_extract(e.value, '$.display_name') " ++
            "FROM json_each(?1, '$.channels') AS e WHERE channels.id = json_extract(e.value, '$.id');", document);
        stats.channels = restored;
        stats.channels_skipped = wanted -| restored;
    }

    if (try sectionIs(self, document, "channel_alternates", "array")) {
        const wanted = try scalar(self, "SELECT json_array_length(?1, '$.channel_alternates');", document);
        _ = try run(self, "DELETE FROM channel_alternates;", null);
        const restored = try run(self, "INSERT OR IGNORE INTO channel_alternates(channel_id, alternate_id, position) " ++
            "SELECT json_extract(e.value, '$.channel_id'), json_extract(e.value, '$.alternate_id'), json_extract(e.value, '$.position') " ++
            "FROM json_each(?1, '$.channel_alternates') AS e " ++
            "WHERE EXISTS (SELECT 1 FROM channels WHERE id = json_extract(e.value, '$.channel_id')) " ++
            "AND EXISTS (SELECT 1 FROM channels WHERE id = json_extract(e.value, '$.alternate_id'));", document);
        stats.channel_alternates = restored;
        stats.channel_alternates_skipped = wanted -| restored;
    }

    self.exec("COMMIT;") catch return error.DatabaseError;
    return stats;
}

fn sectionIs(self: Database, document: []const u8, comptime key: []const u8, comptime kind: []const u8) !bool {
    return try scalar(self, "SELECT json_type(?1, '$." ++ key ++ "') = '" ++ kind ++ "';", document) == 1;
}

/// Run one statement, binding the document as ?1 when given. A constraint
/// violation is reported as a bad value, not a database failure.
fn run(self: Database, sql: [:0]const u8, document: ?[]const u8) RestoreError!u32 {
    const statement = self.prepare(sql) catch return error.DatabaseError;
    defer _ = c.sqlite3_finalize(statement);
    if (document) |text| try bindText(statement, 1, text);
    return switch (c.sqlite3_step(statement)) {
        c.SQLITE_DONE => @intCast(c.sqlite3_changes(self.handle)),
        c.SQLITE_CONSTRAINT, c.SQLITE_MISMATCH => error.InvalidValue,
        else => error.DatabaseError,
    };
}

fn scalar(self: Database, sql: [:0]const u8, document: ?[]const u8) RestoreError!u32 {
    const statement = self.prepare(sql) catch return error.DatabaseError;
    defer _ = c.sqlite3_finalize(statement);
    if (document) |text| try bindText(statement, 1, text);
    if (c.sqlite3_step(statement) != c.SQLITE_ROW) return error.DatabaseError;
    return @intCast(@max(c.sqlite3_column_int(statement, 0), 0));
}

fn validateSettings(self: Database, validator: Validator) RestoreError!void {
    const statement = self.prepare(
        "SELECT COALESCE(transmitter_site_one_key, ''), COALESCE(transmitter_site_two_key, ''), " ++
            "hdhomerun_device_id, length(instance_name), length(default_postcode), typeof(guide_window_hours) " ++
            "FROM app_settings WHERE id = 1;",
    ) catch return error.DatabaseError;
    defer _ = c.sqlite3_finalize(statement);
    if (c.sqlite3_step(statement) != c.SQLITE_ROW) return error.DatabaseError;
    const one = std.mem.span(c.sqlite3_column_text(statement, 0) orelse return error.DatabaseError);
    const two = std.mem.span(c.sqlite3_column_text(statement, 1) orelse return error.DatabaseError);
    if (one.len > 0 and !validator.transmitterSite(validator.context, one)) return error.InvalidValue;
    if (two.len > 0 and !validator.transmitterSite(validator.context, two)) return error.InvalidValue;
    if (one.len > 0 and std.mem.eql(u8, one, two)) return error.InvalidValue;
    if (c.sqlite3_column_type(statement, 2) != c.SQLITE_NULL) {
        if (c.sqlite3_column_type(statement, 2) != c.SQLITE_INTEGER) return error.InvalidValue;
        const id: u32 = @truncate(@as(u64, @bitCast(c.sqlite3_column_int64(statement, 2))));
        if (!validator.deviceId(validator.context, id)) return error.InvalidValue;
    }
    // The same bounds the settings form enforces; the column CHECKs cover
    // the numeric ranges.
    const name_len = c.sqlite3_column_int(statement, 3);
    if (name_len < 1 or name_len > 80 or c.sqlite3_column_int(statement, 4) > 16) return error.InvalidValue;
    const kind = std.mem.span(c.sqlite3_column_text(statement, 5) orelse return error.DatabaseError);
    if (!std.mem.eql(u8, kind, "integer")) return error.InvalidValue;
}

// ---- tests -------------------------------------------------------------

const testServicesDatabase = @import("test_fixtures.zig").testGuideDatabase;

fn alwaysValid(_: *const anyopaque, _: []const u8) bool {
    return true;
}
fn anyDevice(_: *const anyopaque, _: u32) bool {
    return true;
}
const permissive: Validator = .{ .transmitterSite = alwaysValid, .deviceId = anyDevice };

fn neverValid(_: *const anyopaque, _: []const u8) bool {
    return false;
}

test "a backup restores settings, users, playlists and channel choices onto a fresh database" {
    var source_dir = std.testing.tmpDir(.{});
    defer source_dir.cleanup();
    var target_dir = std.testing.tmpDir(.{});
    defer target_dir.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;

    const source = try testServicesDatabase(path_buffer[0..try source_dir.dir.realPath(std.testing.io, &path_buffer)]);
    defer source.deinit();
    try source.exec("UPDATE app_settings SET instance_name = 'Loft', epg_retention_hours = 72, hdhomerun_device_id = 305419896 WHERE id = 1;");
    try source.exec("INSERT INTO users(id, username, password_hash, role, must_change_password) VALUES ('u1', 'zack', 'hash-z', 'admin', 0), ('u2', 'kid', 'hash-k', 'viewer', 0);");
    try source.exec("INSERT INTO playlists(id, slug, name, kind) VALUES (7, 'kids', 'Kids', 'manual');");
    try source.exec("INSERT INTO playlist_channels(playlist_id, channel_id, position) SELECT 7, id, 0 FROM channels LIMIT 1;");
    try source.exec("UPDATE app_settings SET default_playlist_id = 7 WHERE id = 1;");
    try source.exec("UPDATE channels SET is_hidden = 1, display_name = 'Renamed';");
    try source.exec("INSERT INTO channel_alternates(channel_id, alternate_id, position) " ++
        "SELECT a.id, b.id, 0 FROM channels AS a, channels AS b WHERE a.id < b.id LIMIT 1;");

    const document = try exportBackup(source, std.testing.allocator, true);
    defer std.testing.allocator.free(document);
    try std.testing.expect(std.mem.indexOf(u8, document, "\"format\":\"dvbzig-backup\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, document, "hash-z") != null);

    const without_users = try exportBackup(source, std.testing.allocator, false);
    defer std.testing.allocator.free(without_users);
    try std.testing.expect(std.mem.indexOf(u8, without_users, "hash-z") == null);

    const target = try testServicesDatabase(path_buffer[0..try target_dir.dir.realPath(std.testing.io, &path_buffer)]);
    defer target.deinit();
    const stats = try restoreBackup(target, document, permissive);
    try std.testing.expect(stats.settings);
    try std.testing.expectEqual(@as(?u32, 2), stats.users);
    try std.testing.expectEqual(@as(?u32, 1), stats.playlists);
    try std.testing.expectEqual(@as(u32, 0), stats.playlist_channels_skipped);
    try std.testing.expectEqual(@as(u32, 0), stats.channels_skipped);

    const settings = try target.appSettings();
    defer settings.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("Loft", settings.instance_name);
    try std.testing.expectEqual(@as(u16, 72), settings.epg_retention_hours);
    try std.testing.expectEqual(@as(u32, 305419896), try target.hdhomerunDeviceId(1));
    try std.testing.expectEqual(@as(?u32, 7), try target.defaultPlaylistId());
    try std.testing.expectEqual(@as(u32, 1), try scalar(target, "SELECT COUNT(*) FROM channels WHERE is_hidden = 1;", null));
    try std.testing.expectEqual(@as(u32, 1), try scalar(target, "SELECT COUNT(*) FROM channels WHERE display_name = 'Renamed';", null));
    try std.testing.expectEqual(try scalar(source, "SELECT COUNT(*) FROM channel_alternates;", null), try scalar(target, "SELECT COUNT(*) FROM channel_alternates;", null));
    try std.testing.expectEqual(@as(u32, 0), stats.channel_alternates_skipped);
    try std.testing.expectEqual(@as(u32, 1), try scalar(target, "SELECT COUNT(*) FROM playlist_channels WHERE playlist_id = 7;", null));
}

test "a restore that breaks a rule changes nothing" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const database = try testServicesDatabase(path_buffer[0..try dir.dir.realPath(std.testing.io, &path_buffer)]);
    defer database.deinit();
    try database.exec("INSERT INTO users(id, username, password_hash, role) VALUES ('u1', 'zack', 'hash', 'admin');");

    try std.testing.expectError(error.InvalidBackup, restoreBackup(database, "not json", permissive));
    try std.testing.expectError(error.InvalidBackup, restoreBackup(database, "{\"format\":\"other\",\"version\":1}", permissive));
    // Out-of-range retention, caught by the column CHECK.
    try std.testing.expectError(error.InvalidValue, restoreBackup(database,
        \\{"format":"dvbzig-backup","version":1,"settings":{"instance_name":"X","epg_retention_hours":99999}}
    , permissive));
    // An unknown transmitter, caught by the validator.
    try std.testing.expectError(error.InvalidValue, restoreBackup(database,
        \\{"format":"dvbzig-backup","version":1,"settings":{"transmitter_site_one_key":"nowhere"}}
    , .{ .transmitterSite = neverValid, .deviceId = anyDevice }));
    // Accounts with no enabled administrator.
    try std.testing.expectError(error.NoAdministrator, restoreBackup(database,
        \\{"format":"dvbzig-backup","version":1,"settings":{"instance_name":"Renamed"},
        \\ "users":[{"id":"u2","username":"kid","password_hash":"h","role":"viewer"}]}
    , permissive));

    const settings = try database.appSettings();
    defer settings.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("DVBZig", settings.instance_name);
    try std.testing.expectEqual(@as(u32, 1), try scalar(database, "SELECT COUNT(*) FROM users WHERE username = 'zack';", null));
}

test "a section missing from the backup is left alone" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const database = try testServicesDatabase(path_buffer[0..try dir.dir.realPath(std.testing.io, &path_buffer)]);
    defer database.deinit();
    try database.exec("INSERT INTO users(id, username, password_hash, role) VALUES ('u1', 'zack', 'hash', 'admin');");

    const stats = try restoreBackup(database,
        \\{"format":"dvbzig-backup","version":1,"settings":{"instance_name":"Den"}}
    , permissive);
    try std.testing.expectEqual(@as(?u32, null), stats.users);
    try std.testing.expectEqual(@as(u32, 1), try scalar(database, "SELECT COUNT(*) FROM users;", null));
    const settings = try database.appSettings();
    defer settings.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("Den", settings.instance_name);
    try std.testing.expectEqual(@as(u16, 24), settings.epg_retention_hours);
}
