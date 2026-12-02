const std = @import("std");
const httpz = @import("httpz");
const database = @import("../../../db.zig");
const render = @import("../../json.zig");
const App = @import("../../app.zig").App;
const guard = @import("../../middleware.zig");
const reply = @import("../../response.zig");
const transmitters = @import("../../../dvb/uk_transmitters.zig");
const exports = @import("../exports.zig");

const SettingsUpdate = struct {
    instance_name: ?[]const u8 = null,
    default_postcode: ?[]const u8 = null,
    guide_window_hours: ?u8 = null,
    dashboard_history_hours: ?u8 = null,
    epg_retention_hours: ?u16 = null,
    epg_refresh_mode: ?[]const u8 = null,
    epg_refresh_hour: ?u8 = null,
    epg_refresh_minute: ?u8 = null,
    epg_refresh_interval_hours: ?u16 = null,
    transmitter_site_one_key: ?[]const u8 = null,
    transmitter_site_two_key: ?[]const u8 = null,
};

/// Instance settings and the transmitter plan they select.  `/scan-plan` is a
/// narrower admin write that touches only the two site keys.
pub fn register(router: anytype) void {
    router.get("/settings", get, .{});
    router.put("/settings", update, .{});
    router.put("/scan-plan", updateScanPlan, .{});
    router.get("/transmitter-sites", transmitterSites, .{});
}

fn get(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const session = guard.requireUser(app, req, res) orelse return;
    try send(app, res, session.role == .admin);
}

fn update(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireAdmin(app, req, res) orelse return;
    const payload = req.json(SettingsUpdate) catch {
        reply.json(res, 400, "{\"error\":\"invalid settings payload\"}");
        return;
    } orelse {
        reply.json(res, 400, "{\"error\":\"invalid settings payload\"}");
        return;
    };
    const name = payload.instance_name orelse {
        reply.json(res, 400, "{\"error\":\"instance name required\"}");
        return;
    };
    const postcode = payload.default_postcode orelse {
        reply.json(res, 400, "{\"error\":\"postcode required\"}");
        return;
    };
    const guide_hours = payload.guide_window_hours orelse {
        reply.json(res, 400, "{\"error\":\"guide window required\"}");
        return;
    };
    const history_hours = payload.dashboard_history_hours orelse {
        reply.json(res, 400, "{\"error\":\"history window required\"}");
        return;
    };
    const retention_hours = payload.epg_retention_hours orelse {
        reply.json(res, 400, "{\"error\":\"guide retention required\"}");
        return;
    };
    // Unattended collection is the one group a client may leave out entirely:
    // omitting it keeps whatever is stored rather than silently turning a
    // nightly grab off.
    const stored = try app.db.appSettings();
    defer stored.deinit(app.allocator);
    const refresh_mode = if (payload.epg_refresh_mode) |value|
        database.EpgRefreshMode.parse(value) orelse {
            reply.json(res, 400, "{\"error\":\"guide refresh mode must be off, daily, or interval\"}");
            return;
        }
    else
        stored.epg_refresh_mode;
    const refresh_hour = payload.epg_refresh_hour orelse stored.epg_refresh_hour;
    const refresh_minute = payload.epg_refresh_minute orelse stored.epg_refresh_minute;
    const refresh_interval_hours = payload.epg_refresh_interval_hours orelse stored.epg_refresh_interval_hours;
    if (refresh_hour > 23 or refresh_minute > 59 or refresh_interval_hours < 1 or refresh_interval_hours > 168) {
        reply.json(res, 400, "{\"error\":\"choose a time between 00:00 and 23:59, and an interval between 1 and 168 hours\"}");
        return;
    }
    const site_one_value = payload.transmitter_site_one_key orelse "";
    const site_two_value = payload.transmitter_site_two_key orelse "";
    const site_one: ?[]const u8 = if (site_one_value.len == 0) null else site_one_value;
    const site_two: ?[]const u8 = if (site_two_value.len == 0) null else site_two_value;
    if (name.len == 0 or name.len > 80 or postcode.len > 16 or guide_hours < 1 or guide_hours > 72 or history_hours < 1 or history_hours > 168 or retention_hours < 1 or retention_hours > 720) {
        reply.json(res, 400, "{\"error\":\"one or more settings are invalid\"}");
        return;
    }
    if (site_one) |key| if (transmitters.findSite(key) == null) {
        reply.json(res, 400, "{\"error\":\"first transmitter or relay is not recognised\"}");
        return;
    };
    if (site_two) |key| if (transmitters.findSite(key) == null) {
        reply.json(res, 400, "{\"error\":\"second transmitter or relay is not recognised\"}");
        return;
    };
    if (site_one != null and site_two != null and std.mem.eql(u8, site_one.?, site_two.?)) {
        reply.json(res, 400, "{\"error\":\"choose two different transmitter sites\"}");
        return;
    }
    try app.db.updateAppSettings(.{
        .instance_name = name,
        .default_postcode = postcode,
        .guide_window_hours = guide_hours,
        .dashboard_history_hours = history_hours,
        .epg_retention_hours = retention_hours,
        .epg_refresh_mode = refresh_mode,
        .epg_refresh_hour = refresh_hour,
        .epg_refresh_minute = refresh_minute,
        .epg_refresh_interval_hours = refresh_interval_hours,
        .transmitter_site_one_key = site_one,
        .transmitter_site_two_key = site_two,
    });
    exports.invalidateGuide(app);
    try send(app, res, true);
}

