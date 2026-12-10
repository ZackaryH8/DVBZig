const std = @import("std");
const database = @import("../../../db.zig");
const mux_control = @import("../../../control/mux_manager.zig");
const streams = @import("../../../control/streams.zig");
const httpz = @import("httpz");
const render = @import("../../json.zig");
const App = @import("../../app.zig").App;
const guard = @import("../../middleware.zig");
const reply = @import("../../response.zig");

/// One coherent control-plane projection for the operations UI. Static device
/// capability data still belongs to `/adapters`, but dynamic allocation must
/// not be reconstructed by joining unrelated pin, stream, scan, and metric
/// endpoints in the browser.
pub fn register(router: anytype) void {
    router.get("/operations", snapshot, .{});
}

fn snapshot(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireUser(app, req, res) orelse return;
    var frontends: [max_frontends]mux_control.Manager.FrontendSnapshot = undefined;
    const state = app.muxes.snapshot(&app.mux_streams, &frontends);
    const catalogue = try app.db.listMultiplexes();
    defer {
        for (catalogue) |item| item.deinit(app.allocator);
        app.allocator.free(catalogue);
    }
    const channels = try app.db.listChannels();
    defer {
        for (channels) |channel| channel.deinit(app.allocator);
        app.allocator.free(channels);
    }
    var live_storage: [streams.max_streams]streams.Registry.Session = undefined;
    const live = app.streams.snapshot(&live_storage);
    const scan_state = app.scans.snapshot();
    const revision = app.muxes.revision();

    var out = std.Io.Writer.Allocating.init(res.arena);
    const writer = &out.writer;
    try writer.print("{{\"revision\":{d},\"frontends\":[", .{revision});
    var idle: u16 = 0;
    var scan_eligible_idle: u16 = 0;
    var warm: u16 = 0;
    var serving: u16 = 0;
    var scanning: u16 = 0;
    var lingering: u16 = 0;
    var allocated: u16 = 0;
    for (state, 0..) |frontend, index| {
        if (index > 0) try writer.writeAll(",");
        switch (frontend.state) {
            .idle => {
                idle += 1;
                if (frontend.scan_eligible) scan_eligible_idle += 1;
            },
            .serving => serving += 1,
            .scanning => scanning += 1,
            .lingering => lingering += 1,
            else => {},
        }
        if (frontend.desired_pin) warm += 1;
        if (frontend.holding_frontend) allocated += 1;
        try writer.print("{{\"adapter_index\":{d},\"frontend_index\":{d},\"present\":{s},\"scan_eligible\":{s},\"in_use_elsewhere\":{s},\"mode\":\"{t}\",\"systems\":\"{t}\",\"hold\":\"{t}\",\"state\":", .{
            frontend.adapter_index,
            frontend.frontend_index,
            if (frontend.present) "true" else "false",
            if (frontend.scan_eligible) "true" else "false",
            if (frontend.in_use_elsewhere) "true" else "false",
            frontend.mode,
            frontend.systems,
            frontend.hold,
        });
        try render.writeString(writer, @tagName(frontend.state));
        try writer.print(",\"desired_warm_pin\":{s},\"release_requested\":{s},\"holding_frontend\":{s},\"rf_locked\":{s},\"psi_ready\":{s},\"client_count\":{d},\"error\":", .{
            if (frontend.desired_pin) "true" else "false",
            if (frontend.release_requested) "true" else "false",
            if (frontend.holding_frontend) "true" else "false",
            if (frontend.rf_locked) "true" else "false",
            if (frontend.psi_ready) "true" else "false",
            frontend.client_count,
        });
        try render.writeString(writer, frontend.errorMessage());
        try writer.writeAll(",\"mux\":");
        try writeMux(writer, frontend, catalogue, channels, live);
        try writer.writeAll("}");
    }
    // A lingering frontend is handed over the moment a scan needs it.
    const scan_available = scan_state.status != .running and (scan_eligible_idle > 0 or lingering > 0);
    try writer.print("],\"capacity\":{{\"idle_frontends\":{d},\"scan_eligible_idle_frontends\":{d},\"allocated_frontends\":{d},\"warm_pinned_frontends\":{d},\"serving_frontends\":{d},\"lingering_frontends\":{d},\"scanning_frontends\":{d},\"scan_available\":{s},\"scan_blocked_reason\":", .{
        idle,
        scan_eligible_idle,
        allocated,
        warm,
        serving,
        lingering,
        scanning,
        if (scan_available) "true" else "false",
    });
    if (scan_available) {
        try writer.writeAll("null");
    } else if (scan_state.status == .running) {
        try render.writeString(writer, "A scan is already using a frontend");
    } else {
        try render.writeString(writer, "No idle terrestrial frontend with DVR and demux nodes is available");
    }
    try writer.writeAll("},\"scan\":");
    try render.writeScan(writer, scan_state);
    try writeHdhomerun(app, writer);
    try writer.writeAll("}");
    reply.json(res, 200, writer.buffered());
}

