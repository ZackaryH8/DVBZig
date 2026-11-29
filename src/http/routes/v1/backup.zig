const std = @import("std");
const httpz = @import("httpz");
const database = @import("../../../db.zig");
const hdhomerun = @import("../../../hdhomerun.zig");
const transmitters = @import("../../../dvb/uk_transmitters.zig");
const App = @import("../../app.zig").App;
const guard = @import("../../middleware.zig");
const reply = @import("../../response.zig");
const exports = @import("../exports.zig");

const log = std.log.scoped(.http);

/// Configuration backup and restore (see `db/backup.zig` for what is in a
/// backup). Both are admin-only: a backup with users carries password hashes.
pub fn register(router: anytype) void {
    router.get("/backup", download, .{});
    router.post("/backup/restore", restore, .{});
}

/// `?users=false` leaves the accounts (and their password hashes) out.
fn download(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireAdmin(app, req, res) orelse return;
    const query = try req.query();
    const users_value = query.get("users") orelse "true";
    const include_users = !(std.mem.eql(u8, users_value, "false") or std.mem.eql(u8, users_value, "0"));
    const document = try app.db.exportBackup(res.arena, include_users);
    // The filename is built from a fixed alphabet; the date is the export's.
    const filename = try std.fmt.allocPrint(res.arena, "attachment; filename=\"dvbzig-backup-{s}.json\"", .{dateStamp(document)});
    reply.json(res, 200, document);
    res.header("Content-Disposition", filename);
    res.header("Cache-Control", "no-store");
}

/// `YYYYMMDD` from the document's `created_at`, which SQLite wrote.
fn dateStamp(document: []const u8) [8]u8 {
    var stamp: [8]u8 = "backup00".*;
    const marker = "\"created_at\":\"";
    const start = (std.mem.indexOf(u8, document, marker) orelse return stamp) + marker.len;
    if (start + 10 > document.len) return stamp;
    const date = document[start .. start + 10]; // YYYY-MM-DD
    for ([_]usize{ 0, 1, 2, 3, 5, 6, 8, 9 }, 0..) |from, to| {
        if (!std.ascii.isDigit(date[from])) return "backup00".*;
        stamp[to] = date[from];
    }
    return stamp;
}

fn validSite(_: *const anyopaque, key: []const u8) bool {
    return transmitters.findSite(key) != null;
}

fn validDevice(_: *const anyopaque, id: u32) bool {
    return hdhomerun.validDeviceId(id);
}

fn restore(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const session = guard.requireAdmin(app, req, res) orelse return;
    const body = req.body() orelse {
        reply.json(res, 400, "{\"error\":\"send the backup file as the request body\"}");
        return;
    };
    // Who held sessions before: after the accounts are replaced, every one
    // of them is signed out except the administrator doing the restore.
    const before = try app.db.listUsers();
    defer {
        for (before) |user| user.deinit(app.allocator);
        app.allocator.free(before);
    }
    var seed_bytes: [4]u8 = undefined;
    try app.io.randomSecure(&seed_bytes);
    const device_before = try app.db.hdhomerunDeviceId(std.mem.readInt(u32, &seed_bytes, .big));

    const stats = app.db.restoreBackup(body, .{ .transmitterSite = validSite, .deviceId = validDevice }) catch |err| {
        const message = switch (err) {
            error.InvalidBackup => "{\"error\":\"this is not a DVBZig backup, or it was made by a newer version\"}",
            error.InvalidValue => "{\"error\":\"the backup contains a value this version does not accept; nothing was changed\"}",
            error.NoAdministrator => "{\"error\":\"the backup has no enabled administrator account; nothing was changed\"}",
            error.DatabaseError => return err,
        };
        reply.json(res, 400, message);
        return;
    };

    if (stats.users != null) {
        const requester = try app.db.findUser(session.userName());
        defer if (requester) |user| user.deinit(app.allocator);
        const keep_self = if (requester) |user| user.role == .admin else false;
        for (before) |user| {
            const is_self = std.ascii.eqlIgnoreCase(user.username, session.userName());
            app.invalidateUserSessions(user.username, if (is_self and keep_self) session else null);
        }
    }
    const device_after = try app.db.hdhomerunDeviceId(device_before);
    if (device_after != device_before) app.discovery.setDeviceId(device_after);
    exports.invalidateGuide(app);
    log.info("configuration restored by {s}", .{session.userName()});

    var out = std.Io.Writer.Allocating.init(res.arena);
    const writer = &out.writer;
    try writer.print("{{\"settings\":{s},\"users\":", .{if (stats.settings) "true" else "false"});
    try optional(writer, stats.users);
    try writer.writeAll(",\"playlists\":");
    try optional(writer, stats.playlists);
    try writer.print(",\"playlist_channels_skipped\":{d},\"channels\":", .{stats.playlist_channels_skipped});
    try optional(writer, stats.channels);
    try writer.print(",\"channels_skipped\":{d},\"channel_alternates\":", .{stats.channels_skipped});
    try optional(writer, stats.channel_alternates);
    try writer.print(",\"channel_alternates_skipped\":{d},\"device_id_changed\":{s}}}", .{ stats.channel_alternates_skipped, if (device_after != device_before) "true" else "false" });
    reply.json(res, 200, writer.buffered());
}

fn optional(writer: *std.Io.Writer, value: ?u32) !void {
    if (value) |number| try writer.print("{d}", .{number}) else try writer.writeAll("null");
}

test "the download filename takes its date from the document" {
    try std.testing.expectEqualStrings("20261128", &dateStamp("{\"format\":\"dvbzig-backup\",\"version\":1,\"created_at\":\"2026-11-28T21:00:00Z\"}"));
    try std.testing.expectEqualStrings("backup00", &dateStamp("{}"));
}
