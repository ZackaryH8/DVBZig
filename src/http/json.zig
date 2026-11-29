const std = @import("std");
const database = @import("../db.zig");
const dvb = @import("../dvb.zig");
const epg_refresh = @import("../control/epg_refresh.zig");
const scan = @import("../control/scan.zig");

/// Renderers allocate from the caller's arena and grow as needed. A fixed
/// response buffer silently becomes a hard failure once the catalogue, guide,
/// or telemetry history outgrows it, so no route may assume a maximum size.
pub fn adapter(allocator: std.mem.Allocator, adapters: []const dvb.Adapter) ![]const u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    const writer = &out.writer;
    try writer.writeAll("{\"adapters\":[");
    for (adapters, 0..) |item, index| {
        if (index > 0) try writer.writeAll(",");
        try writer.print("{{\"index\":{d},\"frontend_count\":{d},\"nodes\":{{\"demux\":{},\"dvr\":{},\"network\":{}}},\"frontends\":[", .{ item.index, item.frontend_count, item.has_demux, item.has_dvr, item.has_network });
        for (item.frontends[0..item.frontend_count], 0..) |frontend, position| {
            if (position > 0) try writer.writeAll(",");
            try frontendJson(writer, frontend);
        }
        try writer.writeAll("]}");
    }
    try writer.writeAll("]}");
    return writer.buffered();
}

pub fn scanStatus(allocator: std.mem.Allocator, state: scan.State) ![]const u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    const writer = &out.writer;
    try writeScan(writer, state);
    return writer.buffered();
}

/// The scan object shared by `/scans/current` and `/operations`.
pub fn writeScan(writer: anytype, state: scan.State) !void {
    try writer.writeAll("{\"status\":");
    try writeString(writer, @tagName(state.status));
    try writer.writeAll(",\"postcode_hint\":");
    try writeString(writer, state.postcodeHint());
    try writer.writeAll(",\"phase\":");
    if (state.phase) |phase| try writeString(writer, @tagName(phase)) else try writer.writeAll("null");
    try writer.print(",\"frequencies_checked\":{d},\"frequencies_total\":{d},\"services_checked\":{d},\"services_total\":{d},\"locked_multiplexes\":{d},\"current_frequency_hz\":{d}", .{ state.checked, state.total, state.services_checked, state.services_total, state.locked_muxes, state.current_frequency_hz });
    try writer.print(",\"services_found\":{d},\"services_without_lcn\":{d},\"services_newly_stale\":{d},\"incomplete_multiplexes\":{d},\"error\":", .{ state.services_found, state.services_without_lcn, state.services_newly_stale, state.incomplete_multiplexes });
    try writeString(writer, state.errorMessage());
    try writer.writeAll("}");
}

/// A guide refresh as the operations UI polls it: the live progress of any run
/// in flight, plus the schedule that will start the next one.
pub fn epgRefreshStatus(allocator: std.mem.Allocator, state: epg_refresh.State, schedule: database.Database.EpgRefreshSchedule) ![]const u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    const writer = &out.writer;
    try writer.writeAll("{\"status\":");
    try writeString(writer, @tagName(state.status));
    try writer.writeAll(",\"trigger\":");
    try writeString(writer, @tagName(state.trigger));
    try writer.print(",\"multiplexes_checked\":{d},\"multiplexes_total\":{d},\"locked_multiplexes\":{d},\"events_stored\":{d},\"current_frequency_hz\":{d},\"error\":", .{ state.checked, state.total, state.locked_muxes, state.events_stored, state.current_frequency_hz });
    try writeString(writer, state.errorMessage());
    try writer.writeAll(",\"schedule\":{\"mode\":");
    try writeString(writer, @tagName(schedule.mode));
    try writer.print(",\"hour\":{d},\"minute\":{d},\"interval_hours\":{d},\"due\":{s},\"last_refresh_at\":", .{ schedule.hour, schedule.minute, schedule.interval_hours, if (schedule.due) "true" else "false" });
    try writeString(writer, schedule.last_refresh_at);
    try writer.writeAll(",\"next_refresh_at\":");
    try writeString(writer, schedule.next_refresh_at);
    try writer.writeAll("}}");
    return writer.buffered();
}

