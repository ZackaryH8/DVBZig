//! The programme guide.

const std = @import("std");
const psi = @import("../psi.zig");
const c = @import("sqlite.zig");
const Database = @import("Database.zig");
const columnTextDup = @import("Database.zig").columnTextDup;
const epg_retention_floor = @import("Database.zig").epg_retention_floor;
const channelId = @import("catalogue.zig").channelId;
const bindInt64 = @import("statement.zig").bindInt64;
const bindInt = @import("statement.zig").bindInt;
const bindOptionalText = @import("statement.zig").bindOptionalText;
const bindText = @import("statement.zig").bindText;
const resetStatement = @import("statement.zig").resetStatement;
const testEvent = @import("test_fixtures.zig").testEvent;
const testGuideDatabase = @import("test_fixtures.zig").testGuideDatabase;
const testSettings = @import("test_fixtures.zig").testSettings;

/// A source is an independently refreshable schedule feed. `broadcast-eit` is
/// seeded on every installation; XMLTV sources will be added by the import
/// workflow without altering the programme table or channel identities.
pub const EpgSource = struct {
    id: []u8,
    kind: []u8,
    name: []u8,
    enabled: bool,
    priority: u32,
    last_refresh_at: []u8,
    last_success_at: []u8,
    last_error: []u8,
    programme_count: u32,

    pub fn deinit(self: EpgSource, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.kind);
        allocator.free(self.name);
        allocator.free(self.last_refresh_at);
        allocator.free(self.last_success_at);
        allocator.free(self.last_error);
    }
};

pub const EpgProgramme = struct {
    id: []u8,
    source_id: []u8,
    channel_id: []u8,
    channel_name: []u8,
    logical_channel_number: ?u32,
    event_id: ?u32,
    start_at: []u8,
    end_at: []u8,
    title: []u8,
    subtitle: []u8,
    description: []u8,
    categories_json: []u8,
    has_subtitles: bool,
    has_audio_description: bool,
    /// Full `crid://` identifiers, empty when the broadcaster sent none.
    programme_crid: []u8,
    series_crid: []u8,

    pub fn deinit(self: EpgProgramme, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.source_id);
        allocator.free(self.channel_id);
        allocator.free(self.channel_name);
        allocator.free(self.start_at);
        allocator.free(self.end_at);
        allocator.free(self.title);
        allocator.free(self.subtitle);
        allocator.free(self.description);
        allocator.free(self.categories_json);
        allocator.free(self.programme_crid);
        allocator.free(self.series_crid);
    }
};

pub fn epgProgrammeCount(self: Database) !u32 {
    return self.countRows("epg_programmes");
}

/// Unix seconds of the latest stored broadcast guide data, or null when there
/// has never been any.
pub fn epgLastSuccess(self: Database) !?i64 {
    const statement = try self.prepare("SELECT CAST(strftime('%s', last_success_at) AS INTEGER) FROM epg_sources WHERE id = 'broadcast-eit';");
    defer _ = c.sqlite3_finalize(statement);
    if (c.sqlite3_step(statement) != c.SQLITE_ROW) return null;
    if (c.sqlite3_column_type(statement, 0) == c.SQLITE_NULL) return null;
    return c.sqlite3_column_int64(statement, 0);
}

/// Whether the latest guide grab ended in an error that no later one cleared.
pub fn epgLastRefreshFailed(self: Database) !bool {
    const statement = try self.prepare("SELECT last_error IS NOT NULL FROM epg_sources WHERE id = 'broadcast-eit';");
    defer _ = c.sqlite3_finalize(statement);
    return c.sqlite3_step(statement) == c.SQLITE_ROW and c.sqlite3_column_int(statement, 0) != 0;
}

/// Schedule-source status is safe for all authenticated operators. It is
/// intentionally useful before EIT/XMLTV ingestion is implemented: the UI
/// can distinguish an unconfigured guide from an empty current schedule.
pub fn listEpgSources(self: Database) ![]EpgSource {
    const statement = try self.prepare(
        "SELECT s.id, s.kind, s.name, s.enabled, s.priority, " ++
            "COALESCE(s.last_refresh_at, ''), COALESCE(s.last_success_at, ''), " ++
            "COALESCE(s.last_error, ''), COUNT(p.id) " ++
            "FROM epg_sources AS s LEFT JOIN epg_programmes AS p ON p.source_id = s.id " ++
            "GROUP BY s.id ORDER BY s.priority, s.name;",
    );
    defer _ = c.sqlite3_finalize(statement);

    var result: std.ArrayList(EpgSource) = .empty;
    errdefer {
        for (result.items) |source| source.deinit(self.allocator);
        result.deinit(self.allocator);
    }
    while (true) {
        const status = c.sqlite3_step(statement);
        if (status == c.SQLITE_DONE) break;
        if (status != c.SQLITE_ROW) return error.DatabaseError;
        try result.append(self.allocator, .{
            .id = try columnTextDup(self, statement, 0),
            .kind = try columnTextDup(self, statement, 1),
            .name = try columnTextDup(self, statement, 2),
            .enabled = c.sqlite3_column_int(statement, 3) != 0,
            .priority = @intCast(c.sqlite3_column_int(statement, 4)),
            .last_refresh_at = try columnTextDup(self, statement, 5),
            .last_success_at = try columnTextDup(self, statement, 6),
            .last_error = try columnTextDup(self, statement, 7),
            .programme_count = @intCast(c.sqlite3_column_int(statement, 8)),
        });
    }
    return result.toOwnedSlice(self.allocator);
}

