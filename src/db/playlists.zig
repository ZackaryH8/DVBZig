//! Operator-defined playlists.

const std = @import("std");
const c = @import("sqlite.zig");
const Database = @import("Database.zig");
const bindInt = @import("statement.zig").bindInt;
const bindOptionalInt = @import("statement.zig").bindOptionalInt;
const bindText = @import("statement.zig").bindText;
const columnOptionalU32 = @import("statement.zig").columnOptionalU32;
const columnTextAlloc = @import("statement.zig").columnTextAlloc;
const resetStatement = @import("statement.zig").resetStatement;
const testGuideDatabase = @import("test_fixtures.zig").testGuideDatabase;

pub const PlaylistKind = enum {
    /// Membership is recomputed from the filter columns on every request.
    rules,
    /// Membership is the explicit `playlist_channels` list.
    manual,

    pub fn parse(value: []const u8) ?PlaylistKind {
        return std.meta.stringToEnum(PlaylistKind, value);
    }
};

pub const PlaylistNumbering = enum {
    /// Each service keeps its broadcast LCN.
    broadcast,
    /// Numbers count up from `number_start` in playlist order.
    sequential,

    pub fn parse(value: []const u8) ?PlaylistNumbering {
        return std.meta.stringToEnum(PlaylistNumbering, value);
    }
};

pub const PlaylistMember = struct {
    channel_id: []const u8,
    /// An operator-chosen number for this entry, overriding the numbering mode.
    number: ?u32 = null,
};

/// The editable part of a playlist: everything but its identity and position.
pub const PlaylistInput = struct {
    slug: []const u8,
    name: []const u8,
    kind: PlaylistKind = .manual,
    numbering: PlaylistNumbering = .broadcast,
    number_start: u32 = 1,
    include_sd: bool = true,
    include_hd: bool = true,
    include_radio: bool = false,
    lcn_from: ?u32 = null,
    lcn_to: ?u32 = null,
    match_text: []const u8 = "",
    /// Only meaningful for a manual playlist; ignored and cleared otherwise.
    members: []const PlaylistMember = &.{},
};

/// A stored playlist. Strings and members belong to the allocator passed to
/// `listPlaylists`, which is expected to be a request arena.
pub const Playlist = struct {
    id: u32,
    position: u32,
    input: PlaylistInput,
};

// ---- playlists -----------------------------------------------------

/// Every stored playlist in display order, members included. Everything
/// returned is allocated from `allocator`.
pub fn listPlaylists(self: Database, allocator: std.mem.Allocator) ![]Playlist {
    var result: std.ArrayList(Playlist) = .empty;
    {
        const statement = try self.prepare(
            "SELECT id, position, slug, name, kind, numbering, number_start, include_sd, include_hd, include_radio, " ++
                "lcn_from, lcn_to, match_text FROM playlists ORDER BY position, id;",
        );
        defer _ = c.sqlite3_finalize(statement);
        while (true) {
            const status = c.sqlite3_step(statement);
            if (status == c.SQLITE_DONE) break;
            if (status != c.SQLITE_ROW) return error.DatabaseError;
            try result.append(allocator, .{
                .id = @intCast(c.sqlite3_column_int(statement, 0)),
                .position = @intCast(c.sqlite3_column_int(statement, 1)),
                .input = .{
                    .slug = try columnTextAlloc(allocator, statement, 2),
                    .name = try columnTextAlloc(allocator, statement, 3),
                    .kind = PlaylistKind.parse(std.mem.span(c.sqlite3_column_text(statement, 4) orelse return error.DatabaseError)) orelse .manual,
                    .numbering = PlaylistNumbering.parse(std.mem.span(c.sqlite3_column_text(statement, 5) orelse return error.DatabaseError)) orelse .broadcast,
                    .number_start = @intCast(c.sqlite3_column_int(statement, 6)),
                    .include_sd = c.sqlite3_column_int(statement, 7) != 0,
                    .include_hd = c.sqlite3_column_int(statement, 8) != 0,
                    .include_radio = c.sqlite3_column_int(statement, 9) != 0,
                    .lcn_from = columnOptionalU32(statement, 10),
                    .lcn_to = columnOptionalU32(statement, 11),
                    .match_text = try columnTextAlloc(allocator, statement, 12),
                },
            });
        }
    }
    const statement = try self.prepare("SELECT channel_id, number FROM playlist_channels WHERE playlist_id = ? ORDER BY position;");
    defer _ = c.sqlite3_finalize(statement);
    for (result.items) |*playlist| {
        try resetStatement(statement);
        try bindInt(statement, 1, playlist.id);
        var members: std.ArrayList(PlaylistMember) = .empty;
        while (true) {
            const status = c.sqlite3_step(statement);
            if (status == c.SQLITE_DONE) break;
            if (status != c.SQLITE_ROW) return error.DatabaseError;
            try members.append(allocator, .{
                .channel_id = try columnTextAlloc(allocator, statement, 0),
                .number = columnOptionalU32(statement, 1),
            });
        }
        playlist.input.members = try members.toOwnedSlice(allocator);
    }
    return result.toOwnedSlice(allocator);
}

