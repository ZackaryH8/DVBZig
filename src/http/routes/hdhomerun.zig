const std = @import("std");
const hdhomerun = @import("../../hdhomerun.zig");
const httpz = @import("httpz");
const lineup = @import("../../lineup.zig");
const playlists = @import("../../playlists.zig");
const render = @import("../json.zig");
const app_module = @import("../app.zig");
const App = app_module.App;
const scan = @import("../../control/scan.zig");
const reply = @import("../response.zig");
const stream_session = @import("../stream_session.zig");
const trusted_network = @import("../trusted_network.zig");
const config = @import("../../config.zig");
const exports = @import("exports.zig");
const ssdp = @import("../../hdhomerun/ssdp.zig");

/// The HDHomeRun device surface Plex expects.
///
/// These paths are deliberately unversioned and sit at the server root: Plex
/// hard-codes `/discover.json`, `/lineup.json` and `/lineup_status.json`, so
/// they are fixed by the protocol rather than by this project's API policy.
///
/// None of them are cookie-authenticated, for the same reason the raw stream
/// endpoint is not: Plex is a separate process with no browser session. The
/// trusted-network allow-list is the boundary for the whole surface.
pub fn register(router: anytype) void {
    router.get("/discover.json", discover, .{ .data = app_module.media });
    router.get("/device.xml", deviceDescription, .{ .data = app_module.media });
    router.head("/discover.json", discover, .{ .data = app_module.media });
    router.get("/lineup.json", lineupJson, .{ .data = app_module.media });
    router.head("/lineup.json", lineupJson, .{ .data = app_module.media });
    router.get("/lineup_status.json", lineupStatus, .{ .data = app_module.media });
    router.post("/lineup.post", lineupPost, .{ .data = app_module.media });
    // httpz only treats a whole path segment as a parameter, so the `v` prefix
    // HDHomeRun puts on virtual-channel URLs cannot be part of the pattern —
    // `/auto/v:lcn` registers the literal segment `v:lcn` and never matches.
    // The prefix is stripped in the handler instead.
    router.get("/auto/:lcn", autoStream, .{ .data = app_module.media });
    router.head("/auto/:lcn", autoHead, .{ .data = app_module.media });
}

fn deny(app: *App, req: *httpz.Request, res: *httpz.Response) void {
    app.noteMediaRejected(req);
    reply.json(res, 403, "{\"error\":\"HDHomeRun access is limited to DVBZIG_TRUSTED_NETWORKS\"}");
}

/// The address a client should use to reach us. Taken from the request's Host
/// header because only the client knows which of this host's addresses it can
/// route to; falling back to the configured port covers a Host-less request.
fn baseUrl(app: *App, req: *httpz.Request, buffer: []u8) ![]const u8 {
    if (req.header("host")) |host| {
        if (host.len > 0 and host.len < buffer.len - 8) {
            return std.fmt.bufPrint(buffer, "http://{s}", .{host});
        }
    }
    return std.fmt.bufPrint(buffer, "http://127.0.0.1:{d}", .{app.settings.http_port});
}

fn tunerCount(app: *App) u8 {
    return app.tuners.presentCount();
}

fn discover(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    if (!trusted_network.allows(app, req)) return deny(app, req, res);
    app.noteMediaRequest(req, "discover.json");
    const media = app.acquireMediaDb();
    defer media.release();
    const settings = try media.db.appSettings();
    defer settings.deinit(app.allocator);
    // The seed is only consumed the first time, when the id is generated.
    var seed_bytes: [4]u8 = undefined;
    try app.io.randomSecure(&seed_bytes);
    const device_id = try media.db.hdhomerunDeviceId(std.mem.readInt(u32, &seed_bytes, .big));
    var url_buffer: [256]u8 = undefined;
    const base = try baseUrl(app, req, &url_buffer);

    var out = std.Io.Writer.Allocating.init(res.arena);
    const writer = &out.writer;
    try writer.writeAll("{\"FriendlyName\":");
    try render.writeString(writer, settings.instance_name);
    // Plex matches on the manufacturer and model to decide that a device is an
    // HDHomeRun at all, so these identify the emulated hardware rather than
    // DVBZig. The firmware name is the DVB-T variant.
    try writer.writeAll(",\"Manufacturer\":\"Silicondust\",\"ModelNumber\":\"HDHR4-2DT\",\"FirmwareName\":\"hdhomerun4_dvbt\"");
    try writer.print(",\"FirmwareVersion\":\"20200101\",\"DeviceID\":\"{X:0>8}\",\"DeviceAuth\":\"dvbzig\",\"TunerCount\":{d}", .{ device_id, @max(tunerCount(app), 1) });
    try writer.writeAll(",\"BaseURL\":");
    try render.writeString(writer, base);
    try writer.writeAll(",\"LineupURL\":");
    var lineup_buffer: [280]u8 = undefined;
    try render.writeString(writer, try std.fmt.bufPrint(&lineup_buffer, "{s}/lineup.json", .{base}));
    try writer.writeAll("}");
    reply.json(res, 200, writer.buffered());
}

