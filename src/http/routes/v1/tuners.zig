const std = @import("std");

const log = std.log.scoped(.app);
const database = @import("../../../db.zig");
const dvb = @import("../../../dvb.zig");
const mux_control = @import("../../../control/mux_manager.zig");
const httpz = @import("httpz");
const render = @import("../../json.zig");
const App = @import("../../app.zig").App;
const guard = @import("../../middleware.zig");
const reply = @import("../../response.zig");

/// Tuner hardware: the discovered adapters, their live telemetry, the
/// operator's MUX reservations ("pins"), and retained signal history.
pub fn register(router: anytype) void {
    router.get("/adapters", adapters, .{});
    router.get("/tuner-pins", tunerPins, .{});
    router.get("/tuners/:tuner_index/status", tunerStatus, .{});
    router.put("/tuners/:adapter_index/:frontend_index/warm-pin", setFrontendWarmPin, .{});
    router.delete("/tuners/:adapter_index/:frontend_index/warm-pin", clearFrontendWarmPin, .{});
    // Adapter-only routes remain as a frontend-0 compatibility surface for
    // existing v1 clients. New UI/API calls always name both coordinates.
    router.put("/tuners/:tuner_index/pin", setTunerPin, .{});
    router.delete("/tuners/:tuner_index/pin", clearTunerPin, .{});
    router.put("/tuners/:adapter_index/:frontend_index/mode", setMode, .{});
    router.put("/tuners/:adapter_index/:frontend_index/systems", setSystems, .{});
    router.put("/tuner-linger", setLinger, .{});
    router.get("/tuner-signal-history", signalHistory, .{});
}

/// `pre_tune` remains accepted for v1 clients, but a pin now always means a
/// Warm MUX pin. There is no separate non-warm reservation mode.
const TunerPinRequest = struct {
    multiplex_id: []const u8,
    pre_tune: bool = true,
};

/// A warm pin is more than an RF reservation: it must keep a resident
/// transport-stream reader alive. Keep the API distinction explicit so an
/// operator is told which device capability is missing instead of seeing a
/// misleading allocation conflict.
const WarmPinFrontendCapability = enum {
    ready,
    missing,
    disabled,
    not_terrestrial,
    missing_demux,
    missing_dvr,
};

fn adapters(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireUser(app, req, res) orelse return;
    const found = try app.devices.snapshot(app.allocator);
    defer app.allocator.free(found);
    app.releaseCompletedPins();
    reply.json(res, 200, try render.adapter(res.arena, found));
}

fn tunerPins(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireUser(app, req, res) orelse return;
    try sendTunerPins(app, res);
}

