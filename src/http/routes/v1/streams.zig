const std = @import("std");
const log = std.log.scoped(.stream);
const httpz = @import("httpz");
const render = @import("../../json.zig");
const App = @import("../../app.zig").App;
const guard = @import("../../middleware.zig");
const registry = @import("../../../control/streams.zig");
const reply = @import("../../response.zig");

pub fn register(router: anytype) void {
    router.get("/streams", list, .{});
    router.post("/streams/:stream_id/end", end, .{});
    router.get("/streams/notices/:viewer", notice, .{});
}

/// Stream metadata identifies LAN clients, so it is intentionally isolated
/// behind the administrator role even though the raw stream endpoint itself
/// uses trusted-network access for media player compatibility.
fn list(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireAdmin(app, req, res) orelse return;
    var snapshot: [registry.max_streams]registry.Registry.Session = undefined;
    const live = app.streams.snapshot(&snapshot);
    const now = app.telemetry.snapshot(app.io).uptime_seconds;
    var out = std.Io.Writer.Allocating.init(res.arena);
    const writer = &out.writer;
    try writer.writeAll("{\"streams\":[");
    for (live, 0..) |item, index| {
        if (index > 0) try writer.writeAll(",");
        try writer.print("{{\"id\":{d},\"can_message\":{s},\"adapter_index\":{d},\"frontend_index\":{d},\"channel_id\":", .{ item.id, if (item.viewerToken().len > 0) "true" else "false", item.adapter_index, item.frontend_index });
        try render.writeString(writer, item.channelId());
        try writer.writeAll(",\"channel_name\":");
        try render.writeString(writer, item.channelName());
        try writer.writeAll(",\"served_by\":");
        if (item.servedBy().len > 0) try render.writeString(writer, item.servedBy()) else try writer.writeAll("null");
        try writer.writeAll(",\"client_ip\":");
        try render.writeString(writer, item.clientIp());
        try writer.writeAll(",\"user_agent\":");
        try render.writeString(writer, item.userAgent());
        try writer.print(",\"started_uptime_seconds\":{d},\"duration_seconds\":{d},\"bytes_sent\":{d},\"continuity_errors\":{d},\"fast_start_bytes\":{d},\"first_byte_ms\":{d}}}", .{ item.started_uptime_seconds, now -| item.started_uptime_seconds, item.bytes_sent, item.continuity_errors, item.fast_start_bytes, item.first_byte_ms });
    }
    try writer.writeAll("]}");
    reply.json(res, 200, writer.buffered());
}

const EndRequest = struct {
    message: ?[]const u8 = null,
};

/// Disconnect one viewer, with a message for one using DVBZig's own TV app.
/// Nothing stops the same client asking again.
fn end(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const session = guard.requireAdmin(app, req, res) orelse return;
    const id = std.fmt.parseInt(u64, req.param("stream_id") orelse "", 10) catch {
        reply.json(res, 400, "{\"error\":\"invalid stream id\"}");
        return;
    };
    const payload = req.json(EndRequest) catch {
        reply.json(res, 400, "{\"error\":\"invalid end-stream payload\"}");
        return;
    };
    const given = if (payload) |value| value.message orelse "" else "";
    const message = std.mem.trim(u8, given, " \t\r\n");
    if (message.len > registry.max_message_bytes) {
        reply.json(res, 400, "{\"error\":\"the message is too long\"}");
        return;
    }
    const stream = app.streams.find(id);
    if (stream == null or !app.endStream(id, message)) {
        reply.json(res, 404, "{\"error\":\"that stream has already ended\"}");
        return;
    }
    log.info("{s} ended \"{s}\" for {s}", .{ session.userName(), stream.?.channelName(), stream.?.clientIp() });
    reply.empty(res, 204);
}

/// What the TV app asks after its stream stops: did an administrator end it,
/// and what did they say? The random token is the viewer's own.
fn notice(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireUser(app, req, res) orelse return;
    res.header("Cache-Control", "no-store");
    const found = app.streams.noticeFor(req.param("viewer") orelse "") orelse {
        reply.json(res, 200, "{\"ended\":false,\"message\":\"\"}");
        return;
    };
    var out = std.Io.Writer.Allocating.init(res.arena);
    try out.writer.writeAll("{\"ended\":true,\"message\":");
    try render.writeString(&out.writer, found.messageText());
    try out.writer.writeAll("}");
    reply.json(res, 200, out.writer.buffered());
}