/// The UPnP device description that SSDP's LOCATION points at. A `Basic:1`
/// device whose presentation URL is the web console (see `hdhomerun/ssdp.zig`
/// for why it is not a MediaServer).
fn deviceDescription(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    if (!trusted_network.allows(app, req)) return deny(app, req, res);
    const media = app.acquireMediaDb();
    defer media.release();
    const settings = try media.db.appSettings();
    defer settings.deinit(app.allocator);
    const device_id = @atomicLoad(u32, &app.discovery.device_id, .acquire);
    var uuid_buffer: [36]u8 = undefined;
    var url_buffer: [256]u8 = undefined;
    const base = try baseUrl(app, req, &url_buffer);

    var out = std.Io.Writer.Allocating.init(res.arena);
    const writer = &out.writer;
    try writer.writeAll("<?xml version=\"1.0\" encoding=\"utf-8\"?>\n" ++
        "<root xmlns=\"urn:schemas-upnp-org:device-1-0\">\n" ++
        "  <specVersion><major>1</major><minor>0</minor></specVersion>\n  <URLBase>");
    try exports.writeXml(writer, base);
    try writer.writeAll("</URLBase>\n  <device>\n    <deviceType>" ++ ssdp.device_type ++ "</deviceType>\n    <friendlyName>");
    try exports.writeXml(writer, settings.instance_name);
    try writer.print("</friendlyName>\n    <manufacturer>DVBZig</manufacturer>\n    <modelName>DVBZig</modelName>\n" ++
        "    <modelDescription>DVB-T/T2 network tuner</modelDescription>\n    <modelNumber>" ++ config.version ++ "</modelNumber>\n" ++
        "    <serialNumber>{X:0>8}</serialNumber>\n    <UDN>uuid:{s}</UDN>\n    <presentationURL>", .{ device_id, ssdp.uuidFor(&uuid_buffer, device_id) });
    try exports.writeXml(writer, base);
    try writer.writeAll("/</presentationURL>\n  </device>\n</root>\n");
    reply.text(res, 200, "text/xml; charset=utf-8", writer.buffered());
}

/// The default playlist in HDHomeRun's shape: one entry per channel number.
/// Unless an operator chose otherwise that is the built-in Freeview lineup,
/// with the regional variant chosen by `lineup.resolve`.
fn lineupJson(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    if (!trusted_network.allows(app, req)) return deny(app, req, res);
    app.noteMediaRequest(req, "lineup.json");
    const media = app.acquireMediaDb();
    defer media.release();
    const catalogue = try media.db.listChannels();
    defer {
        for (catalogue) |channel| channel.deinit(app.allocator);
        app.allocator.free(catalogue);
    }
    const plan = try scan.selectedPlan(media.db);
    const published = (try playlists.lookup(res.arena, media.db, catalogue, &plan, null)).?;
    var url_buffer: [256]u8 = undefined;
    const base = try baseUrl(app, req, &url_buffer);

    var out = std.Io.Writer.Allocating.init(res.arena);
    const writer = &out.writer;
    try writer.writeAll("[");
    var written: usize = 0;
    for (published.items) |entry| {
        // Plex treats every lineup entry as a television channel.
        if (!lineup.isTelevision(entry.channel.service_type)) continue;
        if (written > 0) try writer.writeAll(",");
        written += 1;
        const number = entry.number;
        try writer.print("{{\"GuideNumber\":\"{d}\",\"GuideName\":", .{number});
        try render.writeString(writer, entry.channel.name);
        try writer.writeAll(",\"URL\":");
        var stream_buffer: [300]u8 = undefined;
        try render.writeString(writer, try std.fmt.bufPrint(&stream_buffer, "{s}/auto/v{d}", .{ base, number }));
        // Real tuners mark HD services and name the video codec; Plex uses
        // these to pick the right quality and transcode path up front.
        if (lineup.isHd(entry.channel.service_type)) try writer.writeAll(",\"HD\":1");
        if (lineup.videoCodec(entry.channel.service_type)) |codec| try writer.print(",\"VideoCodec\":\"{s}\"", .{codec});
        try writer.writeAll("}");
    }
    try writer.writeAll("]");
    reply.json(res, 200, writer.buffered());
}

