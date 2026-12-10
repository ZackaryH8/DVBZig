//! The scan plan as the operator sees it: every target from the selected
//! transmitters and every mux added by hand, each of which can be switched
//! off. A target that is off is left out of `scan.selectedPlan`, so it is not
//! scanned or tuned and its services drop out of every lineup.

const std = @import("std");
const httpz = @import("httpz");
const render = @import("../../json.zig");
const App = @import("../../app.zig").App;
const guard = @import("../../middleware.zig");
const reply = @import("../../response.zig");
const exports = @import("../exports.zig");
const scan = @import("../../../control/scan.zig");
const dvb = @import("../../../dvb.zig");

const log = std.log.scoped(.scan);

pub fn register(router: anytype) void {
    router.get("/scan-targets", list, .{});
    router.put("/scan-targets/enabled", setEnabled, .{});
    router.post("/manual-multiplexes", addManual, .{});
    router.delete("/manual-multiplexes/:id", removeManual, .{});
}

fn list(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireUser(app, req, res) orelse return;
    try sendTargets(app, res);
}

fn sendTargets(app: *App, res: *httpz.Response) !void {
    const entries = try scan.planEntries(app.db);
    var out = std.Io.Writer.Allocating.init(res.arena);
    const writer = &out.writer;
    try writer.writeAll("{\"targets\":[");
    for (entries.slice(), 0..) |entry, index| {
        if (index > 0) try writer.writeByte(',');
        const target = entry.target;
        try writer.print("{{\"frequency_hz\":{d},\"bandwidth_hz\":{d},\"delivery_system\":\"{s}\",\"label\":", .{
            target.frequency_hz,
            target.bandwidth_hz,
            dvb.deliverySystemName(target.delivery_system),
        });
        try render.writeString(writer, target.label);
        try writer.writeAll(",\"transmitter_site\":");
        try render.writeString(writer, target.transmitter_site);
        if (entry.manual_id) |id| try writer.print(",\"manual_id\":{d}", .{id}) else try writer.writeAll(",\"manual_id\":null");
        if (target.stream_id) |plp| try writer.print(",\"plp_id\":{d}", .{plp}) else try writer.writeAll(",\"plp_id\":null");
        try writer.print(",\"enabled\":{s}}}", .{if (entry.enabled) "true" else "false"});
    }
    try writer.writeAll("]}");
    reply.json(res, 200, out.written());
}

const EnabledRequest = struct {
    frequency_hz: u32,
    delivery_system: []const u8,
    enabled: bool,
};

fn validSystem(value: []const u8) bool {
    return std.mem.eql(u8, value, "DVB-T") or std.mem.eql(u8, value, "DVB-T2");
}

fn setEnabled(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const session = guard.requireAdmin(app, req, res) orelse return;
    const payload = (req.json(EnabledRequest) catch null) orelse {
        reply.json(res, 400, "{\"error\":\"send frequency_hz, delivery_system and enabled\"}");
        return;
    };
    if (!validSystem(payload.delivery_system)) {
        reply.json(res, 400, "{\"error\":\"delivery_system must be DVB-T or DVB-T2\"}");
        return;
    }
    try app.db.setScanTargetDisabled(payload.frequency_hz, payload.delivery_system, !payload.enabled);
    log.info("{s} switched {s} the {s} mux at {d} Hz", .{ session.userName(), if (payload.enabled) "on" else "off", payload.delivery_system, payload.frequency_hz });
    exports.invalidateGuide(app);
    try sendTargets(app, res);
}

const ManualRequest = struct {
    frequency_hz: u32,
    bandwidth_hz: ?u32 = null,
    delivery_system: []const u8,
    plp_id: ?u32 = null,
};

fn addManual(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const session = guard.requireAdmin(app, req, res) orelse return;
    const payload = (req.json(ManualRequest) catch null) orelse {
        reply.json(res, 400, "{\"error\":\"send frequency_hz and delivery_system\"}");
        return;
    };
    if (!validSystem(payload.delivery_system)) {
        reply.json(res, 400, "{\"error\":\"delivery_system must be DVB-T or DVB-T2\"}");
        return;
    }
    // Terrestrial UHF and VHF Band III; anything else no DVB-T tuner reaches.
    if (payload.frequency_hz < 174_000_000 or payload.frequency_hz > 862_000_000) {
        reply.json(res, 400, "{\"error\":\"frequency_hz must be between 174000000 and 862000000\"}");
        return;
    }
    const bandwidth = payload.bandwidth_hz orelse 8_000_000;
    if (bandwidth != 6_000_000 and bandwidth != 7_000_000 and bandwidth != 8_000_000) {
        reply.json(res, 400, "{\"error\":\"bandwidth_hz must be 6000000, 7000000 or 8000000\"}");
        return;
    }
    if (payload.plp_id) |plp| if (plp > 255) {
        reply.json(res, 400, "{\"error\":\"plp_id must be 0-255\"}");
        return;
    };
    const plan = try scan.planEntries(app.db);
    if (plan.len >= dvb.max_scan_targets) {
        reply.json(res, 409, "{\"error\":\"the scan plan is full\"}");
        return;
    }
    if (!try app.db.addManualMultiplex(payload.frequency_hz, bandwidth, payload.delivery_system, payload.plp_id)) {
        reply.json(res, 409, "{\"error\":\"that mux is already listed\"}");
        return;
    }
    log.info("{s} added a {s} mux at {d} Hz by hand", .{ session.userName(), payload.delivery_system, payload.frequency_hz });
    exports.invalidateGuide(app);
    try sendTargets(app, res);
}

fn removeManual(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const session = guard.requireAdmin(app, req, res) orelse return;
    const raw = req.param("id") orelse "";
    const id = std.fmt.parseInt(u32, raw, 10) catch {
        reply.json(res, 400, "{\"error\":\"invalid id\"}");
        return;
    };
    if (!try app.db.removeManualMultiplex(id)) {
        reply.json(res, 404, "{\"error\":\"no such mux\"}");
        return;
    }
    log.info("{s} removed hand-added mux {d}", .{ session.userName(), id });
    exports.invalidateGuide(app);
    try sendTargets(app, res);
}