fn tunerStatus(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireUser(app, req, res) orelse return;
    const tuner_index = parseTunerIndex(req, res) orelse return;
    const found = try app.devices.snapshot(app.allocator);
    defer app.allocator.free(found);
    app.releaseCompletedPins();
    const adapter = for (found) |item| {
        if (item.index == tuner_index and item.frontend_count > 0) break item;
    } else {
        reply.json(res, 404, "{\"error\":\"DVB tuner was not detected\"}");
        return;
    };
    if (app.tuners.snapshot(tuner_index, 0).mode == .disabled) {
        reply.json(res, 409, "{\"error\":\"this tuner is disabled\"}");
        return;
    }
    const telemetry = dvb.readFrontendTelemetry(app.io, tuner_index, 0) catch {
        reply.json(res, 503, "{\"error\":\"unable to read DVB frontend telemetry\"}");
        return;
    };
    const pins = try app.db.listTunerPins();
    defer {
        for (pins) |pin| pin.deinit(app.allocator);
        app.allocator.free(pins);
    }
    const pin = blk: {
        for (pins) |item| {
            const place = pinPlace(app, item);
            if (place.adapter_index == tuner_index and place.frontend_index == 0) break :blk item;
        }
        break :blk null;
    };
    var out = std.Io.Writer.Allocating.init(res.arena);
    const writer = &out.writer;
    try writer.print("{{\"tuner_index\":{d},\"frontend_index\":0,\"locked\":{s},\"signal_strength\":", .{ tuner_index, if (telemetry.locked) "true" else "false" });
    try optionalNumber(writer, telemetry.signal_strength);
    try writer.writeAll(",\"signal_to_noise\":");
    try optionalNumber(writer, telemetry.signal_to_noise);
    try writer.writeAll(",\"bit_error_rate\":");
    try optionalNumber(writer, telemetry.bit_error_rate);
    try writer.writeAll(",\"uncorrected_blocks\":");
    try optionalNumber(writer, telemetry.uncorrected_blocks);
    var runtime: [dvb.max_adapters * dvb.max_frontends]mux_control.Manager.FrontendSnapshot = undefined;
    const runtime_items = app.muxes.snapshot(&app.mux_streams, &runtime);
    const live = for (runtime_items) |item| {
        if (item.adapter_index == tuner_index and item.frontend_index == 0) break item;
    } else null;
    try writer.print(",\"controller\":{{\"holding_frontend\":{s},\"lock_check_interval_seconds\":1,\"state\":", .{
        if (live != null and live.?.desired_pin) "true" else "false",
    });
    if (live) |state| try render.writeString(writer, @tagName(state.state)) else try writer.writeAll("\"idle\"");
    try writer.print("}},\"nodes\":{{\"demux\":{s},\"dvr\":{s},\"network\":{s}}},\"reservation\":", .{
        if (adapter.has_demux) "true" else "false",
        if (adapter.has_dvr) "true" else "false",
        if (adapter.has_network) "true" else "false",
    });
    if (pin) |item| {
        try writer.print("{{\"adapter_index\":{d},\"frontend_index\":0,\"multiplex_id\":", .{tuner_index});
        try render.writeString(writer, item.multiplex_id);
        try writer.writeAll(",\"multiplex_name\":");
        try render.writeString(writer, item.multiplex_name);
        try writer.print(",\"frequency_hz\":{d},\"delivery_system\":", .{item.frequency_hz});
        try render.writeString(writer, item.delivery_system);
        try writer.writeAll("}");
    } else {
        try writer.writeAll("null");
    }
    try writer.writeAll("}");
    reply.json(res, 200, writer.buffered());
}

fn setTunerPin(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireAdmin(app, req, res) orelse return;
    const adapter_index = parseTunerIndex(req, res) orelse return;
    try setWarmPin(app, req, res, adapter_index, 0);
}

fn setFrontendWarmPin(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireAdmin(app, req, res) orelse return;
    const adapter_index = parseAdapterIndex(req, res) orelse return;
    const frontend_index = parseFrontendIndex(req, res) orelse return;
    try setWarmPin(app, req, res, adapter_index, frontend_index);
}