fn lineupStatus(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    if (!trusted_network.allows(app, req)) return deny(app, req, res);
    app.noteMediaRequest(req, "lineup_status.json");
    const scanning = app.scans.snapshot().status == .running;
    var out = std.Io.Writer.Allocating.init(res.arena);
    const writer = &out.writer;
    try writer.print("{{\"ScanInProgress\":{d},\"ScanPossible\":{d},\"Source\":\"Antenna\",\"SourceList\":[\"Antenna\"]}}", .{
        if (scanning) @as(u8, 1) else 0,
        if (scanning) @as(u8, 0) else 1,
    });
    reply.json(res, 200, writer.buffered());
}

/// Clients offer a "rescan" button that posts here. DVBZig scans against a
/// configured transmitter plan chosen in Settings, not against whatever the
/// client asks for, so this reports success without starting anything and
/// leaves scanning to the operations UI.
fn lineupPost(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    if (!trusted_network.allows(app, req)) return deny(app, req, res);
    reply.empty(res, 204);
}

/// The per-channel stream URL advertised in `lineup.json`. The number is the
/// default playlist's, so it is resolved through that same playlist.
fn autoHead(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return stream_session.head(app, req, res);
}

fn autoStream(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    if (!trusted_network.allows(app, req)) return deny(app, req, res);
    const segment = req.param("lcn") orelse {
        reply.json(res, 400, "{\"error\":\"invalid channel number\"}");
        return;
    };
    // HDHomeRun names virtual channels `vNNN`; the prefix is part of the path,
    // not of the number. It is required, so that `/auto/101` — which real
    // hardware does not serve — is rejected rather than quietly accepted.
    if (segment.len < 2 or (segment[0] != 'v' and segment[0] != 'V')) {
        reply.json(res, 400, "{\"error\":\"invalid channel number\"}");
        return;
    }
    const raw = segment[1..];
    const number = std.fmt.parseInt(u32, raw, 10) catch {
        reply.json(res, 400, "{\"error\":\"invalid channel number\"}");
        return;
    };
    var owned: [128]u8 = undefined;
    const channel_id = blk: {
        const media = app.acquireMediaDb();
        defer media.release();
        const catalogue = try media.db.listChannels();
        defer {
            for (catalogue) |channel| channel.deinit(app.allocator);
            app.allocator.free(catalogue);
        }
        const plan = try scan.selectedPlan(media.db);
        const published = (try playlists.lookup(res.arena, media.db, catalogue, &plan, null)).?;
        const found = if (playlists.findNumber(published, number)) |entry| entry.channel.id else {
            res.header("X-HDHomeRun-Error", "801 Unknown Channel");
            reply.json(res, 404, "{\"error\":\"channel number is not in the lineup\"}");
            return;
        };
        if (found.len > owned.len) {
            reply.json(res, 500, "{\"error\":\"channel id is unexpectedly long\"}");
            return;
        }
        @memcpy(owned[0..found.len], found);
        break :blk owned[0..found.len];
    };
    // `openById` owns the response from the header write onwards.
    return stream_session.openById(app, req, res, channel_id);
}

test "hdhomerun device ids render as eight uppercase hex digits" {
    var buffer: [16]u8 = undefined;
    const text = try std.fmt.bufPrint(&buffer, "{X:0>8}", .{hdhomerun.deviceIdFromSeed(0x0034567F)});
    try std.testing.expectEqual(@as(usize, 8), text.len);
    for (text) |byte| try std.testing.expect(std.ascii.isHex(byte) and !std.ascii.isLower(byte));
}
