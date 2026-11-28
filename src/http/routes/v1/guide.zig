const httpz = @import("httpz");
const render = @import("../../json.zig");
const database = @import("../../../db.zig");
const App = @import("../../app.zig").App;
const guard = @import("../../middleware.zig");
const reply = @import("../../response.zig");

/// The EPG surface.  `/channels/:channel_id/guide` is registered by the
/// channels router but shares `forChannel` so both render identically.
pub fn register(router: anytype) void {
    router.get("/guide", all, .{});
    router.get("/epg/sources", sources, .{});
}

fn all(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return forChannel(app, req, res, null);
}

pub fn forChannel(app: *App, req: *httpz.Request, res: *httpz.Response, channel_id: ?[]const u8) !void {
    _ = guard.requireUser(app, req, res) orelse return;
    const query = try req.query();
    const from = query.get("from") orelse "1970-01-01T00:00:00Z";
    const to = query.get("to") orelse "9999-12-31T23:59:59Z";
    if (!guard.validGuideTimestamp(from) or !guard.validGuideTimestamp(to)) {
        reply.json(res, 400, "{\"error\":\"guide range must use RFC3339 UTC timestamps\"}");
        return;
    }
    // `?series_crid=` lists every episode of a series and `?programme_crid=`
    // every showing of one episode, across channels.
    const crid_query: ?struct { kind: database.Database.CridKind, value: []const u8 } =
        if (query.get("series_crid")) |value| .{ .kind = .series, .value = value } else if (query.get("programme_crid")) |value| .{ .kind = .programme, .value = value } else null;
    if (crid_query) |crid| {
        if (channel_id != null or crid.value.len == 0 or crid.value.len > 160) {
            reply.json(res, 400, "{\"error\":\"a CRID query takes one non-empty crid:// value and no channel\"}");
            return;
        }
    }
    const programmes = if (crid_query) |crid|
        try app.db.listGuideByCrid(crid.kind, crid.value, from, to)
    else
        try app.db.listGuide(channel_id, from, to);
    defer {
        for (programmes) |programme| programme.deinit(app.allocator);
        app.allocator.free(programmes);
    }
    reply.json(res, 200, try render.guide(res.arena, programmes));
}

fn sources(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireUser(app, req, res) orelse return;
    const list = try app.db.listEpgSources();
    defer {
        for (list) |source| source.deinit(app.allocator);
        app.allocator.free(list);
    }
    reply.json(res, 200, try render.epgSources(res.arena, list));
}