pub fn epgRetentionModifier(self: Database, buffer: []u8) ![]const u8 {
    const statement = try self.prepare("SELECT epg_retention_hours FROM app_settings WHERE id = 1;");
    defer _ = c.sqlite3_finalize(statement);
    if (c.sqlite3_step(statement) != c.SQLITE_ROW) return error.DatabaseError;
    return std.fmt.bufPrint(buffer, "-{d} hours", .{c.sqlite3_column_int(statement, 0)});
}

pub fn upsertBroadcastEitEvents(self: Database, events: []const psi.EitEvent) !u32 {
    if (events.len == 0) return 0;
    // One transaction per batch: committing each programme on its own made
    // a guide grab thousands of separate commits, each one contending with
    // the request connections for the write lock.
    try self.exec("BEGIN IMMEDIATE;");
    errdefer self.exec("ROLLBACK;") catch {};
    try self.exec("UPDATE epg_sources SET last_refresh_at = CURRENT_TIMESTAMP WHERE id = 'broadcast-eit';");
    const statement = try self.prepare(
        "INSERT INTO epg_programmes(" ++
            "id, source_id, channel_id, event_id, start_at, end_at, title, subtitle, description, categories_json, " ++
            "has_subtitles, has_audio_description, version, programme_crid, series_crid, last_seen_at" ++
            ") SELECT ?, 'broadcast-eit', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, CURRENT_TIMESTAMP " ++
            "WHERE EXISTS (SELECT 1 FROM channels WHERE id = ?) " ++
            "ON CONFLICT(source_id, channel_id, event_id, start_at) DO UPDATE SET " ++
            "end_at = excluded.end_at, title = excluded.title, subtitle = excluded.subtitle, " ++
            "description = excluded.description, categories_json = excluded.categories_json, " ++
            "has_subtitles = excluded.has_subtitles, has_audio_description = excluded.has_audio_description, " ++
            // An EIT p/f section without the CRID descriptor must not erase
            // the identifiers the schedule section already delivered.
            "programme_crid = COALESCE(excluded.programme_crid, epg_programmes.programme_crid), " ++
            "series_crid = COALESCE(excluded.series_crid, epg_programmes.series_crid), " ++
            "version = excluded.version " ++
            // A refresh re-delivers almost every event unchanged. Rewriting
            // those rows anyway cost ~25 MB of WAL per pass over a 42k-row
            // guide (measured 2026-12-02); skipping them costs nothing.
            "WHERE epg_programmes.end_at IS NOT excluded.end_at OR epg_programmes.title IS NOT excluded.title " ++
            "OR epg_programmes.subtitle IS NOT excluded.subtitle OR epg_programmes.description IS NOT excluded.description " ++
            "OR epg_programmes.categories_json IS NOT excluded.categories_json " ++
            "OR epg_programmes.has_subtitles IS NOT excluded.has_subtitles " ++
            "OR epg_programmes.has_audio_description IS NOT excluded.has_audio_description " ++
            "OR epg_programmes.version IS NOT excluded.version " ++
            "OR (excluded.programme_crid IS NOT NULL AND epg_programmes.programme_crid IS NOT excluded.programme_crid) " ++
            "OR (excluded.series_crid IS NOT NULL AND epg_programmes.series_crid IS NOT excluded.series_crid);",
    );
    defer _ = c.sqlite3_finalize(statement);
    const authority_lookup = try self.prepare("SELECT COALESCE(default_authority, '') FROM channels WHERE id = ?;");
    defer _ = c.sqlite3_finalize(authority_lookup);
    // Events arrive grouped by service, so the authority is looked up once
    // per run of one channel rather than once per programme.
    var authority_channel: [72]u8 = undefined;
    var authority_channel_len: usize = 0;
    var authority: [psi.Crid.max_crid_len]u8 = undefined;
    var authority_len: usize = 0;
    // Whether the current run's channel is in the catalogue, from the same
    // lookup. An unchanged row reports no changes, so `sqlite3_changes`
    // can no longer tell a stored event from one the guard skipped.
    var channel_known = false;

    var inserted: u32 = 0;
    for (events) |event| {
        var channel_id_buffer: [72]u8 = undefined;
        const channel_id = try channelId(&channel_id_buffer, event.original_network_id, event.transport_stream_id, event.service_id);
        var id_buffer: [160]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_buffer, "epg-broadcast-eit-{s}-{d}-{s}", .{ channel_id, event.event_id, event.start_at.slice() });
        var categories_buffer: [128]u8 = undefined;
        const categories_json = try categoriesJson(&categories_buffer, event.categories[0..event.category_count]);

        try bindText(statement, 1, id);
        try bindText(statement, 2, channel_id);
        try bindInt(statement, 3, event.event_id);
        try bindText(statement, 4, event.start_at.slice());
        try bindText(statement, 5, event.end_at.slice());
        try bindText(statement, 6, event.title.slice());
        try bindText(statement, 7, event.subtitle.slice());
        try bindText(statement, 8, event.description.slice());
        try bindText(statement, 9, categories_json);
        try bindInt(statement, 10, if (event.has_subtitles) 1 else 0);
        try bindInt(statement, 11, if (event.has_audio_description) 1 else 0);
        try bindInt(statement, 12, event.version);
        if (!std.mem.eql(u8, authority_channel[0..authority_channel_len], channel_id)) {
            @memcpy(authority_channel[0..channel_id.len], channel_id);
            authority_channel_len = channel_id.len;
            authority_len = 0;
            channel_known = false;
            try bindText(authority_lookup, 1, channel_id);
            if (c.sqlite3_step(authority_lookup) == c.SQLITE_ROW) {
                channel_known = true;
                const text = std.mem.span(c.sqlite3_column_text(authority_lookup, 0) orelse return error.DatabaseError);
                if (text.len <= authority.len) {
                    @memcpy(authority[0..text.len], text);
                    authority_len = text.len;
                }
            }
            try resetStatement(authority_lookup);
        }
        var programme_crid_buffer: [160]u8 = undefined;
        var series_crid_buffer: [160]u8 = undefined;
        try bindOptionalText(statement, 13, psi.eit.resolveCrid(&programme_crid_buffer, event.programme_crid.slice(), authority[0..authority_len]));
        try bindOptionalText(statement, 14, psi.eit.resolveCrid(&series_crid_buffer, event.series_crid.slice(), authority[0..authority_len]));
        try bindText(statement, 15, channel_id);
        if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
        // Rows for channels outside the catalogue are skipped by the
        // WHERE EXISTS guard and must not be counted as stored. An event
        // that is already stored unchanged still counts: the guide holds it.
        if (channel_known) inserted += 1;
        try resetStatement(statement);
    }
    if (inserted > 0) {
        try self.exec("UPDATE epg_sources SET last_success_at = CURRENT_TIMESTAMP, last_error = NULL WHERE id = 'broadcast-eit';");
        // Nothing else removes a programme, and a row is only rewritten
        // when EIT re-delivers that same event -- so without this the table
        // keeps every programme ever received, along with whatever text the
        // binary of the day decoded. Only prune after an ingest that
        // produced rows, and only this source's: a failed or partial
        // refresh must never empty the guide.
        var modifier_buffer: [16]u8 = undefined;
        const prune = try self.prepare("DELETE FROM epg_programmes WHERE source_id = 'broadcast-eit' AND end_at < " ++ epg_retention_floor ++ ";");
        defer _ = c.sqlite3_finalize(prune);
        try bindText(prune, 1, try epgRetentionModifier(self, &modifier_buffer));
        if (c.sqlite3_step(prune) != c.SQLITE_DONE) return error.DatabaseError;
    }
    try self.exec("COMMIT;");
    return inserted;
}

