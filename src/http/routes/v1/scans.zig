const std = @import("std");
const httpz = @import("httpz");
const render = @import("../../json.zig");
const App = @import("../../app.zig").App;
const guard = @import("../../middleware.zig");
const reply = @import("../../response.zig");
const dvb = @import("../../../dvb.zig");

const ScanRequest = struct {
    postcode: ?[]const u8 = null,
    /// Scan only this mux of the plan, leaving every other one as it is.
    frequency_hz: ?u32 = null,
    delivery_system: ?[]const u8 = null,
};

/// The one target of the plan a single-mux scan asked for.
fn onlyTarget(plan: dvb.ScanPlan, frequency_hz: u32, delivery_system: []const u8) ?dvb.ScanPlan {
    for (plan.slice()) |target| {
        if (target.frequency_hz != frequency_hz) continue;
        if (!std.mem.eql(u8, dvb.deliverySystemName(target.delivery_system), delivery_system)) continue;
        var single = dvb.ScanPlan{};
        single.appendUnique(target) catch return null;
        return single;
    }
    return null;
}

pub fn register(router: anytype) void {
    router.get("/scans/current", scanStatus, .{});
    router.post("/scans", startScan, .{});
    router.post("/scans/current/cancel", cancelScan, .{});
}

fn scanStatus(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireUser(app, req, res) orelse return;
    try sendStatus(app, res);
}

fn startScan(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireAdmin(app, req, res) orelse return;
    app.releaseCompletedPins();
    const payload = req.json(ScanRequest) catch null;
    // A scan started without an explicit hint uses the postcode configured in
    // Settings. Anything else would make the stored value a UI-only default
    // that HDHomeRun clients and API callers silently disagree with.
    const preferences = try app.db.appSettings();
    defer preferences.deinit(app.allocator);
    const postcode = if (payload) |value| value.postcode orelse preferences.default_postcode else preferences.default_postcode;
    const selected = app.selectedScanPlan() catch {
        reply.json(res, 400, "{\"error\":\"configured transmitter selection is invalid\"}");
        return;
    };
    var plan = selected;
    if (payload) |value| if (value.frequency_hz) |frequency| {
        plan = onlyTarget(selected, frequency, value.delivery_system orelse "DVB-T") orelse {
            reply.json(res, 404, "{\"error\":\"that mux is not in the scan plan, or it is switched off\"}");
            return;
        };
    };
    app.scans.start(postcode, plan) catch |err| switch (err) {
        error.InvalidPostcode => {
            reply.json(res, 400, "{\"error\":\"use a valid UK postcode hint\"}");
            return;
        },
        error.ScanAlreadyRunning => {
            reply.json(res, 409, "{\"error\":\"a scan is already running\"}");
            return;
        },
        error.NoAvailableTuner => {
            reply.json(res, 409, "{\"error\":\"no idle DVB frontend is available for scanning\"}");
            return;
        },
        error.NoSelectedTransmitters => {
            reply.json(res, 400, "{\"error\":\"select at least one transmitter or relay in Settings before scanning\"}");
            return;
        },
        else => {
            reply.json(res, 500, "{\"error\":\"unable to start scan\"}");
            return;
        },
    };
    try sendStatus(app, res);
}

fn cancelScan(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireAdmin(app, req, res) orelse return;
    if (!app.scans.requestCancel()) {
        reply.json(res, 409, "{\"error\":\"no scan is running\"}");
        return;
    }
    try sendStatus(app, res);
}

fn sendStatus(app: *App, res: *httpz.Response) !void {
    reply.json(res, 200, try render.scanStatus(res.arena, app.scans.snapshot()));
}

test "a scan request without a postcode defers to the configured one" {
    const configured = "NR14 8SZ";
    const omitted = ScanRequest{};
    try std.testing.expectEqualStrings(configured, omitted.postcode orelse configured);

    // An explicit hint still wins, so a one-off scan need not change Settings.
    const explicit = ScanRequest{ .postcode = "SW1A 1AA" };
    try std.testing.expectEqualStrings("SW1A 1AA", explicit.postcode orelse configured);
}