pub fn multiplexes(allocator: std.mem.Allocator, items: []const database.KnownMultiplex) ![]const u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    const writer = &out.writer;
    try writer.writeAll("{\"multiplexes\":[");
    for (items, 0..) |item, index| {
        if (index > 0) try writer.writeAll(",");
        try writer.writeAll("{\"id\":");
        try writeString(writer, item.id);
        try writer.print(",\"frequency_hz\":{d},\"bandwidth_hz\":{d},\"delivery_system\":", .{ item.frequency_hz, item.bandwidth_hz });
        try writeString(writer, item.delivery_system);
        try writer.writeAll(",\"name\":");
        try writeString(writer, item.name);
        try writer.writeAll(",\"last_seen_at\":");
        try writeString(writer, item.last_seen_at);
        try writer.print(",\"channel_count\":{d}}}", .{item.channel_count});
    }
    try writer.writeAll("]}");
    return writer.buffered();
}

/// Per-channel facts the catalogue row does not hold, rendered alongside it.
pub const ChannelDetail = struct {
    /// A logo resolves for this channel (see `logos.zig`).
    has_logo: bool = false,
    /// The operator's fallbacks, in the order they are tried.
    alternates: []const []const u8 = &.{},
    /// Identical copies on other transmitters, found automatically.
    copies: []const []const u8 = &.{},
};

/// `details`, when given, runs parallel to `items`.
pub fn channels(allocator: std.mem.Allocator, items: []const database.KnownChannel, details: ?[]const ChannelDetail) ![]const u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    const writer = &out.writer;
    try writer.writeAll("{\"channels\":[");
    for (items, 0..) |item, index| {
        if (index > 0) try writer.writeAll(",");
        try writer.writeAll("{\"id\":");
        try writeString(writer, item.id);
        try writer.writeAll(",\"multiplex_id\":");
        try writeString(writer, item.multiplex_id);
        try writer.writeAll(",\"logical_channel_number\":");
        if (item.logical_channel_number) |value| try writer.print("{d}", .{value}) else try writer.writeAll("null");
        try writer.writeAll(",\"name\":");
        try writeString(writer, item.name);
        try writer.writeAll(",\"provider\":");
        try writeString(writer, item.provider);
        try writer.writeAll(",\"service_type\":");
        if (item.service_type) |value| try writer.print("{d}", .{value}) else try writer.writeAll("null");
        try writer.writeAll(",\"multiplex_name\":");
        try writeString(writer, item.multiplex_name);
        try writer.writeAll(",\"transmitter_site\":");
        try writeString(writer, item.transmitter_site);
        try writer.print(",\"frequency_hz\":{d},\"delivery_system\":", .{item.frequency_hz});
        try writeString(writer, item.delivery_system);
        try writer.writeAll(",\"last_seen_at\":");
        try writeString(writer, item.last_seen_at);
        try writer.print(",\"is_preferred_region\":{s},\"is_stale\":{s},\"broadcast_visible\":{s},\"is_hidden\":{s}", .{
            if (item.is_preferred_region) "true" else "false",
            if (item.is_stale) "true" else "false",
            if (item.broadcast_visible) "true" else "false",
            if (item.is_hidden) "true" else "false",
        });
        try writer.writeAll(",\"broadcast_name\":");
        try writeString(writer, if (item.broadcast_name.len > 0) item.broadcast_name else item.name);
        try writer.print(",\"has_display_name\":{s}", .{if (item.has_display_name) "true" else "false"});
        if (details) |all| {
            const detail = all[index];
            try writer.writeAll(",\"logo_url\":");
            if (detail.has_logo) try writer.print("\"/logos/{s}\"", .{item.id}) else try writer.writeAll("null");
            try writer.writeAll(",\"alternates\":");
            try writeStrings(writer, detail.alternates);
            try writer.writeAll(",\"copies\":");
            try writeStrings(writer, detail.copies);
        }
        try writer.writeAll("}");
    }
    try writer.writeAll("]}");
    return writer.buffered();
}

fn writeStrings(writer: *std.Io.Writer, values: []const []const u8) !void {
    try writer.writeAll("[");
    for (values, 0..) |value, index| {
        if (index > 0) try writer.writeAll(",");
        try writeString(writer, value);
    }
    try writer.writeAll("]");
}

pub fn epgSources(allocator: std.mem.Allocator, items: []const database.EpgSource) ![]const u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    const writer = &out.writer;
    try writer.writeAll("{\"sources\":[");
    for (items, 0..) |item, index| {
        if (index > 0) try writer.writeAll(",");
        try writer.writeAll("{\"id\":");
        try writeString(writer, item.id);
        try writer.writeAll(",\"kind\":");
        try writeString(writer, item.kind);
        try writer.writeAll(",\"name\":");
        try writeString(writer, item.name);
        try writer.print(",\"enabled\":{s},\"priority\":{d},\"last_refresh_at\":", .{ if (item.enabled) "true" else "false", item.priority });
        try writeString(writer, item.last_refresh_at);
        try writer.writeAll(",\"last_success_at\":");
        try writeString(writer, item.last_success_at);
        try writer.writeAll(",\"last_error\":");
        try writeString(writer, item.last_error);
        try writer.print(",\"programme_count\":{d}}}", .{item.programme_count});
    }
    try writer.writeAll("]}");
    return writer.buffered();
}