/// Learn each service's CRID authority from a guide grab. A scan records it
/// too, but a catalogue scanned before CRIDs were read has none.
pub fn setDefaultAuthorities(self: Database, authorities: []const psi.EitSchedule.Authority) !void {
    try self.exec("BEGIN IMMEDIATE;");
    errdefer self.exec("ROLLBACK;") catch {};
    const statement = try self.prepare("UPDATE channels SET default_authority = ?1 WHERE id = ?2 AND default_authority IS NOT ?1;");
    defer _ = c.sqlite3_finalize(statement);
    for (authorities) |item| {
        var buffer: [72]u8 = undefined;
        try bindText(statement, 1, item.authority.slice());
        try bindText(statement, 2, try channelId(&buffer, item.service.original_network_id, item.service.transport_stream_id, item.service.service_id));
        if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
        try resetStatement(statement);
    }
    try self.exec("COMMIT;");
}

/// Delete upcoming programmes that a schedule segment received whole does not
/// contain: the broadcaster moved or dropped them. Programmes already under
/// way or over are left alone, because broadcasters stop sending those, and so
/// is every part of the schedule not covered by a whole segment.
///
/// Answers how many were deleted.
pub fn removeDroppedProgrammes(self: Database, segments: []const psi.EitSchedule.Segment) !u32 {
    try self.exec("BEGIN IMMEDIATE;");
    errdefer self.exec("ROLLBACK;") catch {};
    const find = try self.prepare(
        "SELECT id, event_id, CAST(strftime('%s', start_at) AS INTEGER) FROM epg_programmes " ++
            "WHERE source_id = 'broadcast-eit' AND channel_id = ?1 " ++
            "AND start_at >= strftime('%Y-%m-%dT%H:%M:%SZ', ?2, 'unixepoch') " ++
            "AND start_at < strftime('%Y-%m-%dT%H:%M:%SZ', ?3, 'unixepoch') " ++
            "AND start_at > strftime('%Y-%m-%dT%H:%M:%SZ', 'now');",
    );
    defer _ = c.sqlite3_finalize(find);
    const remove = try self.prepare("DELETE FROM epg_programmes WHERE id = ?;");
    defer _ = c.sqlite3_finalize(remove);
    var removed: u32 = 0;
    for (segments) |segment| {
        var buffer: [72]u8 = undefined;
        try bindText(find, 1, try channelId(&buffer, segment.service.original_network_id, segment.service.transport_stream_id, segment.service.service_id));
        try bindInt64(find, 2, segment.start);
        try bindInt64(find, 3, segment.start + psi.EitSchedule.segment_seconds);
        rows: while (true) {
            const status = c.sqlite3_step(find);
            if (status == c.SQLITE_DONE) break;
            if (status != c.SQLITE_ROW) return error.DatabaseError;
            const event_id = c.sqlite3_column_int64(find, 1);
            const start = c.sqlite3_column_int64(find, 2);
            for (segment.showings) |showing| {
                if (showing.event_id == event_id and showing.start == start) continue :rows;
            }
            try bindText(remove, 1, std.mem.span(c.sqlite3_column_text(find, 0) orelse return error.DatabaseError));
            if (c.sqlite3_step(remove) != c.SQLITE_DONE) return error.DatabaseError;
            try resetStatement(remove);
            removed += 1;
        }
        try resetStatement(find);
    }
    try self.exec("COMMIT;");
    return removed;
}

