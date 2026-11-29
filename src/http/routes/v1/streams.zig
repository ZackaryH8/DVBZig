const std = @import("std");
const httpz = @import("httpz");
const render = @import("../../json.zig");
const App = @import("../../app.zig").App;
const guard = @import("../../middleware.zig");
const registry = @import("../../../control/streams.zig");
const reply = @import("../../response.zig");

pub fn register(router: anytype) void {
    router.get("/streams", list, .{});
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
        try writer.print("{{\"adapter_index\":{d},\"frontend_index\":{d},\"channel_id\":", .{ item.adapter_index, item.frontend_index });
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