fn setWarmPin(app: *App, req: *httpz.Request, res: *httpz.Response, adapter_index: u8, frontend_index: u8) !void {
    if (!try requireWarmPinFrontend(app, res, adapter_index, frontend_index)) return;
    const payload = req.json(TunerPinRequest) catch {
        reply.json(res, 400, "{\"error\":\"a multiplex_id is required\"}");
        return;
    } orelse {
        reply.json(res, 400, "{\"error\":\"a multiplex_id is required\"}");
        return;
    };
    if (payload.multiplex_id.len == 0 or payload.multiplex_id.len > 96) {
        reply.json(res, 400, "{\"error\":\"invalid multiplex_id\"}");
        return;
    }
    _ = payload.pre_tune; // Compatibility input; pins are always kept warm.
    const multiplexes = try app.db.listMultiplexes();
    defer {
        for (multiplexes) |item| item.deinit(app.allocator);
        app.allocator.free(multiplexes);
    }
    const multiplex = for (multiplexes) |item| {
        if (std.mem.eql(u8, item.id, payload.multiplex_id)) break item;
    } else {
        reply.json(res, 400, "{\"error\":\"multiplex is not in the received catalogue\"}");
        return;
    };
    const target = app.selectedTarget(multiplex.frequency_hz, multiplex.delivery_system) catch {
        reply.json(res, 400, "{\"error\":\"selected multiplex is outside the configured transmitter plan\"}");
        return;
    } orelse {
        reply.json(res, 400, "{\"error\":\"selected multiplex is outside the configured transmitter plan\"}");
        return;
    };
    const key = app.tuners.snapshot(adapter_index, frontend_index).key;
    // A tuner that is not plugged in must not keep its multiplex from others.
    try forgetMissingPin(app, payload.multiplex_id, key.slice());
    _ = app.muxes.setWarmPin(.{ .adapter_index = adapter_index, .frontend_index = frontend_index }, .{
        .tuner_key = key.slice(),
        .multiplex_id = multiplex.id,
        .multiplex_name = multiplex.name,
        .frequency_hz = multiplex.frequency_hz,
        .bandwidth_hz = multiplex.bandwidth_hz,
        .delivery_system = multiplex.delivery_system,
        .target = target,
    }) catch |err| {
        switch (err) {
            error.FrontendAlreadyPinned, error.FrontendBusy, error.TunerAlreadyPinned, error.TunerReleaseInProgress => reply.json(res, 409, "{\"error\":\"stop keeping the current MUX warm before choosing another multiplex\"}"),
            else => reply.json(res, 503, "{\"error\":\"tuner could not begin warming this multiplex\"}"),
        }
        return;
    };
    app.db.setTunerPin(key.slice(), adapter_index, frontend_index, payload.multiplex_id, true) catch |err| {
        app.muxes.clearWarmPin(&app.mux_streams, .{ .adapter_index = adapter_index, .frontend_index = frontend_index });
        if (err == error.MultiplexAlreadyPinned) {
            reply.json(res, 409, "{\"error\":\"multiplex is already kept warm by another tuner\"}");
        } else {
            reply.json(res, 500, "{\"error\":\"unable to save the warm MUX pin\"}");
        }
        return;
    };
    app.muxes.reconcile(&app.mux_streams);
    try sendTunerPins(app, res);
}

fn clearTunerPin(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireAdmin(app, req, res) orelse return;
    const adapter_index = parseTunerIndex(req, res) orelse return;
    try clearWarmPin(app, res, adapter_index, 0);
}

fn clearFrontendWarmPin(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireAdmin(app, req, res) orelse return;
    const adapter_index = parseAdapterIndex(req, res) orelse return;
    const frontend_index = parseFrontendIndex(req, res) orelse return;
    try clearWarmPin(app, res, adapter_index, frontend_index);
}

fn clearWarmPin(app: *App, res: *httpz.Response, adapter_index: u8, frontend_index: u8) !void {
    // Deletion is deliberately durable-first and idempotent. A USB device can
    // disappear after an operator creates a pin; they still need a way to
    // remove that startup intent without reconnecting the same hardware.
    // Without a tuner there, the pin meant is the one shown in its place.
    const frontend = app.tuners.snapshot(adapter_index, frontend_index);
    if (frontend.present) {
        _ = try app.db.removeTunerPin(frontend.key.slice());
        // A pin made before tuners had keys, on a tuner plugged in since.
        var position: [40]u8 = undefined;
        _ = try app.db.removeTunerPin(dvb.positionKey(&position, adapter_index, frontend_index));
    } else {
        const pins = try app.db.listTunerPins();
        defer {
            for (pins) |pin| pin.deinit(app.allocator);
            app.allocator.free(pins);
        }
        for (pins) |pin| {
            const place = pinPlace(app, pin);
            if (place.adapter_index == adapter_index and place.frontend_index == frontend_index) _ = try app.db.removeTunerPin(pin.tuner_key);
        }
    }
    app.muxes.clearWarmPin(&app.mux_streams, .{ .adapter_index = adapter_index, .frontend_index = frontend_index });
    app.muxes.reconcile(&app.mux_streams);
    try sendTunerPins(app, res);
}

/// Where a pin's tuner is now, or was last seen.
fn pinPlace(app: *App, pin: database.TunerPin) mux_control.Manager.FrontendId {
    if (app.tuners.locate(pin.tuner_key)) |place| return .{ .adapter_index = place.adapter_index, .frontend_index = place.frontend_index };
    return .{ .adapter_index = pin.adapter_index, .frontend_index = pin.frontend_index };
}