/// Store a new playlist after every existing one. `error.Duplicate` means
/// the slug is already in use.
pub fn createPlaylist(self: Database, input: PlaylistInput) !u32 {
    try self.exec("BEGIN IMMEDIATE;");
    errdefer self.exec("ROLLBACK;") catch {};
    const id = blk: {
        const statement = try self.prepare(
            "INSERT INTO playlists(slug, name, kind, numbering, number_start, include_sd, include_hd, include_radio, lcn_from, lcn_to, match_text, position) " ++
                "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, (SELECT COALESCE(MAX(position), -1) + 1 FROM playlists)) RETURNING id;",
        );
        defer _ = c.sqlite3_finalize(statement);
        try bindPlaylistFields(statement, input);
        const status = c.sqlite3_step(statement);
        if (status == c.SQLITE_CONSTRAINT) return error.Duplicate;
        if (status != c.SQLITE_ROW) return error.DatabaseError;
        break :blk @as(u32, @intCast(c.sqlite3_column_int(statement, 0)));
    };
    try replacePlaylistMembers(self, id, input);
    try self.exec("COMMIT;");
    return id;
}

/// Replace a playlist's definition and members. Returns false when no
/// playlist has that id.
pub fn updatePlaylist(self: Database, id: u32, input: PlaylistInput) !bool {
    try self.exec("BEGIN IMMEDIATE;");
    errdefer self.exec("ROLLBACK;") catch {};
    {
        const statement = try self.prepare(
            "UPDATE playlists SET slug = ?, name = ?, kind = ?, numbering = ?, number_start = ?, include_sd = ?, include_hd = ?, " ++
                "include_radio = ?, lcn_from = ?, lcn_to = ?, match_text = ?, updated_at = CURRENT_TIMESTAMP WHERE id = ?;",
        );
        defer _ = c.sqlite3_finalize(statement);
        try bindPlaylistFields(statement, input);
        try bindInt(statement, 12, id);
        const status = c.sqlite3_step(statement);
        if (status == c.SQLITE_CONSTRAINT) return error.Duplicate;
        if (status != c.SQLITE_DONE) return error.DatabaseError;
        if (c.sqlite3_changes(self.handle) == 0) {
            try self.exec("ROLLBACK;");
            return false;
        }
    }
    try replacePlaylistMembers(self, id, input);
    try self.exec("COMMIT;");
    return true;
}

pub fn deletePlaylist(self: Database, id: u32) !bool {
    const statement = try self.prepare("DELETE FROM playlists WHERE id = ?;");
    defer _ = c.sqlite3_finalize(statement);
    try bindInt(statement, 1, id);
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
    return c.sqlite3_changes(self.handle) > 0;
}

/// Put playlists in the given order. Ids not listed keep their relative
/// order after the listed ones; unknown ids are ignored.
pub fn reorderPlaylists(self: Database, ids: []const u32) !void {
    try self.exec("BEGIN IMMEDIATE;");
    errdefer self.exec("ROLLBACK;") catch {};
    {
        const shift = try self.prepare("UPDATE playlists SET position = position + ?;");
        defer _ = c.sqlite3_finalize(shift);
        try bindInt(shift, 1, @intCast(ids.len));
        if (c.sqlite3_step(shift) != c.SQLITE_DONE) return error.DatabaseError;
    }
    const statement = try self.prepare("UPDATE playlists SET position = ? WHERE id = ?;");
    defer _ = c.sqlite3_finalize(statement);
    for (ids, 0..) |id, index| {
        try resetStatement(statement);
        try bindInt(statement, 1, @intCast(index));
        try bindInt(statement, 2, id);
        if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
    }
    try self.exec("COMMIT;");
}

/// The playlist the root export paths serve, or null for the built-in
/// Freeview lineup.
pub fn defaultPlaylistId(self: Database) !?u32 {
    const statement = try self.prepare("SELECT default_playlist_id FROM app_settings WHERE id = 1;");
    defer _ = c.sqlite3_finalize(statement);
    if (c.sqlite3_step(statement) != c.SQLITE_ROW) return null;
    return columnOptionalU32(statement, 0);
}

