const std = @import("std");
const httpz = @import("httpz");
const db = @import("../../db.zig");
const lineup = @import("../../lineup.zig");
const playlists = @import("../../playlists.zig");
const app_module = @import("../app.zig");
const App = app_module.App;
const scan = @import("../../control/scan.zig");
const reply = @import("../response.zig");
const compression = @import("../compression.zig");
const trusted_network = @import("../trusted_network.zig");
const logos = @import("../../logos.zig");

/// Playlist and guide exports for players that are not HDHomeRun clients.
///
/// These sit at the server root next to the HDHomeRun surface and share its
/// trusted-network boundary: like the raw stream, they are opened by an
/// external application that has no browser session.
///
/// The root paths serve the *default* playlist, the same one `/lineup.json`
/// gives Plex, so a player and Plex agree on what a channel number means.
/// That is the built-in Freeview lineup unless an operator picks another.
/// Every playlist, the built-in included, is also at `/playlists/<slug>.m3u`
/// and `.xml`, and `/playlists.m3u` lists them all.
pub fn register(router: anytype) void {
    router.get("/lineup.m3u", defaultPlaylist, .{ .data = app_module.media });
    router.get("/xmltv.xml", xmltv, .{ .data = app_module.media });
    router.get("/playlists.m3u", playlistIndex, .{ .data = app_module.media });
    router.get("/playlists/:file", playlistFile, .{ .data = app_module.media });
}

fn deny(app: *App, req: *httpz.Request, res: *httpz.Response) void {
    app.noteMediaRejected(req);
    reply.json(res, 403, "{\"error\":\"export access is limited to DVBZIG_TRUSTED_NETWORKS\"}");
}

/// A rebuilt guide is served for this long. Plex and IPTV players fetch the
/// guide repeatedly and in bursts; the export walks every retained programme.
const xmltv_cache_ms: i64 = 60_000;

fn baseUrl(app: *App, req: *httpz.Request, buffer: []u8) ![]const u8 {
    if (req.header("host")) |host| {
        if (host.len > 0 and host.len < buffer.len - 8) {
            return std.fmt.bufPrint(buffer, "http://{s}", .{host});
        }
    }
    return std.fmt.bufPrint(buffer, "http://127.0.0.1:{d}", .{app.settings.http_port});
}

/// One playlist and the names of every other playlist each of its channels
/// appears in, which become the M3U folders.
const Resolved = struct {
    published: playlists.Published,
    is_default: bool,
    groups: std.StringHashMap(std.ArrayList([]const u8)),
};

/// `slug` null is the default playlist. Null result: no such playlist.
fn resolve(app: *App, arena: std.mem.Allocator, slug: ?[]const u8) !?Resolved {
    const media = app.acquireMediaDb();
    defer media.release();
    // Copied into the arena: the published items borrow these channels, and
    // they must outlive the media connection.
    const owned = try media.db.listChannels();
    defer {
        for (owned) |channel| channel.deinit(app.allocator);
        app.allocator.free(owned);
    }
    const catalogue = try arena.alloc(db.KnownChannel, owned.len);
    for (owned, catalogue) |channel, *copy| copy.* = try dupeChannel(arena, channel);

    const plan = try scan.selectedPlan(media.db);
    const every = try playlists.all(arena, media.db, catalogue, &plan);
    const default_id = try media.db.defaultPlaylistId();
    const chosen = for (every) |published| {
        const matches = if (slug) |wanted| std.mem.eql(u8, published.slug, wanted) else published.id == default_id;
        if (matches) break published;
    } else if (slug == null) every[0] else return null;

    var groups = std.StringHashMap(std.ArrayList([]const u8)).init(arena);
    for (every) |published| {
        // The built-in lineup is everything; as a folder it would say nothing.
        if (published.id == null or published.id == chosen.id) continue;
        for (published.items) |item| {
            const entry = try groups.getOrPut(item.channel.id);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            try entry.value_ptr.append(arena, published.name);
        }
    }
    return .{ .published = chosen, .is_default = chosen.id == default_id, .groups = groups };
}

