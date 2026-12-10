const std = @import("std");
const log = std.log.scoped(.db);
const schema = @import("migrations.zig");
const c = @import("sqlite.zig");
const CatalogueCounts = @import("catalogue.zig").CatalogueCounts;
const users = @import("users.zig");
const catalogue = @import("catalogue.zig");
const tuners = @import("tuners.zig");
const epg = @import("epg.zig");
const settings = @import("settings.zig");
const playlists = @import("playlists.zig");
const sessions = @import("sessions.zig");
const backup = @import("backup.zig");
const scan_targets = @import("scan_targets.zig");

const Database = @This();

handle: *c.sqlite3,
allocator: std.mem.Allocator,

// Methods implemented by domain, one file each.
pub const userCount = users.userCount;
pub const createBootstrapAdmin = users.createBootstrapAdmin;
pub const findUser = users.findUser;
pub const changePassword = users.changePassword;
pub const listUsers = users.listUsers;
pub const createUser = users.createUser;
pub const updateUserRole = users.updateUserRole;
pub const setUserDisabled = users.setUserDisabled;
pub const resetUserPassword = users.resetUserPassword;
pub const enabledAdminCount = users.enabledAdminCount;
pub const bootstrapPending = users.bootstrapPending;
pub const catalogueCounts = catalogue.catalogueCounts;
pub const upsertMultiplex = catalogue.upsertMultiplex;
pub const ServiceStats = catalogue.ServiceStats;
pub const upsertDiscoveredServices = catalogue.upsertDiscoveredServices;
pub const listMultiplexes = catalogue.listMultiplexes;
pub const listChannels = catalogue.listChannels;
pub const setPreferredRegion = catalogue.setPreferredRegion;
pub const clearPreferredRegion = catalogue.clearPreferredRegion;
pub const streamChannel = catalogue.streamChannel;
pub const setChannelHidden = catalogue.setChannelHidden;
pub const setDisplayName = catalogue.setDisplayName;
pub const channelNames = catalogue.channelNames;
pub const ChannelAlternate = catalogue.ChannelAlternate;
pub const listAlternates = catalogue.listAlternates;
pub const alternatesOf = catalogue.alternatesOf;
pub const setAlternates = catalogue.setAlternates;
pub const recordSignalSamples = tuners.recordSignalSamples;
pub const listSignalSamples = tuners.listSignalSamples;
pub const listTunerPins = tuners.listTunerPins;
pub const setTunerPin = tuners.setTunerPin;
pub const removeTunerPin = tuners.removeTunerPin;
pub const adoptTunerPin = tuners.adoptTunerPin;
pub const listTunerModes = tuners.listTunerModes;
pub const setTunerMode = tuners.setTunerMode;
pub const listTunerPorts = tuners.listTunerPorts;
pub const ManualMultiplex = scan_targets.ManualMultiplex;
pub const listManualMultiplexes = scan_targets.listManualMultiplexes;
pub const addManualMultiplex = scan_targets.addManualMultiplex;
pub const removeManualMultiplex = scan_targets.removeManualMultiplex;
pub const listDisabledScanTargets = scan_targets.listDisabledScanTargets;
pub const setScanTargetDisabled = scan_targets.setScanTargetDisabled;
pub const listTunerSystems = scan_targets.listTunerSystems;
pub const setTunerSystems = scan_targets.setTunerSystems;
pub const saveTunerPorts = tuners.saveTunerPorts;
pub const tunerLingerSeconds = settings.tunerLingerSeconds;
pub const setTunerLingerSeconds = settings.setTunerLingerSeconds;
pub const epgProgrammeCount = epg.epgProgrammeCount;
pub const epgLastSuccess = epg.epgLastSuccess;
pub const epgLastRefreshFailed = epg.epgLastRefreshFailed;
pub const listEpgSources = epg.listEpgSources;
pub const upsertBroadcastEitEvents = epg.upsertBroadcastEitEvents;
pub const setDefaultAuthorities = epg.setDefaultAuthorities;
pub const removeDroppedProgrammes = epg.removeDroppedProgrammes;
pub const listGuide = epg.listGuide;
pub const exportBackup = backup.exportBackup;
pub const restoreBackup = backup.restoreBackup;
pub const CridKind = epg.CridKind;
pub const listGuideByCrid = epg.listGuideByCrid;
pub const exportGuide = epg.exportGuide;
pub const appSettings = settings.appSettings;
pub const AppSettingsUpdate = settings.AppSettingsUpdate;
pub const updateAppSettings = settings.updateAppSettings;
pub const seedInstanceName = settings.seedInstanceName;
pub const updateTransmitterSites = settings.updateTransmitterSites;
pub const EpgRefreshSchedule = settings.EpgRefreshSchedule;
pub const epgRefreshSchedule = settings.epgRefreshSchedule;
pub const markEpgRefreshStarted = settings.markEpgRefreshStarted;
pub const recordEpgRefreshError = settings.recordEpgRefreshError;
pub const hdhomerunDeviceId = settings.hdhomerunDeviceId;
pub const listPlaylists = playlists.listPlaylists;
pub const createPlaylist = playlists.createPlaylist;
pub const updatePlaylist = playlists.updatePlaylist;
pub const deletePlaylist = playlists.deletePlaylist;
pub const reorderPlaylists = playlists.reorderPlaylists;
pub const defaultPlaylistId = playlists.defaultPlaylistId;
pub const setDefaultPlaylist = playlists.setDefaultPlaylist;
pub const StoredSession = sessions.StoredSession;
pub const insertSession = sessions.insertSession;
pub const touchSession = sessions.touchSession;
pub const deleteSession = sessions.deleteSession;
pub const deleteSessionsForUser = sessions.deleteSessionsForUser;
pub const MediaContact = sessions.MediaContact;
pub const loadMediaContact = sessions.loadMediaContact;
pub const saveMediaContact = sessions.saveMediaContact;
pub const loadSessions = sessions.loadSessions;