fn forgetMissingPin(app: *App, multiplex_id: []const u8, except_key: []const u8) !void {
    const pins = try app.db.listTunerPins();
    defer {
        for (pins) |pin| pin.deinit(app.allocator);
        app.allocator.free(pins);
    }
    for (pins) |pin| {
        if (!std.mem.eql(u8, pin.multiplex_id, multiplex_id) or std.mem.eql(u8, pin.tuner_key, except_key)) continue;
        if (app.muxes.forgetParked(pin.tuner_key)) _ = try app.db.removeTunerPin(pin.tuner_key);
    }
}

const ModeRequest = struct { mode: []const u8 };

/// How DVBZig may use a tuner. Disabling one in use lets its viewers finish.
fn setMode(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const session = guard.requireAdmin(app, req, res) orelse return;
    const adapter_index = parseAdapterIndex(req, res) orelse return;
    const frontend_index = parseFrontendIndex(req, res) orelse return;
    const payload = (req.json(ModeRequest) catch null) orelse {
        reply.json(res, 400, "{\"error\":\"mode must be shared, reserved or disabled\"}");
        return;
    };
    const mode = std.meta.stringToEnum(dvb.TunerMode, payload.mode) orelse {
        reply.json(res, 400, "{\"error\":\"mode must be shared, reserved or disabled\"}");
        return;
    };
    const frontend = app.tuners.snapshot(adapter_index, frontend_index);
    if (!frontend.present) {
        reply.json(res, 404, "{\"error\":\"DVB frontend was not detected\"}");
        return;
    }
    const key = frontend.key.slice();
    try app.db.setTunerMode(key, if (mode == .shared) null else @tagName(mode));
    if (!dvb.tuner_policy.set(app.io, key, mode)) {
        try app.db.setTunerMode(key, null);
        reply.json(res, 409, "{\"error\":\"too many tuners have a mode set\"}");
        return;
    }
    log.info("{s} set adapter{d}/frontend{d} ({s}) to {t}", .{ session.userName(), adapter_index, frontend_index, key, mode });
    app.devices.refreshNow();
    app.muxes.reconcile(&app.mux_streams);
    var out = std.Io.Writer.Allocating.init(res.arena);
    try out.writer.print("{{\"mode\":\"{t}\"}}", .{mode});
    reply.json(res, 200, out.written());
}

const SystemsRequest = struct { systems: []const u8 };

/// Limit a tuner to DVB-T or DVB-T2, or lift the limit with "all". Viewers
/// already on a mux of the other system keep watching.
fn setSystems(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const session = guard.requireAdmin(app, req, res) orelse return;
    const adapter_index = parseAdapterIndex(req, res) orelse return;
    const frontend_index = parseFrontendIndex(req, res) orelse return;
    const payload = (req.json(SystemsRequest) catch null) orelse {
        reply.json(res, 400, "{\"error\":\"systems must be all, DVB-T or DVB-T2\"}");
        return;
    };
    const systems = std.meta.stringToEnum(dvb.TunerSystems, payload.systems) orelse {
        reply.json(res, 400, "{\"error\":\"systems must be all, DVB-T or DVB-T2\"}");
        return;
    };
    const frontend = app.tuners.snapshot(adapter_index, frontend_index);
    if (!frontend.present) {
        reply.json(res, 404, "{\"error\":\"DVB frontend was not detected\"}");
        return;
    }
    const key = frontend.key.slice();
    try app.db.setTunerSystems(key, if (systems == .all) null else @tagName(systems));
    if (!dvb.tuner_policy.setSystems(app.io, key, systems)) {
        try app.db.setTunerSystems(key, null);
        reply.json(res, 409, "{\"error\":\"too many tuners have a restriction set\"}");
        return;
    }
    log.info("{s} limited adapter{d}/frontend{d} ({s}) to {t}", .{ session.userName(), adapter_index, frontend_index, key, systems });
    app.devices.refreshNow();
    app.muxes.reconcile(&app.mux_streams);
    var out = std.Io.Writer.Allocating.init(res.arena);
    try out.writer.print("{{\"systems\":\"{t}\"}}", .{systems});
    reply.json(res, 200, out.written());
}

const LingerRequest = struct {
    /// Null goes back to DVBZIG_TUNER_LINGER_SECONDS.
    seconds: ?u32,
};