fn dupeChannel(arena: std.mem.Allocator, channel: db.KnownChannel) !db.KnownChannel {
    var copy = channel;
    copy.id = try arena.dupe(u8, channel.id);
    copy.multiplex_id = try arena.dupe(u8, channel.multiplex_id);
    copy.name = try arena.dupe(u8, channel.name);
    copy.provider = try arena.dupe(u8, channel.provider);
    copy.multiplex_name = try arena.dupe(u8, channel.multiplex_name);
    copy.transmitter_site = try arena.dupe(u8, channel.transmitter_site);
    copy.delivery_system = try arena.dupe(u8, channel.delivery_system);
    copy.last_seen_at = try arena.dupe(u8, channel.last_seen_at);
    copy.broadcast_name = try arena.dupe(u8, channel.broadcast_name);
    return copy;
}

fn hasLogo(app: *App, channel: db.KnownChannel) bool {
    return logos.locate(app.io, app.settings.data_dir, channel.id, &.{ channel.name, channel.broadcast_name }) != null;
}

fn defaultPlaylist(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    if (!trusted_network.allows(app, req)) return deny(app, req, res);
    app.noteMediaRequest(req, "lineup.m3u");
    const resolved = (try resolve(app, res.arena, null)).?;
    try sendM3u(app, req, res, resolved);
}

/// `/playlists/<slug>.m3u` or `/playlists/<slug>.xml`.
fn playlistFile(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    if (!trusted_network.allows(app, req)) return deny(app, req, res);
    const file = req.param("file") orelse "";
    const Format = enum { m3u, xml };
    const format: Format, const slug = if (std.mem.endsWith(u8, file, ".m3u"))
        .{ .m3u, file[0 .. file.len - 4] }
    else if (std.mem.endsWith(u8, file, ".m3u8"))
        .{ .m3u, file[0 .. file.len - 5] }
    else if (std.mem.endsWith(u8, file, ".xml"))
        .{ .xml, file[0 .. file.len - 4] }
    else {
        reply.json(res, 404, "{\"error\":\"ask for <playlist>.m3u or <playlist>.xml\"}");
        return;
    };
    app.noteMediaRequest(req, "playlist");
    const resolved = try resolve(app, res.arena, slug) orelse {
        reply.json(res, 404, "{\"error\":\"no playlist has that name\"}");
        return;
    };
    switch (format) {
        .m3u => try sendM3u(app, req, res, resolved),
        .xml => {
            var url_buffer: [256]u8 = undefined;
            const base = try baseUrl(app, req, &url_buffer);
            reply.text(res, 200, "application/xml; charset=utf-8", try buildXmltv(app, res.arena, resolved.published, base));
        },
    }
}

/// A playlist of playlists, the shape of tvheadend's `/playlist/tags`. VLC and
/// Kodi open each entry as a folder.
fn playlistIndex(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    if (!trusted_network.allows(app, req)) return deny(app, req, res);
    app.noteMediaRequest(req, "playlists.m3u");
    const media = app.acquireMediaDb();
    defer media.release();
    const stored = try media.db.listPlaylists(res.arena);
    var url_buffer: [256]u8 = undefined;
    const base = try baseUrl(app, req, &url_buffer);

    var out = std.Io.Writer.Allocating.init(res.arena);
    const writer = &out.writer;
    try writer.writeAll("#EXTM3U\n");
    try writer.print("#EXTINF:-1,{s}\n{s}/playlists/{s}.m3u\n", .{ playlists.builtin_name, base, playlists.builtin_slug });
    for (stored) |playlist| {
        var name_buffer: [160]u8 = undefined;
        try writer.print("#EXTINF:-1,{s}\n{s}/playlists/{s}.m3u\n", .{ m3uSafe(playlist.input.name, &name_buffer), base, playlist.input.slug });
    }
    reply.text(res, 200, "audio/x-mpegurl; charset=utf-8", writer.buffered());
}

