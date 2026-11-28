const httpz = @import("httpz");
const render = @import("../../json.zig");
const app_module = @import("../../app.zig");
const App = app_module.App;
const guard = @import("../../middleware.zig");
const guide = @import("guide.zig");
const reply = @import("../../response.zig");
const stream_session = @import("../../stream_session.zig");
const exports = @import("../exports.zig");

/// Everything under `/channels`.  The stream endpoint keeps its own boundary:
/// see `stream_session` for why it is trusted-network rather than session
/// authenticated.
pub fn register(router: anytype) void {
    router.get("/channels", list, .{});
    router.get("/channels/:channel_id/guide", channelGuide, .{});
    router.get("/channels/:channel_id/stream", stream_session.open, .{ .data = app_module.media });
    router.head("/channels/:channel_id/stream", stream_session.head, .{ .data = app_module.media });
    router.put("/channels/:channel_id/hidden", hide, .{});
    router.delete("/channels/:channel_id/hidden", unhide, .{});
    router.put("/channels/:channel_id/preferred", setPreferred, .{});
    router.delete("/channels/:channel_id/preferred", clearPreferred, .{});
}

fn list(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireUser(app, req, res) orelse return;
    const catalogue = try app.db.listChannels();
    defer {
        for (catalogue) |channel| channel.deinit(app.allocator);
        app.allocator.free(catalogue);
    }
    reply.json(res, 200, try render.channels(res.arena, catalogue));
}

fn channelGuide(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return guide.forChannel(app, req, res, req.param("channel_id"));
}

/// Choose which received variant of a shared LCN an exported lineup publishes.
/// This does not hide the other variants: the catalogue keeps every service
/// received from every configured transmitter, which is the point of scanning
/// more than one site.
fn setPreferred(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireAdmin(app, req, res) orelse return;
    const channel_id = req.param("channel_id") orelse {
        reply.json(res, 400, "{\"error\":\"invalid channel id\"}");
        return;
    };
    const updated = app.db.setPreferredRegion(channel_id) catch |err| switch (err) {
        error.InvalidState => {
            reply.json(res, 409, "{\"error\":\"channel has no logical channel number to prefer\"}");
            return;
        },
        else => return err,
    };
    if (!updated) {
        reply.json(res, 404, "{\"error\":\"channel was not found\"}");
        return;
    }
    exports.invalidateGuide(app);
    reply.json(res, 200, "{\"ok\":true}");
}

fn clearPreferred(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireAdmin(app, req, res) orelse return;
    const channel_id = req.param("channel_id") orelse {
        reply.json(res, 400, "{\"error\":\"invalid channel id\"}");
        return;
    };
    if (!try app.db.clearPreferredRegion(channel_id)) {
        reply.json(res, 404, "{\"error\":\"channel was not found\"}");
        return;
    }
    exports.invalidateGuide(app);
    reply.json(res, 200, "{\"ok\":true}");
}

/// Leave a received service out of every exported lineup (or put it back).
/// The catalogue, the guide and the operations UI keep it either way.
fn hide(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return setHidden(app, req, res, true);
}

fn unhide(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return setHidden(app, req, res, false);
}

fn setHidden(app: *App, req: *httpz.Request, res: *httpz.Response, hidden: bool) !void {
    _ = guard.requireAdmin(app, req, res) orelse return;
    const channel_id = req.param("channel_id") orelse {
        reply.json(res, 400, "{\"error\":\"invalid channel id\"}");
        return;
    };
    if (!try app.db.setChannelHidden(channel_id, hidden)) {
        reply.json(res, 404, "{\"error\":\"channel was not found\"}");
        return;
    }
    exports.invalidateGuide(app);
    reply.json(res, 200, "{\"ok\":true}");
}
