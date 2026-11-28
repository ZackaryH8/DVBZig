const std = @import("std");
const httpz = @import("httpz");
const db = @import("../../../db.zig");
const playlists = @import("../../../playlists.zig");
const render = @import("../../json.zig");
const App = @import("../../app.zig").App;
const guard = @import("../../middleware.zig");
const reply = @import("../../response.zig");
const exports = @import("../exports.zig");

/// Operator playlists. Reads are open to any signed-in user; changes are
/// administrator-only, because they change what Plex and every player sees.
///
/// Every write answers with the full list, resolved, so the console never has
/// to guess which numbers a change produced.
pub fn register(router: anytype) void {
    router.get("/playlists", list, .{});
    router.post("/playlists", create, .{});
    router.put("/playlists/order", reorder, .{});
    router.put("/playlists/default", setDefault, .{});
    router.put("/playlists/:playlist_id", update, .{});
    router.delete("/playlists/:playlist_id", remove, .{});
}

const MemberPayload = struct {
    channel_id: []const u8,
    number: ?u32 = null,
};

const PlaylistPayload = struct {
    slug: ?[]const u8 = null,
    name: []const u8 = "",
    kind: []const u8 = "manual",
    numbering: []const u8 = "broadcast",
    number_start: u32 = 1,
    include_sd: bool = true,
    include_hd: bool = true,
    include_radio: bool = false,
    lcn_from: ?u32 = null,
    lcn_to: ?u32 = null,
    match_text: []const u8 = "",
    members: []const MemberPayload = &.{},
};

fn parseBody(comptime T: type, req: *httpz.Request) ?T {
    const body = req.body() orelse return null;
    // The console sends back the objects it was given, which carry read-only
    // fields such as `id` and `items`.
    return std.json.parseFromSliceLeaky(T, req.arena, body, .{ .ignore_unknown_fields = true }) catch null;
}

fn list(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireUser(app, req, res) orelse return;
    try send(app, res, 200);
}

fn create(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireAdmin(app, req, res) orelse return;
    const input = try validated(app, req, res) orelse return;
    _ = app.db.createPlaylist(input) catch |err| return storeFailed(res, err);
    exports.invalidateGuide(app);
    try send(app, res, 201);
}

fn update(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireAdmin(app, req, res) orelse return;
    const id = playlistId(req) orelse {
        reply.json(res, 404, "{\"error\":\"playlist was not found\"}");
        return;
    };
    const input = try validated(app, req, res) orelse return;
    const found = app.db.updatePlaylist(id, input) catch |err| return storeFailed(res, err);
    if (!found) {
        reply.json(res, 404, "{\"error\":\"playlist was not found\"}");
        return;
    }
    exports.invalidateGuide(app);
    try send(app, res, 200);
}

fn remove(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireAdmin(app, req, res) orelse return;
    const id = playlistId(req) orelse {
        reply.json(res, 404, "{\"error\":\"playlist was not found\"}");
        return;
    };
    if (!try app.db.deletePlaylist(id)) {
        reply.json(res, 404, "{\"error\":\"playlist was not found\"}");
        return;
    }
    exports.invalidateGuide(app);
    try send(app, res, 200);
}

fn reorder(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireAdmin(app, req, res) orelse return;
    const payload = parseBody(struct { ids: []const u32 }, req) orelse {
        reply.json(res, 400, "{\"error\":\"send the playlist ids in their new order\"}");
        return;
    };
    try app.db.reorderPlaylists(payload.ids);
    try send(app, res, 200);
}

/// Choose the playlist the root export paths and Plex serve. `null` is the
/// built-in Freeview lineup.
fn setDefault(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireAdmin(app, req, res) orelse return;
    const payload = parseBody(struct { playlist_id: ?u32 = null }, req) orelse {
        reply.json(res, 400, "{\"error\":\"send a playlist id, or null for the Freeview lineup\"}");
        return;
    };
    if (!try app.db.setDefaultPlaylist(payload.playlist_id)) {
        reply.json(res, 404, "{\"error\":\"playlist was not found\"}");
        return;
    }
    exports.invalidateGuide(app);
    try send(app, res, 200);
}

fn playlistId(req: *httpz.Request) ?u32 {
    const raw = req.param("playlist_id") orelse return null;
    return std.fmt.parseInt(u32, raw, 10) catch null;
}

