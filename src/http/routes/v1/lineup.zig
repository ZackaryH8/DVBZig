const std = @import("std");
const httpz = @import("httpz");
const lineup = @import("../../../lineup.zig");
const render = @import("../../json.zig");
const App = @import("../../app.zig").App;
const guard = @import("../../middleware.zig");
const reply = @import("../../response.zig");

/// The resolved lineup: exactly what an external client sees, one entry per
/// LCN. The operations UI uses this to show which regional variant currently
/// wins each shared channel number, and the HDHomeRun surface renders the same
/// resolution in Plex's own format.
pub fn register(router: anytype) void {
    router.get("/lineup", list, .{});
}

fn list(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireUser(app, req, res) orelse return;
    const catalogue = try app.db.listChannels();
    defer {
        for (catalogue) |channel| channel.deinit(app.allocator);
        app.allocator.free(catalogue);
    }
    const plan = try app.selectedScanPlan();
    const entries = try lineup.resolve(res.arena, catalogue, &plan);
    var out = std.Io.Writer.Allocating.init(res.arena);
    const writer = &out.writer;
    try writer.writeAll("{\"channels\":[");
    for (entries, 0..) |entry, index| {
        if (index > 0) try writer.writeAll(",");
        try writer.writeAll("{\"channel_id\":");
        try render.writeString(writer, entry.channel.id);
        try writer.print(",\"logical_channel_number\":{d},\"name\":", .{entry.channel.logical_channel_number.?});
        try render.writeString(writer, entry.channel.name);
        try writer.writeAll(",\"multiplex_name\":");
        try render.writeString(writer, entry.channel.multiplex_name);
        try writer.writeAll(",\"transmitter_site\":");
        try render.writeString(writer, entry.channel.transmitter_site);
        try writer.print(",\"frequency_hz\":{d},\"variant_count\":{d},\"is_preferred_region\":{s}}}", .{
            entry.channel.frequency_hz,
            entry.variant_count,
            if (entry.channel.is_preferred_region) "true" else "false",
        });
    }
    try writer.writeAll("]}");
    reply.json(res, 200, writer.buffered());
}