fn sendM3u(app: *App, req: *httpz.Request, res: *httpz.Response, resolved: Resolved) !void {
    var url_buffer: [256]u8 = undefined;
    const base = try baseUrl(app, req, &url_buffer);
    var out = std.Io.Writer.Allocating.init(res.arena);
    const writer = &out.writer;
    try writer.writeAll("#EXTM3U\n");
    for (resolved.published.items) |item| {
        var name_buffer: [160]u8 = undefined;
        const name = m3uSafe(item.channel.name, &name_buffer);
        var group_buffer: [320]u8 = undefined;
        const group = groupTitle(resolved, item, &group_buffer);
        try writer.print("#EXTINF:-1 tvg-id=\"{s}\" tvg-chno=\"{d}\" tvg-name=\"{s}\" channel-id=\"{s}\" group-title=\"{s}\"", .{
            item.channel.id, item.number, name, item.channel.id, group,
        });
        if (hasLogo(app, item.channel)) try writer.print(" tvg-logo=\"{s}/logos/{s}\"", .{ base, item.channel.id });
        if (lineup.isRadio(item.channel.service_type)) try writer.writeAll(" radio=\"true\"");
        try writer.print(",{s}\n", .{name});
        // The default playlist's numbers are the ones `/auto/vN` tunes, which
        // keeps playlists saved before playlists existed working. Any other
        // playlist may reuse a number for a different service, so it links
        // the service itself.
        if (resolved.is_default) {
            try writer.print("{s}/auto/v{d}\n", .{ base, item.number });
        } else {
            try writer.print("{s}/api/v1/channels/{s}/stream\n", .{ base, item.channel.id });
        }
    }
    reply.text(res, 200, "audio/x-mpegurl; charset=utf-8", writer.buffered());
}

/// The playlists a channel also belongs to, `;`-separated as Kodi and TiviMate
/// read it; failing that, what kind of service it is.
fn groupTitle(resolved: Resolved, item: playlists.Item, buffer: []u8) []const u8 {
    const fallback = if (lineup.isRadio(item.channel.service_type)) "Radio" else if (lineup.isHd(item.channel.service_type)) "HD" else "TV";
    // A playlist's own file is one folder named after it, so several playlist
    // files added to one player stay apart.
    if (!resolved.is_default) return m3uSafe(resolved.published.name, buffer);
    const names = resolved.groups.get(item.channel.id) orelse return fallback;
    var writer = std.Io.Writer.fixed(buffer);
    for (names.items, 0..) |name, position| {
        var name_buffer: [160]u8 = undefined;
        const safe = m3uSafe(name, &name_buffer);
        const separator: []const u8 = if (position == 0) "" else ";";
        writer.print("{s}{s}", .{ separator, std.mem.trim(u8, safe, ";") }) catch break;
    }
    const written = writer.buffered();
    return if (written.len == 0) fallback else written;
}

