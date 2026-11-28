const std = @import("std");

const log = std.log.scoped(.epg);
const httpz = @import("httpz");
const epg_refresh = @import("../../../control/epg_refresh.zig");
const render = @import("../../json.zig");
const App = @import("../../app.zig").App;
const guard = @import("../../middleware.zig");
const reply = @import("../../response.zig");

/// Collection of the broadcast schedule, on demand. The timing of unattended
/// collection is an operational preference and lives with the rest of them in
/// `settings.zig`; what is here is starting, stopping, and watching a grab.
pub fn register(router: anytype) void {
    router.get("/epg/refresh", refreshStatus, .{});
    router.post("/epg/refresh", startRefresh, .{});
    router.post("/epg/refresh/cancel", cancelRefresh, .{});
}

fn refreshStatus(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireUser(app, req, res) orelse return;
    try sendStatus(app, res);
}

fn startRefresh(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireAdmin(app, req, res) orelse return;
    // A scan reads EIT as part of its own service pass and wants the tuners
    // while it does, so the two are not worth running against each other.
    if (app.scans.snapshot().status == .running) {
        reply.json(res, 409, "{\"error\":\"a scan is already collecting from the multiplexes\"}");
        return;
    }
    app.releaseCompletedPins();
    const plan = app.epgRefreshPlan() catch {
        reply.json(res, 400, "{\"error\":\"configured transmitter selection is invalid\"}");
        return;
    };
    app.epg_refreshes.start(plan, .manual) catch |err| switch (err) {
        error.EpgRefreshAlreadyRunning => {
            reply.json(res, 409, "{\"error\":\"a guide refresh is already running\"}");
            return;
        },
        error.NoAvailableTuner => {
            reply.json(res, 409, "{\"error\":\"no idle DVB frontend is available to collect the guide\"}");
            return;
        },
        error.NoSelectedTransmitters => {
            reply.json(res, 400, "{\"error\":\"select at least one transmitter or relay in Settings before collecting the guide\"}");
            return;
        },
        else => {
            reply.json(res, 500, "{\"error\":\"unable to start a guide refresh\"}");
            return;
        },
    };
    // A manual grab claims the schedule's slot too. An operator who collects
    // the guide at midnight does not also want it collected again at 03:30.
    app.db.markEpgRefreshStarted() catch |err| {
        log.warn("unable to record the EPG refresh start time: {s}", .{@errorName(err)});
    };
    try sendStatus(app, res);
}

fn cancelRefresh(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireAdmin(app, req, res) orelse return;
    if (!app.epg_refreshes.requestCancel()) {
        reply.json(res, 409, "{\"error\":\"no guide refresh is running\"}");
        return;
    }
    try sendStatus(app, res);
}

fn sendStatus(app: *App, res: *httpz.Response) !void {
    const schedule = try app.db.epgRefreshSchedule();
    defer schedule.deinit(app.allocator);
    reply.json(res, 200, try render.epgRefreshStatus(res.arena, app.epg_refreshes.snapshot(), schedule));
}

test "a refresh state renders every field the operations UI polls" {
    const state = epg_refresh.State{ .status = .running, .trigger = .scheduled, .checked = 2, .total = 6 };
    try std.testing.expectEqualStrings("running", @tagName(state.status));
    try std.testing.expectEqualStrings("scheduled", @tagName(state.trigger));
    try std.testing.expectEqualStrings("", state.errorMessage());
}