pub fn listGuide(self: Database, channel_id: ?[]const u8, from: []const u8, to: []const u8) ![]EpgProgramme {
    const all_sql =
        "SELECT p.id, p.source_id, p.channel_id, COALESCE(c.display_name, c.name), c.logical_channel_number, p.event_id, " ++
        "p.start_at, p.end_at, p.title, COALESCE(p.subtitle, ''), COALESCE(p.description, ''), " ++
        "COALESCE(p.categories_json, ''), p.has_subtitles, p.has_audio_description, " ++
        "COALESCE(p.programme_crid, ''), COALESCE(p.series_crid, '') " ++
        "FROM epg_programmes AS p JOIN channels AS c ON c.id = p.channel_id " ++
        "JOIN epg_sources AS s ON s.id = p.source_id " ++
        "WHERE s.enabled = 1 AND p.end_at > ? AND p.start_at < ? " ++
        "AND NOT EXISTS (SELECT 1 FROM epg_programmes AS preferred " ++
        "JOIN epg_sources AS preferred_source ON preferred_source.id = preferred.source_id " ++
        "WHERE preferred.channel_id = p.channel_id AND preferred.start_at = p.start_at " ++
        "AND preferred_source.enabled = 1 AND (preferred_source.priority < s.priority " ++
        "OR (preferred_source.priority = s.priority AND preferred_source.id < s.id))) " ++
        "ORDER BY c.logical_channel_number IS NULL, c.logical_channel_number, c.name, p.start_at LIMIT 2000;";
    const channel_sql =
        "SELECT p.id, p.source_id, p.channel_id, COALESCE(c.display_name, c.name), c.logical_channel_number, p.event_id, " ++
        "p.start_at, p.end_at, p.title, COALESCE(p.subtitle, ''), COALESCE(p.description, ''), " ++
        "COALESCE(p.categories_json, ''), p.has_subtitles, p.has_audio_description, " ++
        "COALESCE(p.programme_crid, ''), COALESCE(p.series_crid, '') " ++
        "FROM epg_programmes AS p JOIN channels AS c ON c.id = p.channel_id " ++
        "JOIN epg_sources AS s ON s.id = p.source_id " ++
        "WHERE s.enabled = 1 AND p.channel_id = ? AND p.end_at > ? AND p.start_at < ? " ++
        "AND NOT EXISTS (SELECT 1 FROM epg_programmes AS preferred " ++
        "JOIN epg_sources AS preferred_source ON preferred_source.id = preferred.source_id " ++
        "WHERE preferred.channel_id = p.channel_id AND preferred.start_at = p.start_at " ++
        "AND preferred_source.enabled = 1 AND (preferred_source.priority < s.priority " ++
        "OR (preferred_source.priority = s.priority AND preferred_source.id < s.id))) " ++
        "ORDER BY p.start_at LIMIT 2000;";

    const statement = try self.prepare(if (channel_id == null) all_sql else channel_sql);
    defer _ = c.sqlite3_finalize(statement);
    if (channel_id) |id| {
        try bindText(statement, 1, id);
        try bindText(statement, 2, from);
        try bindText(statement, 3, to);
    } else {
        try bindText(statement, 1, from);
        try bindText(statement, 2, to);
    }
    return collectGuideRows(self, statement);
}

pub const CridKind = enum { programme, series };

