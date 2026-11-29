const std = @import("std");
const httpz = @import("httpz");
const app_module = @import("../app.zig");
const App = app_module.App;
const logos = @import("../../logos.zig");
const reply = @import("../response.zig");
const trusted_network = @import("../trusted_network.zig");

/// Channel logos, at `/logos/<channel id>`.
///
/// The M3U and XMLTV exports link here, so the route shares their
/// trusted-network boundary: Plex and IPTV players fetch logos with no browser
/// session. It is a media route, so it runs beside streams rather than behind
/// the API lock, and touches the database only to read the channel's names
/// for the picon lookup.
pub fn register(router: anytype) void {
    router.get("/logos/:channel_id", logo, .{ .data = app_module.media });
}

fn logo(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    if (!trusted_network.allows(app, req)) {
        app.noteMediaRejected(req);
        reply.json(res, 403, "{\"error\":\"logo access is limited to DVBZIG_TRUSTED_NETWORKS\"}");
        return;
    }
    const channel_id = req.param("channel_id") orelse "";
    if (!logos.validChannelId(channel_id)) return notFound(res);
    const names = blk: {
        const media = app.acquireMediaDb();
        defer media.release();
        break :blk try media.db.channelNames(channel_id) orelse return notFound(res);
    };
    defer names.deinit(app.allocator);
    const found = try logos.read(app.io, res.arena, app.settings.data_dir, channel_id, &.{ names.name, names.broadcast_name }) orelse return notFound(res);
    res.status = 200;
    res.header("Content-Type", found.format.contentType());
    // Logos change rarely, but an operator replacing one should see it
    // within minutes rather than after a client's cache expires.
    res.header("Cache-Control", "public, max-age=300");
    res.header("X-Content-Type-Options", "nosniff");
    res.body = found.bytes;
}

fn notFound(res: *httpz.Response) void {
    reply.json(res, 404, "{\"error\":\"no logo for this channel\"}");
}