/// Returns false when `id` names no playlist; the stored choice is then
/// left alone.
pub fn setDefaultPlaylist(self: Database, id: ?u32) !bool {
    if (id) |value| {
        const statement = try self.prepare("SELECT 1 FROM playlists WHERE id = ?;");
        defer _ = c.sqlite3_finalize(statement);
        try bindInt(statement, 1, value);
        if (c.sqlite3_step(statement) != c.SQLITE_ROW) return false;
    }
    const statement = try self.prepare("UPDATE app_settings SET default_playlist_id = ?, updated_at = CURRENT_TIMESTAMP WHERE id = 1;");
    defer _ = c.sqlite3_finalize(statement);
    try bindOptionalInt(statement, 1, id);
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
    return true;
}

pub fn replacePlaylistMembers(self: Database, id: u32, input: PlaylistInput) !void {
    {
        const statement = try self.prepare("DELETE FROM playlist_channels WHERE playlist_id = ?;");
        defer _ = c.sqlite3_finalize(statement);
        try bindInt(statement, 1, id);
        if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
    }
    if (input.kind != .manual) return;
    const statement = try self.prepare("INSERT INTO playlist_channels(playlist_id, channel_id, position, number) VALUES (?, ?, ?, ?);");
    defer _ = c.sqlite3_finalize(statement);
    for (input.members, 0..) |member, index| {
        try resetStatement(statement);
        try bindInt(statement, 1, id);
        try bindText(statement, 2, member.channel_id);
        try bindInt(statement, 3, @intCast(index));
        try bindOptionalInt(statement, 4, member.number);
        const status = c.sqlite3_step(statement);
        // The same service twice, or one the catalogue does not hold.
        if (status == c.SQLITE_CONSTRAINT) return error.InvalidState;
        if (status != c.SQLITE_DONE) return error.DatabaseError;
    }
}

fn bindPlaylistFields(statement: *c.sqlite3_stmt, input: PlaylistInput) !void {
    try bindText(statement, 1, input.slug);
    try bindText(statement, 2, input.name);
    try bindText(statement, 3, @tagName(input.kind));
    try bindText(statement, 4, @tagName(input.numbering));
    try bindInt(statement, 5, input.number_start);
    try bindInt(statement, 6, @intFromBool(input.include_sd));
    try bindInt(statement, 7, @intFromBool(input.include_hd));
    try bindInt(statement, 8, @intFromBool(input.include_radio));
    try bindOptionalInt(statement, 9, input.lcn_from);
    try bindOptionalInt(statement, 10, input.lcn_to);
    try bindText(statement, 11, input.match_text);
}

test "playlists round-trip, keep slugs unique, and release the default on delete" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const database = try testGuideDatabase(path_buffer[0..path_len]);
    defer database.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const members = [_]PlaylistMember{.{ .channel_id = "service-9018-4175-4287", .number = 5 }};
    const kids = try database.createPlaylist(.{ .slug = "kids", .name = "Kids", .members = &members });
    const hd = try database.createPlaylist(.{ .slug = "hd", .name = "HD", .kind = .rules, .include_sd = false });
    try std.testing.expectError(error.Duplicate, database.createPlaylist(.{ .slug = "kids", .name = "Again" }));
    // A member the catalogue does not hold is refused by the foreign key.
    const unknown = [_]PlaylistMember{.{ .channel_id = "service-1-2-3" }};
    try std.testing.expectError(error.InvalidState, database.createPlaylist(.{ .slug = "bad", .name = "Bad", .members = &unknown }));

    var stored = try database.listPlaylists(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), stored.len);
    try std.testing.expectEqualStrings("kids", stored[0].input.slug);
    try std.testing.expectEqual(@as(?u32, 5), stored[0].input.members[0].number);
    try std.testing.expectEqual(PlaylistKind.rules, stored[1].input.kind);
    try std.testing.expectEqual(@as(usize, 0), stored[1].input.members.len);

    try database.reorderPlaylists(&.{ hd, kids });
    stored = try database.listPlaylists(arena.allocator());
    try std.testing.expectEqualStrings("hd", stored[0].input.slug);

    try std.testing.expect(try database.updatePlaylist(kids, .{ .slug = "children", .name = "Children" }));
    try std.testing.expect(!try database.updatePlaylist(9999, .{ .slug = "x", .name = "X" }));

    try std.testing.expect(!try database.setDefaultPlaylist(9999));
    try std.testing.expect(try database.setDefaultPlaylist(kids));
    try std.testing.expectEqual(@as(?u32, kids), try database.defaultPlaylistId());
    try std.testing.expect(try database.deletePlaylist(kids));
    try std.testing.expectEqual(@as(?u32, null), try database.defaultPlaylistId());
}