fn setLinger(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const session = guard.requireAdmin(app, req, res) orelse return;
    const payload = (req.json(LingerRequest) catch null) orelse {
        reply.json(res, 400, "{\"error\":\"seconds must be a number from 0 to 3600, or null\"}");
        return;
    };
    if (payload.seconds) |seconds| if (seconds > 3600) {
        reply.json(res, 400, "{\"error\":\"seconds must be a number from 0 to 3600, or null\"}");
        return;
    };
    try app.db.setTunerLingerSeconds(payload.seconds);
    app.mux_streams.setLinger(payload.seconds orelse app.settings.tuner_linger_seconds);
    log.info("{s} set the tuner linger to {d} s", .{ session.userName(), app.mux_streams.lingerSeconds() });
    var out = std.Io.Writer.Allocating.init(res.arena);
    try out.writer.print("{{\"linger_seconds\":{d}}}", .{app.mux_streams.lingerSeconds()});
    reply.json(res, 200, out.written());
}

fn signalHistory(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireUser(app, req, res) orelse return;
    const query = try req.query();
    const hours = if (query.get("hours")) |raw|
        std.fmt.parseInt(u16, raw, 10) catch {
            reply.json(res, 400, "{\"error\":\"hours must be an integer between 1 and 168\"}");
            return;
        }
    else
        24;
    if (hours == 0 or hours > 168) {
        reply.json(res, 400, "{\"error\":\"hours must be between 1 and 168\"}");
        return;
    }
    const samples = try app.db.listSignalSamples(hours);
    defer {
        for (samples) |sample| sample.deinit(app.allocator);
        app.allocator.free(samples);
    }
    var out = std.Io.Writer.Allocating.init(res.arena);
    const writer = &out.writer;
    try writer.writeAll("{\"samples\":[");
    for (samples, 0..) |sample, index| {
        if (index > 0) try writer.writeAll(",");
        try writer.print("{{\"adapter_index\":{d},\"frontend_index\":{d},\"locked\":{s},\"strength_percent\":", .{ sample.adapter_index, sample.frontend_index, if (sample.locked) "true" else "false" });
        try optionalInt(writer, sample.strength_percent);
        try writer.writeAll(",\"cnr_db_milli\":");
        try optionalInt(writer, sample.cnr_db_milli);
        try writer.writeAll(",\"cnr_percent\":");
        try optionalInt(writer, sample.cnr_percent);
        try writer.writeAll(",\"bit_error_rate_ppb\":");
        try optionalInt(writer, sample.bit_error_rate_ppb);
        try writer.writeAll(",\"uncorrected_blocks\":");
        try optionalInt(writer, sample.uncorrected_blocks);
        try writer.writeAll(",\"collected_at\":");
        try render.writeString(writer, sample.collected_at);
        try writer.writeAll("}");
    }
    try writer.writeAll("]}");
    reply.json(res, 200, writer.buffered());
}

fn parseTunerIndex(req: *httpz.Request, res: *httpz.Response) ?u8 {
    return parseFrontendCoordinate(req, res, "tuner_index", "invalid tuner index");
}

fn parseAdapterIndex(req: *httpz.Request, res: *httpz.Response) ?u8 {
    return parseFrontendCoordinate(req, res, "adapter_index", "invalid adapter index");
}

fn parseFrontendIndex(req: *httpz.Request, res: *httpz.Response) ?u8 {
    return parseFrontendCoordinate(req, res, "frontend_index", "invalid frontend index");
}

fn parseFrontendCoordinate(req: *httpz.Request, res: *httpz.Response, name: []const u8, message: []const u8) ?u8 {
    const raw = req.param(name) orelse {
        writeInvalidCoordinate(res, message);
        return null;
    };
    return std.fmt.parseInt(u8, raw, 10) catch {
        writeInvalidCoordinate(res, message);
        return null;
    };
}

fn writeInvalidCoordinate(res: *httpz.Response, message: []const u8) void {
    var out = std.Io.Writer.Allocating.init(res.arena);
    out.writer.print("{{\"error\":\"{s}\"}}", .{message}) catch {
        reply.json(res, 400, "{\"error\":\"invalid tuner coordinate\"}");
        return;
    };
    reply.json(res, 400, out.writer.buffered());
}

