const httpz = @import("httpz");
const render = @import("../../json.zig");
const App = @import("../../app.zig").App;
const guard = @import("../../middleware.zig");
const reply = @import("../../response.zig");

pub fn register(router: anytype) void {
    router.get("/multiplexes", list, .{});
}

fn list(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireUser(app, req, res) orelse return;
    const catalogue = try app.db.listMultiplexes();
    defer {
        for (catalogue) |multiplex| multiplex.deinit(app.allocator);
        app.allocator.free(catalogue);
    }
    reply.json(res, 200, try render.multiplexes(res.arena, catalogue));
}