/// Every showing that shares a CRID: other showings of one episode
/// (`programme`), or every scheduled episode of a series (`series`), across
/// all channels. Same source-preference rule as `listGuide`.
pub fn listGuideByCrid(self: Database, kind: CridKind, crid: []const u8, from: []const u8, to: []const u8) ![]EpgProgramme {
    const select =
        "SELECT p.id, p.source_id, p.channel_id, COALESCE(c.display_name, c.name), c.logical_channel_number, p.event_id, " ++
        "p.start_at, p.end_at, p.title, COALESCE(p.subtitle, ''), COALESCE(p.description, ''), " ++
        "COALESCE(p.categories_json, ''), p.has_subtitles, p.has_audio_description, " ++
        "COALESCE(p.programme_crid, ''), COALESCE(p.series_crid, '') " ++
        "FROM epg_programmes AS p JOIN channels AS c ON c.id = p.channel_id " ++
        "JOIN epg_sources AS s ON s.id = p.source_id " ++
        "WHERE s.enabled = 1 AND ";
    const rest =
        " = ? AND p.end_at > ? AND p.start_at < ? " ++
        "AND NOT EXISTS (SELECT 1 FROM epg_programmes AS preferred " ++
        "JOIN epg_sources AS preferred_source ON preferred_source.id = preferred.source_id " ++
        "WHERE preferred.channel_id = p.channel_id AND preferred.start_at = p.start_at " ++
        "AND preferred_source.enabled = 1 AND (preferred_source.priority < s.priority " ++
        "OR (preferred_source.priority = s.priority AND preferred_source.id < s.id))) " ++
        "ORDER BY p.start_at, c.logical_channel_number IS NULL, c.logical_channel_number LIMIT 500;";
    const statement = try self.prepare(switch (kind) {
        .programme => select ++ "p.programme_crid" ++ rest,
        .series => select ++ "p.series_crid" ++ rest,
    });
    defer _ = c.sqlite3_finalize(statement);
    try bindText(statement, 1, crid);
    try bindText(statement, 2, from);
    try bindText(statement, 3, to);
    return collectGuideRows(self, statement);
}

/// The guide as an XMLTV export needs it: every retained programme for the
/// named channels, not the 2,000-row window `listGuide` uses to keep the
/// operations UI responsive. The limit here only bounds worst-case memory.
/// The whole retained guide, for XMLTV. There is no caller-supplied window:
/// what is published is what is kept, so the export cannot drift from the
/// operator's retention setting. The far end is well past Freeview's
/// eight-day EIT horizon and is there only so one corrupt timestamp cannot
/// stretch the document by centuries.
pub fn exportGuide(self: Database) ![]EpgProgramme {
    const statement = try self.prepare(
        "SELECT p.id, p.source_id, p.channel_id, COALESCE(c.display_name, c.name), c.logical_channel_number, p.event_id, " ++
            "p.start_at, p.end_at, p.title, COALESCE(p.subtitle, ''), COALESCE(p.description, ''), " ++
            "COALESCE(p.categories_json, ''), p.has_subtitles, p.has_audio_description, " ++
            "COALESCE(p.programme_crid, ''), COALESCE(p.series_crid, '') " ++
            "FROM epg_programmes AS p JOIN channels AS c ON c.id = p.channel_id " ++
            "JOIN epg_sources AS s ON s.id = p.source_id " ++
            "WHERE s.enabled = 1 AND p.end_at > " ++ epg_retention_floor ++ " " ++
            "AND p.start_at < strftime('%Y-%m-%dT%H:%M:%SZ', 'now', '+14 days') " ++
            "AND NOT EXISTS (SELECT 1 FROM epg_programmes AS preferred " ++
            "JOIN epg_sources AS preferred_source ON preferred_source.id = preferred.source_id " ++
            "WHERE preferred.channel_id = p.channel_id AND preferred.start_at = p.start_at " ++
            "AND preferred_source.enabled = 1 AND (preferred_source.priority < s.priority " ++
            "OR (preferred_source.priority = s.priority AND preferred_source.id < s.id))) " ++
            "ORDER BY c.logical_channel_number IS NULL, c.logical_channel_number, c.name, p.start_at LIMIT 200000;",
    );
    defer _ = c.sqlite3_finalize(statement);
    var modifier_buffer: [16]u8 = undefined;
    try bindText(statement, 1, try epgRetentionModifier(self, &modifier_buffer));
    return collectGuideRows(self, statement);
}

pub fn collectGuideRows(self: Database, statement: *c.sqlite3_stmt) ![]EpgProgramme {
    var result: std.ArrayList(EpgProgramme) = .empty;
    errdefer {
        for (result.items) |programme| programme.deinit(self.allocator);
        result.deinit(self.allocator);
    }
    while (true) {
        const status = c.sqlite3_step(statement);
        if (status == c.SQLITE_DONE) break;
        if (status != c.SQLITE_ROW) return error.DatabaseError;
        try result.append(self.allocator, .{
            .id = try columnTextDup(self, statement, 0),
            .source_id = try columnTextDup(self, statement, 1),
            .channel_id = try columnTextDup(self, statement, 2),
            .channel_name = try columnTextDup(self, statement, 3),
            .logical_channel_number = if (c.sqlite3_column_type(statement, 4) == c.SQLITE_NULL) null else @intCast(c.sqlite3_column_int(statement, 4)),
            .event_id = if (c.sqlite3_column_type(statement, 5) == c.SQLITE_NULL) null else @intCast(c.sqlite3_column_int(statement, 5)),
            .start_at = try columnTextDup(self, statement, 6),
            .end_at = try columnTextDup(self, statement, 7),
            .title = try columnTextDup(self, statement, 8),
            .subtitle = try columnTextDup(self, statement, 9),
            .description = try columnTextDup(self, statement, 10),
            .categories_json = try columnTextDup(self, statement, 11),
            .has_subtitles = c.sqlite3_column_int(statement, 12) != 0,
            .has_audio_description = c.sqlite3_column_int(statement, 13) != 0,
            .programme_crid = try columnTextDup(self, statement, 14),
            .series_crid = try columnTextDup(self, statement, 15),
        });
    }
    return result.toOwnedSlice(self.allocator);
}