const max_frontends = 256;

/// What a Plex operator needs when "Plex can't see my tuner": is discovery
/// actually listening, has any client asked, and is anyone being refused by
/// the trusted-network boundary.
fn writeHdhomerun(app: *App, writer: anytype) !void {
    const discovery = app.discovery.snapshot();
    const activity = app.mediaActivity();
    try writer.print(",\"hdhomerun\":{{\"discovery_listening\":{s},\"discovery_error\":", .{if (discovery.listening) "true" else "false"});
    try render.writeString(writer, discovery.errorName());
    try writer.print(",\"discovery_replies\":{d},\"discovery_last_peer\":", .{discovery.replies});
    try render.writeString(writer, discovery.lastPeer());
    try writer.print(",\"discovery_last_reply_at\":{d},\"http_port\":{d},\"trusted_networks\":", .{ discovery.last_reply_at, app.settings.http_port });
    try render.writeString(writer, app.settings.trusted_networks);
    try writer.writeAll(",\"last_client\":");
    try render.writeString(writer, activity.last_client[0..activity.last_client_len]);
    try writer.writeAll(",\"last_path\":");
    try render.writeString(writer, activity.last_path[0..activity.last_path_len]);
    try writer.writeAll(",\"last_user_agent\":");
    try render.writeString(writer, activity.last_user_agent[0..activity.last_user_agent_len]);
    try writer.print(",\"last_request_at\":{d},\"rejected_total\":{d},\"last_rejected_client\":", .{ activity.last_at, activity.rejected_total });
    try render.writeString(writer, activity.last_rejected[0..activity.last_rejected_len]);
    try writer.print(",\"last_rejected_at\":{d},\"tune_failures\":{d},\"busy_rejections\":{d},\"linger_seconds\":{d}}}", .{
        activity.last_rejected_at, activity.tune_failures, activity.busy_rejections, app.mux_streams.lingerSeconds(),
    });
}

fn writeMux(writer: anytype, frontend: mux_control.Manager.FrontendSnapshot, multiplexes: []const database.KnownMultiplex, channels: []const database.KnownChannel, live: []const streams.Registry.Session) !void {
    if (frontend.frequency_hz == 0) {
        try writer.writeAll("null");
        return;
    }
    const multiplex = findMultiplex(frontend, multiplexes);
    const id = if (multiplex) |item| item.id else frontend.multiplexId();
    const name = if (multiplex) |item| item.name else frontend.multiplexName();
    const bandwidth_hz = if (multiplex) |item| item.bandwidth_hz else frontend.bandwidth_hz;
    const delivery_system = if (multiplex) |item| item.delivery_system else frontend.deliverySystem();
    try writer.writeAll("{\"id\":");
    try render.writeString(writer, id);
    try writer.writeAll(",\"name\":");
    try render.writeString(writer, name);
    try writer.print(",\"frequency_hz\":{d},\"bandwidth_hz\":{d},\"delivery_system\":", .{ frontend.frequency_hz, bandwidth_hz });
    try render.writeString(writer, delivery_system);
    try writer.writeAll(",\"services\":[");
    var first = true;
    for (channels) |channel| {
        if (!std.mem.eql(u8, channel.multiplex_id, id)) continue;
        if (!first) try writer.writeAll(",");
        first = false;
        try writer.writeAll("{\"channel_id\":");
        try render.writeString(writer, channel.id);
        try writer.writeAll(",\"name\":");
        try render.writeString(writer, channel.name);
        try writer.writeAll(",\"logical_channel_number\":");
        if (channel.logical_channel_number) |number| try writer.print("{d}", .{number}) else try writer.writeAll("null");
        try writer.print(",\"active_clients\":{d}}}", .{countClients(live, channel.id)});
    }
    try writer.writeAll("]}");
}

fn findMultiplex(frontend: mux_control.Manager.FrontendSnapshot, multiplexes: []const database.KnownMultiplex) ?database.KnownMultiplex {
    for (multiplexes) |item| {
        if (frontend.multiplexId().len > 0 and std.mem.eql(u8, item.id, frontend.multiplexId())) return item;
        if (item.frequency_hz == frontend.frequency_hz and item.bandwidth_hz == frontend.bandwidth_hz and std.mem.eql(u8, item.delivery_system, frontend.deliverySystem())) return item;
    }
    return null;
}

fn countClients(live: []const streams.Registry.Session, channel_id: []const u8) u8 {
    var count: u8 = 0;
    for (live) |item| {
        if (std.mem.eql(u8, item.channelId(), channel_id)) count +|= 1;
    }
    return count;
}

test "operation snapshots use named lifecycle states" {
    try std.testing.expectEqualStrings("warm", @tagName(mux_control.Manager.State.warm));
    try std.testing.expectEqualStrings("recovering", @tagName(mux_control.Manager.State.recovering));
}