fn xmltv(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    if (!trusted_network.allows(app, req)) return deny(app, req, res);
    app.noteMediaRequest(req, "xmltv.xml");
    const now_ms = std.Io.Clock.awake.now(app.io).toMilliseconds();
    var url_buffer: [256]u8 = undefined;
    const base = try baseUrl(app, req, &url_buffer);
    const gzip = compression.acceptsGzip(req);
    compression.vary(res);
    var cached_plain: ?[]u8 = null;
    {
        app.xmltv_cache.mutex.lockUncancelable(app.io);
        defer app.xmltv_cache.mutex.unlock(app.io);
        const same_base = std.mem.eql(u8, app.xmltv_cache.base[0..app.xmltv_cache.base_len], base);
        if (app.xmltv_cache.body) |body| if (same_base and now_ms - app.xmltv_cache.built_at_ms < xmltv_cache_ms) {
            // Copied: the cached buffer can be replaced by another request
            // while this response is still being written.
            if (!gzip) {
                reply.text(res, 200, xml_type, try res.arena.dupe(u8, body));
                return;
            }
            if (app.xmltv_cache.gzip_body) |packed_body| {
                compression.markGzip(res);
                reply.text(res, 200, xml_type, try res.arena.dupe(u8, packed_body));
                return;
            }
            // Cached plain only: compress it below, once, without rebuilding.
            cached_plain = try res.arena.dupe(u8, body);
        };
    }
    const document = cached_plain orelse blk: {
        const resolved = (try resolve(app, res.arena, null)).?;
        break :blk try buildXmltv(app, res.arena, resolved.published, base);
    };
    // The guide is ~4.6 MB of XML and ~0.7 MB gzipped. Compressed once per
    // build and kept with the cached document.
    const packed_body: ?[]u8 = if (gzip) try compression.gzip(res.arena, document) else null;
    {
        app.xmltv_cache.mutex.lockUncancelable(app.io);
        defer app.xmltv_cache.mutex.unlock(app.io);
        if (cached_plain == null) {
            if (app.allocator.dupe(u8, document)) |copy| {
                if (app.xmltv_cache.body) |old| app.allocator.free(old);
                if (app.xmltv_cache.gzip_body) |old| app.allocator.free(old);
                app.xmltv_cache.body = copy;
                app.xmltv_cache.gzip_body = null;
                app.xmltv_cache.built_at_ms = now_ms;
                @memcpy(app.xmltv_cache.base[0..base.len], base);
                app.xmltv_cache.base_len = base.len;
            } else |_| {}
        }
        // Keep the gzip copy only beside the document it was made from.
        if (packed_body) |value| if (app.xmltv_cache.gzip_body == null and app.xmltv_cache.body != null and app.xmltv_cache.body.?.len == document.len and std.mem.eql(u8, app.xmltv_cache.body.?, document)) {
            app.xmltv_cache.gzip_body = app.allocator.dupe(u8, value) catch null;
        };
    }
    if (packed_body) |value| {
        compression.markGzip(res);
        reply.text(res, 200, xml_type, value);
        return;
    }
    reply.text(res, 200, xml_type, document);
}

const xml_type = "application/xml; charset=utf-8";

/// Drop any cached guide, after a change that alters what it publishes.
pub fn invalidateGuide(app: *App) void {
    app.xmltv_cache.mutex.lockUncancelable(app.io);
    defer app.xmltv_cache.mutex.unlock(app.io);
    app.xmltv_cache.built_at_ms = 0;
}

fn buildXmltv(app: *App, arena: std.mem.Allocator, published: playlists.Published, base: []const u8) ![]const u8 {
    var published_ids = std.StringHashMap(void).init(arena);
    for (published.items) |item| try published_ids.put(item.channel.id, {});
    const media = app.acquireMediaDb();
    defer media.release();
    const programmes = try media.db.exportGuide();
    defer {
        for (programmes) |programme| programme.deinit(app.allocator);
        app.allocator.free(programmes);
    }

    var out = std.Io.Writer.Allocating.init(arena);
    const writer = &out.writer;
    try writer.writeAll("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<tv generator-info-name=\"DVBZig\">\n");
    for (published.items) |item| {
        try writer.writeAll("  <channel id=\"");
        try writeXml(writer, item.channel.id);
        try writer.writeAll("\">\n    <display-name>");
        try writeXml(writer, item.channel.name);
        try writer.print("</display-name>\n    <lcn>{d}</lcn>\n", .{item.number});
        if (hasLogo(app, item.channel)) {
            try writer.writeAll("    <icon src=\"");
            try writeXml(writer, base);
            try writer.print("/logos/{s}\"/>\n", .{item.channel.id});
        }
        try writer.writeAll("  </channel>\n");
    }
    for (programmes) |programme| {
        // Only publish schedules for channels the lineup actually carries, so
        // the guide cannot reference a channel id no client was given.
        if (!published_ids.contains(programme.channel_id)) continue;
        var start_buffer: [24]u8 = undefined;
        var stop_buffer: [24]u8 = undefined;
        const start = xmltvTime(programme.start_at, &start_buffer) orelse continue;
        const stop = xmltvTime(programme.end_at, &stop_buffer) orelse continue;
        try writer.print("  <programme start=\"{s}\" stop=\"{s}\" channel=\"", .{ start, stop });
        try writeXml(writer, programme.channel_id);
        try writer.writeAll("\">\n    <title>");
        try writeXml(writer, programme.title);
        try writer.writeAll("</title>\n");
        if (programme.subtitle.len > 0) {
            try writer.writeAll("    <sub-title>");
            try writeXml(writer, programme.subtitle);
            try writer.writeAll("</sub-title>\n");
        }
        if (programme.description.len > 0) {
            try writer.writeAll("    <desc>");
            try writeXml(writer, programme.description);
            try writer.writeAll("</desc>\n");
        }
        try writeCategories(writer, programme.categories_json);
        // Freeview subtitles are a selectable on-screen track. XMLTV has no
        // element for audio description; it used to be published as
        // "bilingual", which tells a guide the programme is in two languages.
        if (programme.has_subtitles) try writer.writeAll("    <subtitles type=\"onscreen\" />\n");
        try writer.writeAll("  </programme>\n");
    }
    try writer.writeAll("</tv>\n");
    return writer.buffered();
}