pub fn guide(allocator: std.mem.Allocator, items: []const database.EpgProgramme) ![]const u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    const writer = &out.writer;
    try writer.writeAll("{\"programmes\":[");
    for (items, 0..) |item, index| {
        if (index > 0) try writer.writeAll(",");
        try writer.writeAll("{\"id\":");
        try writeString(writer, item.id);
        try writer.writeAll(",\"source_id\":");
        try writeString(writer, item.source_id);
        try writer.writeAll(",\"channel_id\":");
        try writeString(writer, item.channel_id);
        try writer.writeAll(",\"channel_name\":");
        try writeString(writer, item.channel_name);
        try writer.writeAll(",\"logical_channel_number\":");
        if (item.logical_channel_number) |value| try writer.print("{d}", .{value}) else try writer.writeAll("null");
        try writer.writeAll(",\"event_id\":");
        if (item.event_id) |value| try writer.print("{d}", .{value}) else try writer.writeAll("null");
        try writer.writeAll(",\"start_at\":");
        try writeString(writer, item.start_at);
        try writer.writeAll(",\"end_at\":");
        try writeString(writer, item.end_at);
        try writer.writeAll(",\"title\":");
        try writeString(writer, item.title);
        try writer.writeAll(",\"subtitle\":");
        try writeString(writer, item.subtitle);
        try writer.writeAll(",\"description\":");
        try writeString(writer, item.description);
        try writer.writeAll(",\"categories\":");
        if (item.categories_json.len > 0) try writer.writeAll(item.categories_json) else try writer.writeAll("[]");
        try writer.print(",\"has_subtitles\":{s},\"has_audio_description\":{s}", .{ if (item.has_subtitles) "true" else "false", if (item.has_audio_description) "true" else "false" });
        try writer.writeAll(",\"programme_crid\":");
        if (item.programme_crid.len > 0) try writeString(writer, item.programme_crid) else try writer.writeAll("null");
        try writer.writeAll(",\"series_crid\":");
        if (item.series_crid.len > 0) try writeString(writer, item.series_crid) else try writer.writeAll("null");
        try writer.writeAll("}");
    }
    try writer.writeAll("]}");
    return writer.buffered();
}

fn frontendJson(writer: anytype, frontend: dvb.Frontend) !void {
    try writer.print("{{\"index\":{d},\"name\":", .{frontend.index});
    try writeString(writer, frontend.name.slice());
    try writer.writeAll(",\"legacy_type\":");
    try writeString(writer, dvb.legacyTypeName(frontend.legacy_type));
    try writer.print(",\"frequency_min_hz\":{d},\"frequency_max_hz\":{d},\"frequency_step_hz\":{d},\"dvb_api_version\":{{\"raw\":{d},\"major\":{d},\"minor\":{d}}},\"delivery_systems\":[", .{ frontend.frequency_min_hz, frontend.frequency_max_hz, frontend.frequency_step_hz, frontend.api_version, frontend.api_version >> 8, frontend.api_version & 0xff });
    for (frontend.delivery_systems[0..frontend.delivery_system_count], 0..) |system, index| {
        if (index > 0) try writer.writeAll(",");
        try writeString(writer, dvb.deliverySystemName(system));
    }
    try writer.print("],\"capabilities\":{{\"raw\":{d},\"features\":[", .{frontend.caps});
    var first = true;
    const features = [_]struct { bit: u32, label: []const u8 }{ .{ .bit = 0x00000001, .label = "auto inversion" }, .{ .bit = 0x00000200, .label = "auto FEC" }, .{ .bit = 0x00000400, .label = "QPSK" }, .{ .bit = 0x00000800, .label = "QAM-16" }, .{ .bit = 0x00001000, .label = "QAM-32" }, .{ .bit = 0x00002000, .label = "QAM-64" }, .{ .bit = 0x00004000, .label = "QAM-128" }, .{ .bit = 0x00008000, .label = "QAM-256" }, .{ .bit = 0x00010000, .label = "auto QAM" }, .{ .bit = 0x00020000, .label = "auto transmission mode" }, .{ .bit = 0x00040000, .label = "auto bandwidth" }, .{ .bit = 0x00080000, .label = "auto guard interval" }, .{ .bit = 0x00100000, .label = "auto hierarchy" }, .{ .bit = 0x04000000, .label = "multistream" }, .{ .bit = 0x10000000, .label = "second-generation modulation" }, .{ .bit = 0x40000000, .label = "automatic recovery" }, .{ .bit = 0x80000000, .label = "transport-stream mute" } };
    for (features) |feature| {
        if (frontend.caps & feature.bit == 0) continue;
        if (!first) try writer.writeAll(",");
        try writeString(writer, feature.label);
        first = false;
    }
    try writer.writeAll("]},\"usb\":{");
    try textField(writer, "manufacturer", frontend.usb.manufacturer.slice(), true);
    try textField(writer, "product", frontend.usb.product.slice(), false);
    try textField(writer, "serial", frontend.usb.serial.slice(), false);
    try textField(writer, "vendor_id", frontend.usb.vendor_id.slice(), false);
    try textField(writer, "product_id", frontend.usb.product_id.slice(), false);
    try textField(writer, "bus", frontend.usb.bus.slice(), false);
    try textField(writer, "port_path", frontend.usb.port_path.slice(), false);
    try textField(writer, "version", frontend.usb.version.slice(), false);
    try textField(writer, "speed_mbps", frontend.usb.speed_mbps.slice(), false);
    try writer.writeAll("}}");
}

