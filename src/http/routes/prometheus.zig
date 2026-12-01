//! `/metrics` in the Prometheus text exposition format (version 0.0.4), the
//! format Prometheus, VictoriaMetrics, Grafana Agent/Alloy and Telegraf all
//! scrape. It carries the same figures as `/api/v1/metrics` and
//! `/api/v1/streams`, shaped for time series: per-tuner signal so reception
//! can be graphed over days, frontend state, and viewers per channel.
//!
//! A scraper has no session cookie, so the route sits behind the same
//! trusted-network boundary as the Plex surface instead of a sign-in. It is a
//! media-class route: a scrape never waits behind the operations API.

const std = @import("std");
const httpz = @import("httpz");
const config = @import("../../config.zig");
const dvb = @import("../../dvb.zig");
const mux_control = @import("../../control/mux_manager.zig");
const streams = @import("../../control/streams.zig");
const app_module = @import("../app.zig");
const App = app_module.App;
const reply = @import("../response.zig");
const trusted_network = @import("../trusted_network.zig");

pub fn register(router: anytype) void {
    router.get("/metrics", metrics, .{ .data = app_module.media });
}

const content_type = "text/plain; version=0.0.4; charset=utf-8";

fn metrics(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    if (!trusted_network.allows(app, req)) {
        reply.text(res, 403, "text/plain; charset=utf-8", "metrics are limited to DVBZIG_TRUSTED_NETWORKS\n");
        return;
    }
    var out = std.Io.Writer.Allocating.init(res.arena);
    const w = &out.writer;

    const process = app.telemetry.snapshot(app.io);
    try family(w, "dvbzig_build_info", "gauge", "Always 1; the version label is the running build.");
    try w.writeAll("dvbzig_build_info{version=\"");
    try escapeLabel(w, config.version);
    try w.writeAll("\"} 1\n");
    try family(w, "dvbzig_uptime_seconds", "gauge", "Seconds since the server started.");
    try w.print("dvbzig_uptime_seconds {d}\n", .{process.uptime_seconds});
    try family(w, "dvbzig_http_requests_total", "counter", "HTTP requests handled.");
    try w.print("dvbzig_http_requests_total {d}\n", .{process.http_requests_total});

    // ---- tuners: RF signal, from the device monitor's latest view ----
    const adapters = try app.devices.snapshot(res.arena);
    try family(w, "dvbzig_frontend_locked", "gauge", "1 when the frontend has carrier and lock.");
    for (adapters) |adapter| for (adapter.frontends[0..adapter.frontend_count]) |frontend| {
        try series(w, "dvbzig_frontend_locked", adapter.index, frontend.index, null);
        try w.print(" {d}\n", .{@intFromBool(frontend.signal.locked)});
    };
    try family(w, "dvbzig_frontend_signal_strength_ratio", "gauge", "Signal strength as the driver reports it, 0 to 1.");
    for (adapters) |adapter| for (adapter.frontends[0..adapter.frontend_count]) |frontend| {
        const value = frontend.signal.strength_percent orelse continue;
        try series(w, "dvbzig_frontend_signal_strength_ratio", adapter.index, frontend.index, null);
        try w.print(" {d:.2}\n", .{@as(f64, @floatFromInt(value)) / 100.0});
    };
    try family(w, "dvbzig_frontend_cnr_decibels", "gauge", "Carrier-to-noise ratio in dB, when the driver reports it in dB.");
    for (adapters) |adapter| for (adapter.frontends[0..adapter.frontend_count]) |frontend| {
        const value = frontend.signal.cnr_db_milli orelse continue;
        try series(w, "dvbzig_frontend_cnr_decibels", adapter.index, frontend.index, null);
        try w.print(" {d:.3}\n", .{@as(f64, @floatFromInt(value)) / 1000.0});
    };
    try family(w, "dvbzig_frontend_bit_error_ratio", "gauge", "Post-FEC bit error ratio.");
    for (adapters) |adapter| for (adapter.frontends[0..adapter.frontend_count]) |frontend| {
        const value = frontend.signal.bit_error_rate_ppb orelse continue;
        try series(w, "dvbzig_frontend_bit_error_ratio", adapter.index, frontend.index, null);
        try w.print(" {e}\n", .{@as(f64, @floatFromInt(value)) / 1e9});
    };
    // A driver counter that resets on retune, so a gauge: use
    // `delta()`/`increase()` with that in mind.
    try family(w, "dvbzig_frontend_uncorrected_blocks", "gauge", "Uncorrectable blocks counted by the driver since its last reset.");
    for (adapters) |adapter| for (adapter.frontends[0..adapter.frontend_count]) |frontend| {
        const value = frontend.signal.uncorrected_blocks orelse continue;
        try series(w, "dvbzig_frontend_uncorrected_blocks", adapter.index, frontend.index, null);
        try w.print(" {d}\n", .{value});
    };

    // ---- tuners: what DVBZig is doing with each one ----
    var runtime: [dvb.max_adapters * dvb.max_frontends]mux_control.Manager.FrontendSnapshot = undefined;
    const frontends = app.muxes.snapshot(&app.mux_streams, &runtime);
    try family(w, "dvbzig_frontend_state", "gauge", "1 for the frontend's current state, 0 for the others.");
    for (frontends) |item| {
        for (std.enums.values(mux_control.Manager.State)) |state| {
            try series(w, "dvbzig_frontend_state", item.adapter_index, item.frontend_index, @tagName(state));
            try w.print(" {d}\n", .{@intFromBool(item.state == state)});
        }
    }
    try family(w, "dvbzig_frontend_in_use_elsewhere", "gauge", "1 when another program on the host holds the frontend.");
    for (frontends) |item| {
        try series(w, "dvbzig_frontend_in_use_elsewhere", item.adapter_index, item.frontend_index, null);
        try w.print(" {d}\n", .{@intFromBool(item.in_use_elsewhere)});
    }
    try family(w, "dvbzig_frontend_frequency_hertz", "gauge", "Frequency the frontend is tuned to, 0 when idle.");
    for (frontends) |item| {
        try series(w, "dvbzig_frontend_frequency_hertz", item.adapter_index, item.frontend_index, null);
        try w.print(" {d}\n", .{item.frequency_hz});
    }
    try family(w, "dvbzig_frontend_clients", "gauge", "Stream clients reading from the frontend's multiplex.");
    for (frontends) |item| {
        try series(w, "dvbzig_frontend_clients", item.adapter_index, item.frontend_index, null);
        try w.print(" {d}\n", .{item.client_count});
    }

    // ---- live streams, aggregated per channel ----
    // Per-session series would be keyed by client address and churn on every
    // channel change; per channel stays bounded by the lineup.
    var sessions_buffer: [streams.max_streams]streams.Registry.Session = undefined;
    const sessions = app.streams.snapshot(&sessions_buffer);
    try family(w, "dvbzig_streams_active", "gauge", "Live streams being served.");
    try w.print("dvbzig_streams_active {d}\n", .{sessions.len});
    var done: [streams.max_streams]bool = @splat(false);
    var viewers_lines: std.Io.Writer.Allocating = .init(res.arena);
    var errors_lines: std.Io.Writer.Allocating = .init(res.arena);
    for (sessions, 0..) |session, index| {
        if (done[index]) continue;
        var viewers: u32 = 0;
        var continuity: u64 = 0;
        for (sessions[index..], index..) |other, other_index| {
            if (!std.mem.eql(u8, other.channelId(), session.channelId())) continue;
            done[other_index] = true;
            viewers += 1;
            continuity += other.continuity_errors;
        }
        try channelSeries(&viewers_lines.writer, "dvbzig_channel_viewers", session);
        try viewers_lines.writer.print(" {d}\n", .{viewers});
        try channelSeries(&errors_lines.writer, "dvbzig_channel_continuity_errors", session);
        try errors_lines.writer.print(" {d}\n", .{continuity});
    }
    // Each family's samples must be contiguous, so both were collected
    // first and are written out one family after the other.
    try family(w, "dvbzig_channel_viewers", "gauge", "Live streams of each channel.");
    try w.writeAll(viewers_lines.written());
    try family(w, "dvbzig_channel_continuity_errors", "gauge", "Continuity-counter gaps in the live streams of each channel.");
    try w.writeAll(errors_lines.written());

    // ---- catalogue and guide ----
    {
        const media = app.acquireMediaDb();
        defer media.release();
        const counts = try media.db.catalogueCounts();
        const programmes = try media.db.epgProgrammeCount();
        try family(w, "dvbzig_multiplexes", "gauge", "Multiplexes in the catalogue.");
        try w.print("dvbzig_multiplexes {d}\n", .{counts.multiplexes});
        try family(w, "dvbzig_channels", "gauge", "Services in the catalogue.");
        try w.print("dvbzig_channels {d}\n", .{counts.channels});
        try family(w, "dvbzig_epg_programmes", "gauge", "Programmes held in the guide.");
        try w.print("dvbzig_epg_programmes {d}\n", .{programmes});
        // Absent until the guide has been collected once, so an alert on its
        // age does not fire on a new installation.
        if (try media.db.epgLastSuccess()) |seconds| {
            try family(w, "dvbzig_epg_last_success_timestamp_seconds", "gauge", "When broadcast guide data was last stored, in Unix seconds.");
            try w.print("dvbzig_epg_last_success_timestamp_seconds {d}\n", .{seconds});
        }
    }
    const scan_state = app.scans.snapshot();
    try family(w, "dvbzig_scan_running", "gauge", "1 while a channel scan is running.");
    try w.print("dvbzig_scan_running {d}\n", .{@intFromBool(scan_state.status == .running)});

    reply.text(res, 200, content_type, out.written());
    res.header("Cache-Control", "no-store");
}