/// An EXTINF line ends at the newline and its attributes are double-quoted, so
/// a broadcast name may contain neither.
fn m3uSafe(name: []const u8, buffer: []u8) []const u8 {
    var length: usize = 0;
    for (name) |byte| {
        if (length == buffer.len) break;
        buffer[length] = switch (byte) {
            '\r', '\n', '"' => ' ',
            else => byte,
        };
        length += 1;
    }
    return buffer[0..length];
}

test "playlist names cannot break an EXTINF line" {
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("Film  x  night", m3uSafe("Film\n\"x\" night", &buffer));
}

/// `2026-07-29T10:00:00Z` becomes `20260729100000 +0000`. Stored timestamps are
/// already UTC, so this is a reshuffle rather than a conversion.
fn xmltvTime(value: []const u8, buffer: *[24]u8) ?[]const u8 {
    if (value.len != 20 or value[10] != 'T' or value[19] != 'Z') return null;
    return std.fmt.bufPrint(buffer, "{s}{s}{s}{s}{s}{s} +0000", .{
        value[0..4],   value[5..7],   value[8..10],
        value[11..13], value[14..16], value[17..19],
    }) catch null;
}

/// DVB content descriptors carry a numeric nibble, not a name. XMLTV consumers
/// expect words, so the level-1 nibble is mapped to the usual genre labels.
/// Unknown or undefined values emit nothing rather than a meaningless "0x0".
fn writeCategories(writer: anytype, categories_json: []const u8) !void {
    var index: usize = 0;
    while (std.mem.indexOfScalarPos(u8, categories_json, index, '"')) |open| {
        const close = std.mem.indexOfScalarPos(u8, categories_json, open + 1, '"') orelse return;
        const raw = categories_json[open + 1 .. close];
        index = close + 1;
        const nibble = std.fmt.parseInt(u8, if (std.mem.startsWith(u8, raw, "0x")) raw[2..] else raw, 16) catch continue;
        const name = categoryName(nibble) orelse continue;
        try writer.print("    <category>{s}</category>\n", .{name});
    }
}

fn categoryName(nibble: u8) ?[]const u8 {
    return switch (nibble) {
        0x1 => "Movie / Drama",
        0x2 => "News / Current affairs",
        0x3 => "Show / Game show",
        0x4 => "Sports",
        0x5 => "Children's / Youth",
        0x6 => "Music / Ballet / Dance",
        0x7 => "Arts / Culture",
        0x8 => "Social / Political / Economics",
        0x9 => "Education / Science / Factual",
        0xa => "Leisure / Hobbies",
        else => null,
    };
}

