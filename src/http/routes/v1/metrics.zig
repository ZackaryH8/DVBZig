const std = @import("std");
const mux_control = @import("../../../control/mux_manager.zig");
const dvb = @import("../../../dvb.zig");
const config = @import("../../../config.zig");
const httpz = @import("httpz");
const render = @import("../../json.zig");
const App = @import("../../app.zig").App;
const guard = @import("../../middleware.zig");
const reply = @import("../../response.zig");

pub fn register(router: anytype) void {
    router.get("/metrics", operationMetrics, .{});
}

fn operationMetrics(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireUser(app, req, res) orelse return;
    // The device monitor's latest view (at most 500 ms old) rather than a
    // fresh probe of every DVB node and sysfs file on each dashboard poll.
    const found_adapters = try app.devices.snapshot(app.allocator);
    defer app.allocator.free(found_adapters);
    const catalogue = try app.db.catalogueCounts();
    const scan_state = app.scans.snapshot();
    const epg_programmes = try app.db.epgProgrammeCount();
    const pins = try app.db.listTunerPins();
    defer {
        for (pins) |pin| pin.deinit(app.allocator);
        app.allocator.free(pins);
    }
    var frontend_count: u16 = 0;
    for (found_adapters) |adapter| frontend_count += adapter.frontend_count;
    var out = std.Io.Writer.Allocating.init(res.arena);
    const writer = &out.writer;
    const process = app.telemetry.snapshot(app.io);
    var runtime: [dvb.max_adapters * dvb.max_frontends]mux_control.Manager.FrontendSnapshot = undefined;
    var active: u16 = 0;
    for (app.muxes.snapshot(&app.mux_streams, &runtime)) |item| {
        if (item.state == .serving or item.state == .scanning) active += 1;
    }
    try writer.print("{{\"process\":{{\"uptime_seconds\":{d},\"version\":\"" ++ config.version ++ "\"}},\"http\":{{\"requests_total\":{d}}},\"tuners\":{{\"adapters\":{d},\"frontends\":{d},\"active\":{d},\"reserved\":{d},\"signals\":[", .{ process.uptime_seconds, process.http_requests_total, found_adapters.len, frontend_count, active, pins.len });
    var first_signal = true;
    for (found_adapters) |adapter| {
        for (adapter.frontends[0..adapter.frontend_count]) |frontend| {
            if (!first_signal) try writer.writeAll(",");
            first_signal = false;
            try writer.print("{{\"adapter_index\":{d},\"frontend_index\":{d},\"locked\":{s},\"strength_percent\":", .{ adapter.index, frontend.index, if (frontend.signal.locked) "true" else "false" });
            try optionalInt(writer, frontend.signal.strength_percent);
            try writer.writeAll(",\"cnr_db_milli\":");
            try optionalInt(writer, frontend.signal.cnr_db_milli);
            try writer.writeAll(",\"cnr_percent\":");
            try optionalInt(writer, frontend.signal.cnr_percent);
            try writer.writeAll(",\"bit_error_rate_ppb\":");
            try optionalInt(writer, frontend.signal.bit_error_rate_ppb);
            try writer.writeAll(",\"uncorrected_blocks\":");
            try optionalInt(writer, frontend.signal.uncorrected_blocks);
            try writer.writeAll("}");
        }
    }
    try writer.print("]}},\"catalogue\":{{\"multiplexes\":{d},\"channels\":{d},\"epg_programmes\":{d}}},\"scan\":{{\"status\":", .{ catalogue.multiplexes, catalogue.channels, epg_programmes });
    try render.writeString(writer, @tagName(scan_state.status));
    try writer.writeAll(",\"phase\":");
    if (scan_state.phase) |phase| try render.writeString(writer, @tagName(phase)) else try writer.writeAll("null");
    try writer.print(",\"frequencies_checked\":{d},\"frequencies_total\":{d},\"services_checked\":{d},\"services_total\":{d},\"locked_multiplexes\":{d},\"current_frequency_hz\":{d},\"error\":", .{ scan_state.checked, scan_state.total, scan_state.services_checked, scan_state.services_total, scan_state.locked_muxes, scan_state.current_frequency_hz });
    try render.writeString(writer, scan_state.errorMessage());
    try writer.writeAll("}}");
    reply.json(res, 200, writer.buffered());
}

fn optionalInt(writer: anytype, value: anytype) !void {
    if (value) |present| try writer.print("{d}", .{present}) else try writer.writeAll("null");
}