fn storeFailed(res: *httpz.Response, err: anyerror) !void {
    switch (err) {
        error.Duplicate => reply.json(res, 409, "{\"error\":\"another playlist already uses that web address\"}"),
        error.InvalidState => reply.json(res, 400, "{\"error\":\"a playlist cannot list the same channel twice\"}"),
        else => return err,
    }
}

/// Checks a payload and turns it into storable input, or answers the request
/// with what is wrong and returns null.
fn validated(app: *App, req: *httpz.Request, res: *httpz.Response) !?db.PlaylistInput {
    const payload = parseBody(PlaylistPayload, req) orelse {
        reply.json(res, 400, "{\"error\":\"invalid playlist payload\"}");
        return null;
    };
    const name = std.mem.trim(u8, payload.name, " \t\r\n");
    if (name.len == 0 or name.len > playlists.max_name_len or std.mem.indexOfAny(u8, name, "\r\n\"") != null) {
        reply.json(res, 400, "{\"error\":\"give the playlist a name of up to 60 characters, without quotes\"}");
        return null;
    }
    const slug = if (payload.slug) |given| if (given.len > 0) given else try slugify(req.arena, name) else try slugify(req.arena, name);
    if (!playlists.validSlug(slug)) {
        reply.json(res, 400, "{\"error\":\"the web address may use lowercase letters, digits and hyphens, and cannot be 'freeview'\"}");
        return null;
    }
    const kind = db.PlaylistKind.parse(payload.kind) orelse {
        reply.json(res, 400, "{\"error\":\"kind must be rules or manual\"}");
        return null;
    };
    const numbering = db.PlaylistNumbering.parse(payload.numbering) orelse {
        reply.json(res, 400, "{\"error\":\"numbering must be broadcast or sequential\"}");
        return null;
    };
    if (payload.number_start < 1 or payload.number_start > playlists.max_number) {
        reply.json(res, 400, "{\"error\":\"numbers must start between 1 and 9999\"}");
        return null;
    }
    if (payload.lcn_from) |from| if (from > playlists.max_number) return badRange(res);
    if (payload.lcn_to) |to| if (to > playlists.max_number) return badRange(res);
    if (payload.lcn_from != null and payload.lcn_to != null and payload.lcn_from.? > payload.lcn_to.?) return badRange(res);
    const match_text = std.mem.trim(u8, payload.match_text, " \t");
    if (match_text.len > 60) {
        reply.json(res, 400, "{\"error\":\"the name match is limited to 60 characters\"}");
        return null;
    }
    if (kind == .rules and !payload.include_sd and !payload.include_hd and !payload.include_radio) {
        reply.json(res, 400, "{\"error\":\"choose at least one of SD, HD or radio\"}");
        return null;
    }

    var members: []db.PlaylistMember = &.{};
    if (kind == .manual) {
        if (payload.members.len > playlists.max_members) {
            reply.json(res, 400, "{\"error\":\"a playlist holds at most 2000 channels\"}");
            return null;
        }
        const catalogue = try app.db.listChannels();
        defer {
            for (catalogue) |channel| channel.deinit(app.allocator);
            app.allocator.free(catalogue);
        }
        var known = std.StringHashMap(void).init(req.arena);
        for (catalogue) |channel| try known.put(channel.id, {});
        var seen = std.StringHashMap(void).init(req.arena);
        members = try req.arena.alloc(db.PlaylistMember, payload.members.len);
        for (payload.members, members) |member, *out| {
            if (!known.contains(member.channel_id)) {
                reply.json(res, 400, "{\"error\":\"a listed channel is not in the catalogue\"}");
                return null;
            }
            if ((try seen.fetchPut(member.channel_id, {})) != null) {
                reply.json(res, 400, "{\"error\":\"a playlist cannot list the same channel twice\"}");
                return null;
            }
            if (member.number) |number| if (number < 1 or number > playlists.max_number) {
                reply.json(res, 400, "{\"error\":\"channel numbers must be between 1 and 9999\"}");
                return null;
            };
            out.* = .{ .channel_id = member.channel_id, .number = member.number };
        }
    }
    return .{
        .slug = slug,
        .name = name,
        .kind = kind,
        .numbering = numbering,
        .number_start = payload.number_start,
        .include_sd = payload.include_sd,
        .include_hd = payload.include_hd,
        .include_radio = payload.include_radio,
        .lcn_from = payload.lcn_from,
        .lcn_to = payload.lcn_to,
        .match_text = match_text,
        .members = members,
    };
}