fn updateScanPlan(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireAdmin(app, req, res) orelse return;
    const payload = req.json(SettingsUpdate) catch {
        reply.json(res, 400, "{\"error\":\"invalid scan plan\"}");
        return;
    } orelse {
        reply.json(res, 400, "{\"error\":\"invalid scan plan\"}");
        return;
    };
    const first_value = payload.transmitter_site_one_key orelse "";
    const second_value = payload.transmitter_site_two_key orelse "";
    const first: ?[]const u8 = if (first_value.len == 0) null else first_value;
    const second: ?[]const u8 = if (second_value.len == 0) null else second_value;
    if (first) |key| if (transmitters.findSite(key) == null) {
        reply.json(res, 400, "{\"error\":\"first transmitter or relay is not recognised\"}");
        return;
    };
    if (second) |key| if (transmitters.findSite(key) == null) {
        reply.json(res, 400, "{\"error\":\"second transmitter or relay is not recognised\"}");
        return;
    };
    if (first != null and second != null and std.mem.eql(u8, first.?, second.?)) {
        reply.json(res, 400, "{\"error\":\"choose two different transmitter sites\"}");
        return;
    }
    try app.db.updateTransmitterSites(first, second);
    exports.invalidateGuide(app);
    try send(app, res, true);
}

fn transmitterSites(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireUser(app, req, res) orelse return;
    var out = std.Io.Writer.Allocating.init(res.arena);
    const writer = &out.writer;
    try writer.writeAll("{\"sites\":[");
    for (transmitters.sites, 0..) |site, index| {
        if (index > 0) try writer.writeAll(",");
        try writer.writeAll("{\"key\":");
        try render.writeString(writer, site.key);
        try writer.writeAll(",\"group_key\":");
        try render.writeString(writer, site.group_key);
        try writer.writeAll(",\"group_name\":");
        try render.writeString(writer, site.group_name);
        try writer.writeAll(",\"site_name\":");
        try render.writeString(writer, site.site_name);
        try writer.print(",\"is_primary\":{s},\"latitude\":{d},\"longitude\":{d}}}", .{ if (site.is_primary) "true" else "false", site.latitude, site.longitude });
    }
    try writer.writeAll("]}");
    reply.json(res, 200, writer.buffered());
}

/// Deployment details (data directory, trusted networks) are shown to
/// administrators only.
fn send(app: *App, res: *httpz.Response, include_runtime: bool) !void {
    const settings = try app.db.appSettings();
    defer settings.deinit(app.allocator);
    var out = std.Io.Writer.Allocating.init(res.arena);
    const writer = &out.writer;
    try writer.writeAll("{\"instance_name\":");
    try render.writeString(writer, settings.instance_name);
    try writer.writeAll(",\"default_postcode\":");
    try render.writeString(writer, settings.default_postcode);
    try writer.writeAll(",\"transmitter_site_one_key\":");
    try optionalString(writer, settings.transmitter_site_one_key);
    try writer.writeAll(",\"transmitter_site_two_key\":");
    try optionalString(writer, settings.transmitter_site_two_key);
    try writer.print(",\"guide_window_hours\":{d},\"dashboard_history_hours\":{d},\"epg_retention_hours\":{d},\"epg_refresh_mode\":", .{ settings.guide_window_hours, settings.dashboard_history_hours, settings.epg_retention_hours });
    try render.writeString(writer, @tagName(settings.epg_refresh_mode));
    try writer.print(",\"epg_refresh_hour\":{d},\"epg_refresh_minute\":{d},\"epg_refresh_interval_hours\":{d}", .{ settings.epg_refresh_hour, settings.epg_refresh_minute, settings.epg_refresh_interval_hours });
    try writer.writeAll(",\"updated_at\":");
    try render.writeString(writer, settings.updated_at);
    if (!include_runtime) {
        try writer.writeAll(",\"runtime\":null}");
        reply.json(res, 200, writer.buffered());
        return;
    }
    try writer.print(",\"runtime\":{{\"http_port\":{d},\"data_dir\":", .{app.settings.http_port});
    try render.writeString(writer, app.settings.data_dir);
    try writer.writeAll(",\"trusted_networks\":");
    try render.writeString(writer, app.settings.trusted_networks);
    try writer.print(",\"cookie_secure\":{s},\"tuner_linger_seconds\":{d},\"fast_start_seconds\":{d}", .{ if (app.settings.cookie_secure) "true" else "false", app.mux_streams.lingerSeconds(), app.settings.fast_start_seconds });
    try writer.print(",\"install\":\"{s}\"", .{app.settings.install.name()});
    try writer.writeAll("}}");
    reply.json(res, 200, writer.buffered());
}

fn optionalString(writer: anytype, value: ?[]const u8) !void {
    if (value) |text| try render.writeString(writer, text) else try writer.writeAll("null");
}