fn textField(writer: anytype, name: []const u8, value: []const u8, first: bool) !void {
    if (!first) try writer.writeAll(",");
    try writeString(writer, name);
    try writer.writeAll(":");
    try writeString(writer, value);
}

/// JSON strings must be valid UTF-8. Broadcast text that did not decode
/// cleanly, or a name truncated mid-character to fit a fixed buffer, is
/// repaired with U+FFFD rather than emitted as bytes a client cannot parse.
pub fn writeString(writer: anytype, value: []const u8) !void {
    try writer.writeAll("\"");
    var index: usize = 0;
    while (index < value.len) {
        const byte = value[index];
        if (byte < 0x80) {
            switch (byte) {
                '"' => try writer.writeAll("\\\""),
                '\\' => try writer.writeAll("\\\\"),
                '\n' => try writer.writeAll("\\n"),
                '\r' => try writer.writeAll("\\r"),
                '\t' => try writer.writeAll("\\t"),
                0...8, 0x0b...0x0c, 0x0e...0x1f, 0x7f => try writer.print("\\u{x:0>4}", .{byte}),
                else => try writer.writeByte(byte),
            }
            index += 1;
            continue;
        }
        const length = std.unicode.utf8ByteSequenceLength(byte) catch {
            try writer.writeAll("\u{fffd}");
            index += 1;
            continue;
        };
        if (index + length > value.len or !std.unicode.utf8ValidateSlice(value[index .. index + length])) {
            try writer.writeAll("\u{fffd}");
            index += 1;
            continue;
        }
        try writer.writeAll(value[index .. index + length]);
        index += length;
    }
    try writer.writeAll("\"");
}

test "json strings repair invalid utf-8 instead of emitting raw bytes" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try writeString(&out.writer, "Caf\xc3\xa9 \xe2\x82 \"x\"");
    try std.testing.expectEqualStrings("\"Caf\xc3\xa9 \u{fffd}\u{fffd} \\\"x\\\"\"", out.writer.buffered());
}

test "renderers grow past any fixed response buffer" {
    var items: [512]database.KnownChannel = undefined;
    for (&items) |*item| item.* = .{
        .id = @constCast("service-0000-0000-0000"),
        .multiplex_id = @constCast("mux-DVB-T-482000000-8000000"),
        .logical_channel_number = 101,
        .name = @constCast("A channel with a reasonably long display name"),
        .provider = @constCast("A provider name"),
        .service_type = 1,
        .multiplex_name = @constCast("C22 BBC A"),
        .transmitter_site = @constCast("Crystal Palace"),
        .frequency_hz = 482_000_000,
        .delivery_system = @constCast("DVB-T"),
        .last_seen_at = @constCast("2026-07-27 09:54:14"),
        .is_preferred_region = false,
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body = try channels(arena.allocator(), &items, null);
    try std.testing.expect(body.len > 64 * 1024);
    try std.testing.expect(std.mem.startsWith(u8, body, "{\"channels\":["));
    try std.testing.expect(std.mem.endsWith(u8, body, "]}"));
}