fn categoriesJson(buffer: []u8, categories: []const u8) ![]const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    try writer.writeAll("[");
    for (categories, 0..) |category, index| {
        if (index > 0) try writer.writeAll(",");
        try writer.print("\"0x{x}\"", .{category});
    }
    try writer.writeAll("]");
    return writer.buffered();
}

test "a successful EIT ingest prunes programmes that have already ended" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const database = try testGuideDatabase(path_buffer[0..path_len]);
    defer database.deinit();

    try std.testing.expectEqual(@as(u32, 4), try database.upsertBroadcastEitEvents(&.{
        try testEvent(database, 1, "-4 days", "-3 days"), // gone
        try testEvent(database, 2, "-3 hours", "-2 hours"), // yesterday is kept
        try testEvent(database, 3, "+1 hour", "+2 hours"),
        try testEvent(database, 4, "+30 days", "+30 days"), // beyond the export
    }));
    try std.testing.expectEqual(@as(u32, 3), try database.epgProgrammeCount());

    const programmes = try database.exportGuide();
    defer {
        for (programmes) |programme| programme.deinit(std.testing.allocator);
        std.testing.allocator.free(programmes);
    }
    try std.testing.expectEqual(@as(usize, 2), programmes.len);
    try std.testing.expectEqual(@as(u32, 2), programmes[0].event_id);
    try std.testing.expectEqual(@as(u32, 3), programmes[1].event_id);
}

test "the retention setting moves both the prune and the export boundary" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const database = try testGuideDatabase(path_buffer[0..path_len]);
    defer database.deinit();

    // A programme that ended two days ago is outside the 24-hour default...
    const stale = try testEvent(database, 1, "-2 days", "-2 days");
    _ = try database.upsertBroadcastEitEvents(&.{stale});
    try std.testing.expectEqual(@as(u32, 0), try database.epgProgrammeCount());

    // ...and inside a 72-hour one.
    try database.updateAppSettings(testSettings("DVBZig", 72));
    _ = try database.upsertBroadcastEitEvents(&.{stale});
    try std.testing.expectEqual(@as(u32, 1), try database.epgProgrammeCount());

    const programmes = try database.exportGuide();
    defer {
        for (programmes) |programme| programme.deinit(std.testing.allocator);
        std.testing.allocator.free(programmes);
    }
    try std.testing.expectEqual(@as(usize, 1), programmes.len);
}

test "an ingest that stores nothing leaves the existing guide alone" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const database = try testGuideDatabase(path_buffer[0..path_len]);
    defer database.deinit();

    _ = try database.upsertBroadcastEitEvents(&.{try testEvent(database, 2, "+1 hour", "+2 hours")});
    try std.testing.expectEqual(@as(u32, 1), try database.epgProgrammeCount());

    // A refresh that received no events must not be read as "the schedule is
    // now empty" and take the guide with it.
    try std.testing.expectEqual(@as(u32, 0), try database.upsertBroadcastEitEvents(&.{}));
    try std.testing.expectEqual(@as(u32, 1), try database.epgProgrammeCount());
}

test "a re-delivered unchanged event is counted but not rewritten" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const database = try testGuideDatabase(path_buffer[0..path_len]);
    defer database.deinit();

    try database.exec("CREATE TEMP TABLE rewrites(n INTEGER);");
    try database.exec("CREATE TEMP TRIGGER count_rewrites AFTER UPDATE ON epg_programmes BEGIN INSERT INTO rewrites VALUES (1); END;");
    const rewrites = struct {
        fn count(db: Database) !i64 {
            const statement = try db.prepare("SELECT COUNT(*) FROM rewrites;");
            defer _ = c.sqlite3_finalize(statement);
            if (c.sqlite3_step(statement) != c.SQLITE_ROW) return error.DatabaseError;
            return c.sqlite3_column_int64(statement, 0);
        }
    }.count;

    var event = try testEvent(database, 7, "+1 hour", "+2 hours");
    event.title.setDvb("News");
    try std.testing.expectEqual(@as(u32, 1), try database.upsertBroadcastEitEvents(&.{event}));
    // The same event again: still in the guide, so still counted, but the
    // row is left alone.
    try std.testing.expectEqual(@as(u32, 1), try database.upsertBroadcastEitEvents(&.{event}));
    try std.testing.expectEqual(@as(i64, 0), try rewrites(database));

    event.title.setDvb("Weather");
    try std.testing.expectEqual(@as(u32, 1), try database.upsertBroadcastEitEvents(&.{event}));
    try std.testing.expectEqual(@as(i64, 1), try rewrites(database));
    const guide = try database.listGuide(null, "2000-01-01T00:00:00Z", "2999-01-01T00:00:00Z");
    defer {
        for (guide) |programme| programme.deinit(std.testing.allocator);
        std.testing.allocator.free(guide);
    }
    try std.testing.expectEqual(@as(usize, 1), guide.len);
    try std.testing.expectEqualStrings("Weather", guide[0].title);
}