/// The HELP and TYPE lines for one metric family.
fn family(w: *std.Io.Writer, comptime name: []const u8, comptime kind: []const u8, comptime help: []const u8) !void {
    try w.writeAll("# HELP " ++ name ++ " " ++ help ++ "\n# TYPE " ++ name ++ " " ++ kind ++ "\n");
}

/// `name{adapter="0",frontend="1"[,state="..."]}` without the value.
fn series(w: *std.Io.Writer, comptime name: []const u8, adapter: anytype, frontend: anytype, state: ?[]const u8) !void {
    try w.print(name ++ "{{adapter=\"{d}\",frontend=\"{d}\"", .{ adapter, frontend });
    if (state) |value| try w.print(",state=\"{s}\"", .{value});
    try w.writeAll("}");
}

fn channelSeries(w: *std.Io.Writer, comptime name: []const u8, session: streams.Registry.Session) !void {
    try w.writeAll(name ++ "{channel_id=\"");
    try escapeLabel(w, session.channelId());
    try w.writeAll("\",channel=\"");
    try escapeLabel(w, session.channelName());
    try w.writeAll("\"}");
}

/// Label values escape backslash, double quote and newline.
fn escapeLabel(w: *std.Io.Writer, value: []const u8) !void {
    for (value) |byte| switch (byte) {
        '\\' => try w.writeAll("\\\\"),
        '"' => try w.writeAll("\\\""),
        '\n' => try w.writeAll("\\n"),
        else => try w.writeByte(byte),
    };
}

test "label values are escaped" {
    var buffer: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buffer);
    try escapeLabel(&w, "a\"b\\c\nd");
    try std.testing.expectEqualStrings("a\\\"b\\\\c\\nd", w.buffered());
}