fn badRange(res: *httpz.Response) ?db.PlaylistInput {
    reply.json(res, 400, "{\"error\":\"the channel number range must run from a lower to a higher number, up to 9999\"}");
    return null;
}

/// "Kids & Family" becomes "kids-family".
pub fn slugify(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var pending_hyphen = false;
    for (name) |byte| {
        const lower = std.ascii.toLower(byte);
        if (std.ascii.isAlphanumeric(lower)) {
            if (pending_hyphen and out.items.len > 0) try out.append(allocator, '-');
            pending_hyphen = false;
            if (out.items.len >= playlists.max_slug_len) break;
            try out.append(allocator, lower);
        } else pending_hyphen = true;
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == '-') _ = out.pop();
    return out.toOwnedSlice(allocator);
}

fn send(app: *App, res: *httpz.Response, status: u16) !void {
    const arena = res.arena;
    const owned = try app.db.listChannels();
    defer {
        for (owned) |channel| channel.deinit(app.allocator);
        app.allocator.free(owned);
    }
    const plan = try app.selectedScanPlan();
    const stored = try app.db.listPlaylists(arena);
    const builtin = try playlists.builtin(arena, owned, &plan);
    const default_id = try app.db.defaultPlaylistId();

    var out = std.Io.Writer.Allocating.init(arena);
    const writer = &out.writer;
    try writer.writeAll("{\"default_playlist_id\":");
    if (default_id) |id| try writer.print("{d}", .{id}) else try writer.writeAll("null");
    try writer.writeAll(",\"builtin\":{\"slug\":");
    try render.writeString(writer, playlists.builtin_slug);
    try writer.writeAll(",\"name\":");
    try render.writeString(writer, playlists.builtin_name);
    try writer.print(",\"channel_count\":{d}}},\"playlists\":[", .{builtin.items.len});
    for (stored, 0..) |playlist, index| {
        if (index > 0) try writer.writeAll(",");
        const input = playlist.input;
        const published = try playlists.build(arena, owned, &plan, playlist);
        try writer.print("{{\"id\":{d},\"position\":{d},\"slug\":", .{ playlist.id, playlist.position });
        try render.writeString(writer, input.slug);
        try writer.writeAll(",\"name\":");
        try render.writeString(writer, input.name);
        try writer.print(",\"kind\":\"{s}\",\"numbering\":\"{s}\",\"number_start\":{d},\"include_sd\":{},\"include_hd\":{},\"include_radio\":{}", .{
            @tagName(input.kind), @tagName(input.numbering), input.number_start, input.include_sd, input.include_hd, input.include_radio,
        });
        try writer.writeAll(",\"lcn_from\":");
        try writeOptional(writer, input.lcn_from);
        try writer.writeAll(",\"lcn_to\":");
        try writeOptional(writer, input.lcn_to);
        try writer.writeAll(",\"match_text\":");
        try render.writeString(writer, input.match_text);
        try writer.writeAll(",\"members\":[");
        for (input.members, 0..) |member, position| {
            if (position > 0) try writer.writeAll(",");
            try writer.writeAll("{\"channel_id\":");
            try render.writeString(writer, member.channel_id);
            try writer.writeAll(",\"number\":");
            try writeOptional(writer, member.number);
            try writer.writeAll("}");
        }
        try writer.writeAll("],\"items\":[");
        for (published.items, 0..) |item, position| {
            if (position > 0) try writer.writeAll(",");
            try writer.writeAll("{\"channel_id\":");
            try render.writeString(writer, item.channel.id);
            try writer.print(",\"number\":{d},\"renumbered\":{}}}", .{ item.number, item.renumbered });
        }
        try writer.writeAll("]}");
    }
    try writer.writeAll("]}");
    reply.json(res, status, writer.buffered());
}

fn writeOptional(writer: anytype, value: ?u32) !void {
    if (value) |number| try writer.print("{d}", .{number}) else try writer.writeAll("null");
}

test "playlist names become web addresses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("kids-family", try slugify(arena.allocator(), "Kids & Family"));
    try std.testing.expectEqualStrings("bbc-hd", try slugify(arena.allocator(), "  BBC -- HD!! "));
    try std.testing.expectEqualStrings("", try slugify(arena.allocator(), "***"));
}