fn requireWarmPinFrontend(app: *App, res: *httpz.Response, adapter_index: u8, frontend_index: u8) !bool {
    switch (try warmPinFrontendCapability(app, adapter_index, frontend_index)) {
        .ready => return true,
        .missing => reply.json(res, 404, "{\"error\":\"DVB frontend was not detected\"}"),
        .disabled => reply.json(res, 409, "{\"error\":\"this tuner is disabled\"}"),
        .not_terrestrial => reply.json(res, 422, "{\"error\":\"DVB frontend does not support terrestrial DVB-T or DVB-T2\"}"),
        .missing_demux => reply.json(res, 422, "{\"error\":\"DVB frontend has no demux node for a warm MUX reader\"}"),
        .missing_dvr => reply.json(res, 422, "{\"error\":\"DVB frontend has no DVR node for a warm MUX reader\"}"),
    }
    return false;
}

fn warmPinFrontendCapability(app: *App, adapter_index: u8, frontend_index: u8) !WarmPinFrontendCapability {
    // Admission acts on the hardware, so it re-probes rather than trusting a
    // half-second-old view.
    app.devices.refreshNow();
    app.releaseCompletedPins();
    const frontend = app.tuners.snapshot(adapter_index, frontend_index);
    if (!frontend.present) return .missing;
    if (frontend.mode == .disabled) return .disabled;
    if (!frontend.terrestrial) return .not_terrestrial;
    if (!frontend.has_demux) return .missing_demux;
    if (!frontend.has_dvr) return .missing_dvr;
    return .ready;
}

fn sendTunerPins(app: *App, res: *httpz.Response) !void {
    const pins = try app.db.listTunerPins();
    defer {
        for (pins) |pin| pin.deinit(app.allocator);
        app.allocator.free(pins);
    }
    var out = std.Io.Writer.Allocating.init(res.arena);
    const writer = &out.writer;
    try writer.writeAll("{\"pins\":[");
    for (pins, 0..) |pin, index| {
        if (index > 0) try writer.writeAll(",");
        // `tuner_index` can only describe frontend 0. Emitting it for another
        // frontend would make an adapter-only reader silently target the wrong
        // device, so frontend-aware records omit that compatibility field.
        const place = pinPlace(app, pin);
        try writer.print("{{\"adapter_index\":{d},\"frontend_index\":{d}", .{ place.adapter_index, place.frontend_index });
        if (legacyTunerIndex(place.adapter_index, place.frontend_index)) |tuner_index| {
            try writer.print(",\"tuner_index\":{d}", .{tuner_index});
        }
        try writer.writeAll(",\"multiplex_id\":");
        try render.writeString(writer, pin.multiplex_id);
        try writer.writeAll(",\"multiplex_name\":");
        try render.writeString(writer, pin.multiplex_name);
        try writer.print(",\"frequency_hz\":{d},\"delivery_system\":", .{pin.frequency_hz});
        try render.writeString(writer, pin.delivery_system);
        try writer.print(",\"pre_tune\":{s},\"created_at\":", .{if (pin.pre_tune) "true" else "false"});
        try render.writeString(writer, pin.created_at);
        try writer.writeAll("}");
    }
    try writer.writeAll("]}");
    reply.json(res, 200, writer.buffered());
}

fn legacyTunerIndex(adapter_index: u8, frontend_index: u8) ?u8 {
    return if (frontend_index == 0) adapter_index else null;
}

fn optionalNumber(writer: anytype, value: anytype) !void {
    if (value) |number| try writer.print("{d}", .{number}) else try writer.writeAll("null");
}

fn optionalInt(writer: anytype, value: anytype) !void {
    if (value) |present| try writer.print("{d}", .{present}) else try writer.writeAll("null");
}

test "legacy tuner pin index only represents frontend zero" {
    try std.testing.expectEqual(@as(?u8, 3), legacyTunerIndex(3, 0));
    try std.testing.expectEqual(@as(?u8, null), legacyTunerIndex(3, 1));
}
