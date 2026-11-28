const std = @import("std");

const log = std.log.scoped(.app);
const httpz = @import("httpz");
const logging = @import("../../../log.zig");
const render = @import("../../json.zig");
const App = @import("../../app.zig").App;
const guard = @import("../../middleware.zig");
const reply = @import("../../response.zig");

/// The recent server log and its levels, for Settings → Logs. Administrators
/// only: log lines carry client addresses and usernames.
pub fn register(router: anytype) void {
    router.get("/logs", recent, .{});
    router.get("/logs/levels", levels, .{});
    router.put("/logs/levels", setLevels, .{});
    router.post("/logs/levels/reset", resetLevels, .{});
}

fn recent(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireAdmin(app, req, res) orelse return;
    const query = try req.query();
    var filter: logging.Filter = .{};
    if (query.get("after")) |text| filter.after = std.fmt.parseInt(u64, text, 10) catch return badRequest(res, "after must be a line number");
    if (query.get("limit")) |text| filter.limit = std.fmt.parseInt(usize, text, 10) catch return badRequest(res, "limit must be a number");
    filter.limit = std.math.clamp(filter.limit, 1, 2000);
    if (query.get("level")) |text| filter.min_level = logging.parseLevel(text) orelse return badRequest(res, "level must be error, warn, info or debug");
    if (query.get("scope")) |text| if (text.len > 0) {
        filter.scope = text;
    };
    if (query.get("q")) |text| filter.contains = text[0..@min(text.len, 200)];

    const page = try logging.recent(res.arena, filter);
    var out = std.Io.Writer.Allocating.init(res.arena);
    const writer = &out.writer;
    try writer.print("{{\"latest\":{d},\"missed\":{s},\"capacity\":{d},\"entries\":[", .{ page.latest, if (page.missed) "true" else "false", logging.ring_capacity });
    for (page.entries, 0..) |*entry, index| {
        if (index > 0) try writer.writeByte(',');
        try writer.print("{{\"seq\":{d},\"time_ms\":{d},\"level\":\"{s}\",\"scope\":", .{ entry.seq, entry.time_ms, logging.specName(entry.level) });
        try render.writeString(writer, entry.scope());
        try writer.writeAll(",\"message\":");
        try render.writeString(writer, entry.message());
        if (entry.truncated) try writer.writeAll(",\"truncated\":true");
        try writer.writeByte('}');
    }
    try writer.writeAll("]}");
    reply.json(res, 200, out.written());
}

fn levels(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireAdmin(app, req, res) orelse return;
    try sendLevels(res);
}

const LevelUpdate = struct {
    default: []const u8,
    /// Every scope not listed inherits the default.
    overrides: []const struct { scope: []const u8, level: []const u8 } = &.{},
};

fn setLevels(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const session = guard.requireAdmin(app, req, res) orelse return;
    const payload = (req.json(LevelUpdate) catch null) orelse return badRequest(res, "send a default level and a list of overrides");
    var next: logging.Levels = .{ .default = logging.parseLevel(payload.default) orelse return badRequest(res, "level must be error, warn, info or debug") };
    for (payload.overrides) |item| {
        const index = logging.scopeIndex(item.scope) orelse return badRequest(res, "unknown log scope");
        next.scopes[index] = logging.parseLevel(item.level) orelse return badRequest(res, "level must be error, warn, info or debug");
    }
    apply(session.userName(), next);
    try sendLevels(res);
}

fn resetLevels(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const session = guard.requireAdmin(app, req, res) orelse return;
    apply(session.userName(), logging.startupLevels());
    try sendLevels(res);
}

/// The change is logged at warn so it is recorded even when the new levels
/// would hide an info line, and before a quieter level takes effect.
fn apply(username: []const u8, next: logging.Levels) void {
    const before = logging.currentLevels();
    if (before.eql(next)) return;
    log.warn("{s} changed the log levels from {f} to {f} until the next restart (DVBZIG_LOG_LEVEL={f} applies after one)", .{ username, before, next, logging.startupLevels() });
    logging.setLevels(next);
}

fn sendLevels(res: *httpz.Response) !void {
    const current = logging.currentLevels();
    const startup = logging.startupLevels();
    var out = std.Io.Writer.Allocating.init(res.arena);
    const writer = &out.writer;
    try writer.print("{{\"default\":\"{s}\",\"startup_default\":\"{s}\",\"spec\":\"{f}\",\"startup_spec\":\"{f}\",\"changed\":{s},\"format\":\"{t}\",\"scopes\":[", .{
        logging.specName(current.default),
        logging.specName(startup.default),
        current,
        startup,
        if (current.eql(startup)) "false" else "true",
        logging.outputFormat(),
    });
    for (logging.scopes, current.scopes, startup.scopes, 0..) |name, level, startup_level, index| {
        if (index > 0) try writer.writeByte(',');
        try writer.print("{{\"name\":\"{s}\",\"level\":", .{name});
        try optionalLevel(writer, level);
        try writer.writeAll(",\"startup_level\":");
        try optionalLevel(writer, startup_level);
        try writer.writeByte('}');
    }
    try writer.writeAll("]}");
    reply.json(res, 200, out.written());
}

fn optionalLevel(writer: *std.Io.Writer, level: ?logging.Level) !void {
    if (level) |value| try writer.print("\"{s}\"", .{logging.specName(value)}) else try writer.writeAll("null");
}

fn badRequest(res: *httpz.Response, comptime message: []const u8) void {
    reply.json(res, 400, "{\"error\":\"" ++ message ++ "\"}");
}