test "broadcast EIT events upsert into the guide by DVB channel identity" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const database = try Database.init(std.testing.allocator, std.testing.io, path_buffer[0..path_len]);
    defer database.deinit();

    var services = try std.testing.allocator.alloc(psi.Service, 1);
    defer std.testing.allocator.free(services);
    services[0] = .{ .service_id = 0x2001, .pmt_pid = 0x0100, .logical_channel_number = 1 };
    @memcpy(services[0].name.bytes[0..7], "BBC One");
    services[0].name.len = 7;
    _ = try database.upsertDiscoveredServices(.{
        .frequency_hz = 482_000_000,
        .bandwidth_hz = 8_000_000,
        .delivery_system = "DVB-T",
        .name = "C22 BBC A",
    }, .{
        .network_id = 0x2333,
        .original_network_id = 0x2333,
        .transport_stream_id = 0x1001,
        .services = services,
    });

    var event = psi.EitEvent{
        .original_network_id = 0x2333,
        .transport_stream_id = 0x1001,
        .service_id = 0x2001,
        .event_id = 0x31,
        .table_id = 0x4e,
        .version = 1,
        .running_status = 4,
        .has_subtitles = true,
    };
    // Dated ahead deliberately: an ingest prunes programmes that have already
    // ended, so a fixed past date would be deleted as soon as it was written.
    @memcpy(event.start_at.bytes[0..20], "2099-07-26T20:00:00Z");
    event.start_at.len = 20;
    @memcpy(event.end_at.bytes[0..20], "2099-07-26T20:30:00Z");
    event.end_at.len = 20;
    @memcpy(event.title.bytes[0..4], "News");
    event.title.len = 4;
    @memcpy(event.description.bytes[0..9], "Headlines");
    event.description.len = 9;
    event.categories[0] = 2;
    event.category_count = 1;

    const count = try database.upsertBroadcastEitEvents(&.{event});
    try std.testing.expectEqual(@as(u32, 1), count);
    const guide = try database.listGuide("service-9011-4097-8193", "2099-07-26T19:00:00Z", "2099-07-26T21:00:00Z");
    defer {
        for (guide) |programme| programme.deinit(std.testing.allocator);
        std.testing.allocator.free(guide);
    }
    try std.testing.expectEqual(@as(usize, 1), guide.len);
    try std.testing.expectEqualStrings("BBC One", guide[0].channel_name);
    try std.testing.expectEqualStrings("News", guide[0].title);
    try std.testing.expectEqualStrings("[\"0x2\"]", guide[0].categories_json);
}

test "EIT CRIDs resolve against the channel's default authority and group a series" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const database = try Database.init(std.testing.allocator, std.testing.io, path_buffer[0..path_len]);
    defer database.deinit();

    var services = try std.testing.allocator.alloc(psi.Service, 1);
    defer std.testing.allocator.free(services);
    services[0] = .{ .service_id = 0x2001, .pmt_pid = 0x0100, .logical_channel_number = 1 };
    services[0].default_authority.set("fp.bbc.co.uk");
    _ = try database.upsertDiscoveredServices(.{
        .frequency_hz = 482_000_000,
        .bandwidth_hz = 8_000_000,
        .delivery_system = "DVB-T",
        .name = "C22 BBC A",
    }, .{
        .network_id = 0x2333,
        .original_network_id = 0x2333,
        .transport_stream_id = 0x1001,
        .services = services,
    });

    var events: [3]psi.EitEvent = undefined;
    const starts = [_][]const u8{ "2099-07-26T20:00:00Z", "2099-07-27T20:00:00Z", "2099-07-28T01:00:00Z" };
    const ends = [_][]const u8{ "2099-07-26T21:00:00Z", "2099-07-27T21:00:00Z", "2099-07-28T02:00:00Z" };
    const episodes = [_][]const u8{ "/E1", "/E2", "/E1" }; // the third repeats episode one
    for (&events, 0..) |*event, index| {
        event.* = .{
            .original_network_id = 0x2333,
            .transport_stream_id = 0x1001,
            .service_id = 0x2001,
            .event_id = @intCast(0x40 + index),
            .table_id = 0x50,
            .version = 1,
            .running_status = 1,
        };
        @memcpy(event.start_at.bytes[0..20], starts[index]);
        event.start_at.len = 20;
        @memcpy(event.end_at.bytes[0..20], ends[index]);
        event.end_at.len = 20;
        @memcpy(event.title.bytes[0..5], "Drama");
        event.title.len = 5;
        event.programme_crid.set(episodes[index]);
        event.series_crid.set("/S1");
    }
    try std.testing.expectEqual(@as(u32, 3), try database.upsertBroadcastEitEvents(&events));

    const from = "2099-01-01T00:00:00Z";
    const to = "2100-01-01T00:00:00Z";
    const series = try database.listGuideByCrid(.series, "crid://fp.bbc.co.uk/s1", from, to);
    defer {
        for (series) |programme| programme.deinit(std.testing.allocator);
        std.testing.allocator.free(series);
    }
    try std.testing.expectEqual(@as(usize, 3), series.len);
    try std.testing.expectEqualStrings("crid://fp.bbc.co.uk/e1", series[0].programme_crid);

    const showings = try database.listGuideByCrid(.programme, "crid://fp.bbc.co.uk/e1", from, to);
    defer {
        for (showings) |programme| programme.deinit(std.testing.allocator);
        std.testing.allocator.free(showings);
    }
    try std.testing.expectEqual(@as(usize, 2), showings.len);

    // A p/f re-delivery without the descriptor keeps the stored CRIDs.
    var bare = events[0];
    bare.programme_crid = .{};
    bare.series_crid = .{};
    _ = try database.upsertBroadcastEitEvents(&.{bare});
    const after = try database.listGuideByCrid(.series, "crid://fp.bbc.co.uk/s1", from, to);
    defer {
        for (after) |programme| programme.deinit(std.testing.allocator);
        std.testing.allocator.free(after);
    }
    try std.testing.expectEqual(@as(usize, 3), after.len);
}

