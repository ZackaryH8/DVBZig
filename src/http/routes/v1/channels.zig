const std = @import("std");
const httpz = @import("httpz");
const render = @import("../../json.zig");
const app_module = @import("../../app.zig");
const App = app_module.App;
const guard = @import("../../middleware.zig");
const guide = @import("guide.zig");
const reply = @import("../../response.zig");
const stream_session = @import("../../stream_session.zig");
const exports = @import("../exports.zig");
const alternates = @import("../../../alternates.zig");
const logos = @import("../../../logos.zig");
const scan = @import("../../../control/scan.zig");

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
    router.put("/channels/:channel_id/name", setName, .{});
    router.delete("/channels/:channel_id/name", clearName, .{});
    router.put("/channels/:channel_id/logo", uploadLogo, .{});
    router.delete("/channels/:channel_id/logo", removeLogo, .{});
    router.put("/channels/:channel_id/alternates", setAlternates, .{});
}

fn list(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireUser(app, req, res) orelse return;
    const catalogue = try app.db.listChannels();
    defer {
        for (catalogue) |channel| channel.deinit(app.allocator);
        app.allocator.free(catalogue);
    }
    const plan = try scan.selectedPlan(app.db);
    const stored = try app.db.listAlternates();
    defer {
        for (stored) |item| item.deinit(app.allocator);
        app.allocator.free(stored);
    }
    const details = try res.arena.alloc(render.ChannelDetail, catalogue.len);
    for (catalogue, details) |channel, *detail| {
        var fallbacks: std.ArrayList([]const u8) = .empty;
        for (stored) |item| {
            if (std.mem.eql(u8, item.channel_id, channel.id)) try fallbacks.append(res.arena, try res.arena.dupe(u8, item.alternate_id));
        }
        const copies = try alternates.copiesOf(res.arena, catalogue, &plan, channel);
        const copy_ids = try res.arena.alloc([]const u8, copies.len);
        for (copies, copy_ids) |copy, *id| id.* = try res.arena.dupe(u8, copy.id);
        detail.* = .{
            .has_logo = logos.locate(app.io, app.settings.data_dir, channel.id, &.{ channel.name, channel.broadcast_name }) != null,
            .alternates = fallbacks.items,
            .copies = copy_ids,
        };
    }
    reply.json(res, 200, try render.channels(res.arena, catalogue, details));
}

fn channelParam(req: *httpz.Request, res: *httpz.Response) ?[]const u8 {
    return req.param("channel_id") orelse {
        reply.json(res, 400, "{\"error\":\"invalid channel id\"}");
        return null;
    };
}

pub const max_display_name_len = 60;

/// Publish a service under the operator's name. Numbers are not changed here:
/// a playlist can renumber, and the Freeview lineup keeps broadcast numbers
/// so Plex's channel numbers never move.
fn setName(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireAdmin(app, req, res) orelse return;
    const channel_id = channelParam(req, res) orelse return;
    const body = req.body() orelse "";
    const payload = std.json.parseFromSliceLeaky(struct { name: []const u8 }, req.arena, body, .{ .ignore_unknown_fields = true }) catch {
        reply.json(res, 400, "{\"error\":\"expected a JSON object with a name\"}");
        return;
    };
    const name = std.mem.trim(u8, payload.name, " \t\r\n");
    if (name.len == 0 or name.len > max_display_name_len or !std.unicode.utf8ValidateSlice(name)) {
        reply.json(res, 400, "{\"error\":\"a channel name is 1 to 60 characters\"}");
        return;
    }
    for (name) |byte| if (byte < 0x20) {
        reply.json(res, 400, "{\"error\":\"a channel name cannot contain control characters\"}");
        return;
    };
    if (!try app.db.setDisplayName(channel_id, name)) {
        reply.json(res, 404, "{\"error\":\"channel was not found\"}");
        return;
    }
    exports.invalidateGuide(app);
    reply.json(res, 200, "{\"ok\":true}");
}

fn clearName(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireAdmin(app, req, res) orelse return;
    const channel_id = channelParam(req, res) orelse return;
    if (!try app.db.setDisplayName(channel_id, null)) {
        reply.json(res, 404, "{\"error\":\"channel was not found\"}");
        return;
    }
    exports.invalidateGuide(app);
    reply.json(res, 200, "{\"ok\":true}");
}

/// The request body is the image itself: PNG, JPEG or WebP, judged by its
/// bytes, at most `logos.max_upload_bytes`.
fn uploadLogo(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireAdmin(app, req, res) orelse return;
    const channel_id = channelParam(req, res) orelse return;
    const names = (if (logos.validChannelId(channel_id)) try app.db.channelNames(channel_id) else null) orelse {
        reply.json(res, 404, "{\"error\":\"channel was not found\"}");
        return;
    };
    names.deinit(app.allocator);
    const format = logos.store(app.io, app.settings.data_dir, channel_id, req.body() orelse "") catch |err| switch (err) {
        error.EmptyUpload => {
            reply.json(res, 400, "{\"error\":\"send the image as the request body\"}");
            return;
        },
        error.UploadTooLarge => {
            reply.json(res, 413, "{\"error\":\"a logo can be at most 512 KB\"}");
            return;
        },
        error.UnsupportedImage => {
            reply.json(res, 415, "{\"error\":\"a logo must be a PNG, JPEG or WebP image\"}");
            return;
        },
        else => return err,
    };
    exports.invalidateGuide(app);
    var out: [96]u8 = undefined;
    reply.json(res, 200, try std.fmt.bufPrint(&out, "{{\"ok\":true,\"format\":\"{s}\"}}", .{format.extension()}));
}

fn removeLogo(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireAdmin(app, req, res) orelse return;
    const channel_id = channelParam(req, res) orelse return;
    if (!try logos.remove(app.io, app.settings.data_dir, channel_id)) {
        reply.json(res, 404, "{\"error\":\"this channel has no uploaded logo\"}");
        return;
    }
    exports.invalidateGuide(app);
    reply.json(res, 200, "{\"ok\":true}");
}

pub const max_alternates = 8;

/// Replace the services tried, in order, when this one cannot be tuned.
/// Identical copies on other transmitters are found automatically and need
/// not be listed.
fn setAlternates(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireAdmin(app, req, res) orelse return;
    const channel_id = channelParam(req, res) orelse return;
    const body = req.body() orelse "";
    const payload = std.json.parseFromSliceLeaky(struct { ids: []const []const u8 }, req.arena, body, .{ .ignore_unknown_fields = true }) catch {
        reply.json(res, 400, "{\"error\":\"expected a JSON object with an ids array\"}");
        return;
    };
    if (payload.ids.len > max_alternates) {
        reply.json(res, 400, "{\"error\":\"at most 8 fallbacks per channel\"}");
        return;
    }
    const updated = app.db.setAlternates(channel_id, payload.ids) catch |err| switch (err) {
        error.InvalidValue => {
            reply.json(res, 400, "{\"error\":\"each fallback must be another known channel, listed once\"}");
            return;
        },
        else => return err,
    };
    if (!updated) {
        reply.json(res, 404, "{\"error\":\"channel was not found\"}");
        return;
    }
    reply.json(res, 200, "{\"ok\":true}");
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