pub const Error = error{ DatabaseOpen, DatabaseError, InvalidState, Duplicate };

pub fn init(allocator: std.mem.Allocator, io: std.Io, data_dir: []const u8) !Database {
    try std.Io.Dir.cwd().createDirPath(io, data_dir);
    const path = try std.fmt.allocPrintSentinel(allocator, "{s}/dvbzig.sqlite3", .{data_dir}, 0);
    defer allocator.free(path);

    var handle: ?*c.sqlite3 = null;
    if (c.sqlite3_open_v2(path, &handle, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE, null) != c.SQLITE_OK or handle == null) {
        return error.DatabaseOpen;
    }
    const database = Database{ .handle = handle.?, .allocator = allocator };
    errdefer database.deinit();
    // Scans, scheduled EPG grabs, and the HTTP worker each hold their own
    // connection, so a write can find the database briefly locked by
    // another thread. Wait for it rather than failing the request. This is
    // the first statement on a new connection deliberately: the migrations
    // below write too, and a connection opened while another thread is
    // mid-write would otherwise fail to open at all.
    try database.exec("PRAGMA busy_timeout = 5000;");
    // Each HTTP request and background job has its own connection. WAL
    // lets guide reads continue while an EIT batch is committed, instead
    // of making one of them wait behind the other as rollback-journal mode
    // does. SQLite persists this choice in the database header.
    try database.exec("PRAGMA journal_mode = WAL;");
    // With WAL, NORMAL keeps the database consistent across a crash and
    // only risks the last commits on power loss; FULL fsyncs every commit,
    // which made each stored programme of a guide grab its own disk flush.
    try database.exec("PRAGMA synchronous = NORMAL;");
    // Older installations keyed pins only by adapter/tuner index. The
    // migration copies and deterministically deduplicates those rows
    // inside one transaction, so a failed upgrade cannot leave a legacy
    // table partly edited.
    try schema.migrateTunerPinsToFrontendIdentityIfNeeded(database);
    try database.exec(@embedFile("../schema.sql"));
    // A malformed already-frontend-aware database from an older build can
    // lack the unique MUX index. Clean that shape only after legacy rows
    // have either migrated atomically or been left untouched on failure.
    try schema.removeDuplicateFrontendTunerPinsIfNeeded(database);
    // `CREATE TABLE IF NOT EXISTS` cannot add the new constraint to an
    // existing database, so retain an explicit unique index as well.
    try schema.addTunerPinPreTuneColumnIfNeeded(database);
    try schema.addTunerPinKeyIfNeeded(database);
    try database.exec("CREATE UNIQUE INDEX IF NOT EXISTS tuner_pins_multiplex_id_unique ON tuner_pins(multiplex_id);");
    try schema.addTransmitterSelectionColumnsIfNeeded(database);
    try schema.addMultiplexTransmitterSiteColumnIfNeeded(database);
    try schema.addHdhomerunDeviceIdColumnIfNeeded(database);
    try schema.addEpgRetentionColumnIfNeeded(database);
    try schema.addEpgScheduleColumnsIfNeeded(database);
    try database.exec("INSERT OR IGNORE INTO schema_migrations(version) VALUES (1);");
    try database.exec("INSERT OR IGNORE INTO schema_migrations(version) VALUES (2);");
    try database.exec("INSERT OR IGNORE INTO schema_migrations(version) VALUES (3);");
    try database.exec("INSERT OR IGNORE INTO schema_migrations(version) VALUES (4);");
    try schema.runMigrations(database);
    try database.exec("INSERT OR IGNORE INTO epg_sources(id, kind, name, priority) VALUES ('broadcast-eit', 'broadcast_eit', 'DVB broadcast schedule (EIT)', 100);");
    return database;
}