test "the guide's last success and failure can be read back" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const database = try Database.init(std.testing.allocator, std.testing.io, path_buffer[0..path_len]);
    defer database.deinit();
    try std.testing.expectEqual(@as(?i64, null), try database.epgLastSuccess());
    try std.testing.expect(!try database.epgLastRefreshFailed());
    try database.recordEpgRefreshError("DeviceBusy");
    try std.testing.expect(try database.epgLastRefreshFailed());
    try database.exec("UPDATE epg_sources SET last_success_at = '2026-11-28 12:09:03', last_error = NULL WHERE id = 'broadcast-eit';");
    try std.testing.expectEqual(@as(?i64, 1795867743), try database.epgLastSuccess());
    try std.testing.expect(!try database.epgLastRefreshFailed());
}

test "a whole segment removes upcoming programmes it does not contain, and nothing else" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const database = try testGuideDatabase(path_buffer[0..path_len]);
    defer database.deinit();

    // Two days ahead, 06:00: segment 18 counted from today's midnight.
    var events: [5]psi.EitEvent = undefined;
    const offsets = [_][]const u8{ "+6 hours", "+7 hours", "+8 hours", "+9 hours", "-1 hours" };
    const statement = try database.prepare("SELECT strftime('%Y-%m-%dT%H:%M:%SZ', 'now', 'start of day', '+2 days', ?), CAST(strftime('%s', 'now', 'start of day', '+2 days', ?) AS INTEGER);");
    defer _ = c.sqlite3_finalize(statement);
    var starts: [5]i64 = undefined;
    for (&events, &starts, offsets, 1..) |*event, *start, offset, id| {
        event.* = try testEvent(database, @intCast(id), "+2 days", "+4 days");
        try bindText(statement, 1, offset);
        try bindText(statement, 2, offset);
        if (c.sqlite3_step(statement) != c.SQLITE_ROW) return error.DatabaseError;
        event.start_at.set(std.mem.span(c.sqlite3_column_text(statement, 0) orelse return error.DatabaseError));
        start.* = c.sqlite3_column_int64(statement, 1);
        event.title.setDvb("Programme");
        try resetStatement(statement);
    }
    try std.testing.expectEqual(@as(u32, 5), try database.upsertBroadcastEitEvents(&events));
    // On air now: no longer broadcast in its segment, but still worth showing.
    var on_air = try testEvent(database, 9, "-1 hours", "+1 hours");
    on_air.title.setDvb("On air");
    _ = try database.upsertBroadcastEitEvents(&.{on_air});

    const service = psi.EitSchedule.ServiceKey{ .original_network_id = 9018, .transport_stream_id = 4175, .service_id = 4287 };
    // The segment from 06:00 now holds event 1, and event 3 an hour earlier.
    const showings = [_]psi.EitSchedule.Showing{ .{ .event_id = 1, .start = starts[0] }, .{ .event_id = 3, .start = starts[1] } };
    const on_air_segment = @divFloor(std.Io.Clock.real.now(std.testing.io).toSeconds() - 3600, 10_800) * 10_800;
    const removed = try database.removeDroppedProgrammes(&.{
        .{ .service = service, .start = starts[0], .showings = &showings },
        .{ .service = service, .start = on_air_segment, .showings = &.{} },
        // Same hours, different service.
        .{ .service = .{ .original_network_id = 9018, .transport_stream_id = 4175, .service_id = 1 }, .start = starts[3], .showings = &.{} },
    });
    try std.testing.expectEqual(@as(u32, 2), removed); // events 2 and 3 at their old times
    try std.testing.expectEqual(@as(u32, 4), try database.epgProgrammeCount());
}

test "a guide grab teaches a channel its CRID authority" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const database = try testGuideDatabase(path_buffer[0..path_len]);
    defer database.deinit();
    var event = try testEvent(database, 1, "+1 hours", "+2 hours");
    event.title.setDvb("Programme");
    event.programme_crid.set("/1QPO2");
    _ = try database.upsertBroadcastEitEvents(&.{event});
    const count = "SELECT COUNT(*) FROM epg_programmes WHERE programme_crid = 'crid://fp.bbc.co.uk/1qpo2';";
    for ([_]c_int{ 0, 1 }) |expected| {
        const statement = try database.prepare(count);
        defer _ = c.sqlite3_finalize(statement);
        try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(statement));
        try std.testing.expectEqual(expected, c.sqlite3_column_int(statement, 0));
        var authority: psi.Crid = .{};
        authority.set("fp.bbc.co.uk");
        try database.setDefaultAuthorities(&.{.{ .service = .{ .original_network_id = 9018, .transport_stream_id = 4175, .service_id = 4287 }, .authority = authority }});
        _ = try database.upsertBroadcastEitEvents(&.{event});
    }
}