/// Escapes markup and drops anything an XML parser would reject.
///
/// This decodes UTF-8 rather than copying bytes: some received EIT text does
/// not survive decoding cleanly and reaches the database as invalid UTF-8, and
/// a single stray byte makes the whole document unparseable. A guide that is
/// missing one mangled title is far more useful than one no client can read.
pub fn writeXml(writer: anytype, text: []const u8) !void {
    var index: usize = 0;
    while (index < text.len) {
        const length = std.unicode.utf8ByteSequenceLength(text[index]) catch {
            index += 1;
            continue;
        };
        // A corrupt lead byte can claim a longer sequence than remains. Skip
        // just that byte: abandoning the rest would discard good text after it.
        if (index + length > text.len) {
            index += 1;
            continue;
        }
        const sequence = text[index..][0..length];
        const codepoint = std.unicode.utf8Decode(sequence) catch {
            index += 1;
            continue;
        };
        index += length;
        switch (codepoint) {
            '&' => try writer.writeAll("&amp;"),
            '<' => try writer.writeAll("&lt;"),
            '>' => try writer.writeAll("&gt;"),
            '"' => try writer.writeAll("&quot;"),
            '\'' => try writer.writeAll("&apos;"),
            else => if (validXmlCodepoint(codepoint)) try writer.writeAll(sequence),
        }
    }
}

/// The XML 1.0 `Char` production, less the C0/C1 control ranges. Those are
/// technically permitted by XML 1.0 but only ever appear here as decode
/// wreckage, so they are dropped rather than published.
fn validXmlCodepoint(codepoint: u21) bool {
    if (codepoint == '\t' or codepoint == '\n' or codepoint == '\r') return true;
    if (codepoint < 0x20 or (codepoint >= 0x7F and codepoint <= 0x9F)) return false;
    if (codepoint <= 0xD7FF) return true;
    if (codepoint >= 0xE000 and codepoint <= 0xFFFD) return true;
    return codepoint >= 0x10000 and codepoint <= 0x10FFFF;
}

test "xmltv timestamps are reshuffled into the broadcast form" {
    var buffer: [24]u8 = undefined;
    try std.testing.expectEqualStrings("20260729100000 +0000", xmltvTime("2026-07-29T10:00:00Z", &buffer).?);
    // Anything that is not an RFC3339 UTC instant is skipped, not guessed at.
    try std.testing.expect(xmltvTime("2026-07-29 10:00:00", &buffer) == null);
    try std.testing.expect(xmltvTime("", &buffer) == null);
    try std.testing.expect(xmltvTime("2026-07-29T10:00:00+01:00", &buffer) == null);
}

test "xml text is escaped" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try writeXml(&out.writer, "Fish & Chips <\"quoted\">");
    try std.testing.expectEqualStrings("Fish &amp; Chips &lt;&quot;quoted&quot;&gt;", out.writer.buffered());
}

test "undecodable eit text cannot corrupt the document" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    // Real bytes observed in a received title that failed to decode.
    try writeXml(&out.writer, "A\x82\x7f\xa1\xc0\xf6\x9cB");
    try std.testing.expectEqualStrings("AB", out.writer.buffered());

    // Valid multi-byte UTF-8 must survive intact.
    var kept = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer kept.deinit();
    try writeXml(&kept.writer, "Café — naïve ✓");
    try std.testing.expectEqualStrings("Café — naïve ✓", kept.writer.buffered());

    // A sequence truncated by the end of the string must not read past it.
    var truncated = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer truncated.deinit();
    try writeXml(&truncated.writer, "ok\xe2\x82");
    try std.testing.expectEqualStrings("ok", truncated.writer.buffered());
}

test "dvb content nibbles become readable categories" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try writeCategories(&out.writer, "[\"0x3\"]");
    try std.testing.expectEqualStrings("    <category>Show / Game show</category>\n", out.writer.buffered());

    // Undefined (0x0) and reserved (0xf) nibbles carry no meaning to publish.
    var empty = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer empty.deinit();
    try writeCategories(&empty.writer, "[\"0x0\"]");
    try writeCategories(&empty.writer, "[\"0xf\"]");
    try writeCategories(&empty.writer, "[]");
    try std.testing.expectEqualStrings("", empty.writer.buffered());
}