pub fn deinit(self: Database) void {
    _ = c.sqlite3_close_v2(self.handle);
}

pub fn exec(self: Database, sql: []const u8) !void {
    const sql_z = try std.fmt.allocPrintSentinel(self.allocator, "{s}", .{sql}, 0);
    defer self.allocator.free(sql_z);
    var message: ?[*:0]u8 = null;
    if (c.sqlite3_exec(self.handle, sql_z, null, null, &message) != c.SQLITE_OK) {
        // `error.DatabaseError` on its own says nothing about which of
        // "locked", "constraint failed", or "disk full" happened, and by
        // the time a caller reports it the connection may be gone. Say so
        // here, where SQLite's own wording is still available.
        defer if (message) |m| c.sqlite3_free(m);
        log.warn("SQL failed: {s}", .{if (message) |m| std.mem.span(@as([*:0]const u8, m)) else std.mem.span(c.sqlite3_errmsg(self.handle))});
        return error.DatabaseError;
    }
}

/// How far back the guide reaches, as a bound both the prune and the export
/// compare against. `end_at` is stored as an RFC3339 UTC instant, so
/// `strftime` has to be told to produce that exact shape for the comparison
/// to hold as a string compare. The modifier is bound, not concatenated:
/// `app_settings.epg_retention_hours` is operator-controlled.
pub const epg_retention_floor = "strftime('%Y-%m-%dT%H:%M:%SZ', 'now', ?)";

pub fn prepare(self: Database, sql: []const u8) !*c.sqlite3_stmt {
    const sql_z = try std.fmt.allocPrintSentinel(self.allocator, "{s}", .{sql}, 0);
    defer self.allocator.free(sql_z);
    var statement: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(self.handle, sql_z, -1, &statement, null) != c.SQLITE_OK or statement == null) return error.DatabaseError;
    return statement.?;
}

pub fn countRows(self: Database, comptime table: []const u8) !u32 {
    const statement = try self.prepare("SELECT COUNT(*) FROM " ++ table ++ ";");
    defer _ = c.sqlite3_finalize(statement);
    if (c.sqlite3_step(statement) != c.SQLITE_ROW) return error.DatabaseError;
    return @intCast(c.sqlite3_column_int(statement, 0));
}

pub fn changesMade(self: Database) !bool {
    const statement = try self.prepare("SELECT changes();");
    defer _ = c.sqlite3_finalize(statement);
    if (c.sqlite3_step(statement) != c.SQLITE_ROW) return error.DatabaseError;
    return c.sqlite3_column_int(statement, 0) != 0;
}

pub fn columnTextDup(self: Database, statement: *c.sqlite3_stmt, column: c_int) ![]u8 {
    return self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(statement, column) orelse return error.DatabaseError));
}

test "database creates the migration and bootstrap schema" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const database = try Database.init(std.testing.allocator, std.testing.io, path_buffer[0..path_len]);
    defer database.deinit();
    try std.testing.expectEqual(@as(usize, 0), try database.userCount());
    try std.testing.expectEqual(CatalogueCounts{ .multiplexes = 0, .channels = 0 }, try database.catalogueCounts());
    try std.testing.expectEqual(@as(u32, 0), try database.epgProgrammeCount());
    const sources = try database.listEpgSources();
    defer {
        for (sources) |source| source.deinit(std.testing.allocator);
        std.testing.allocator.free(sources);
    }
    try std.testing.expectEqual(@as(usize, 1), sources.len);
    try std.testing.expectEqualStrings("broadcast-eit", sources[0].id);
}
