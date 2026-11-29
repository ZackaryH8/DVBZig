const std = @import("std");
const exports = @import("routes/exports.zig");
const hdhomerun = @import("routes/hdhomerun.zig");
const logos = @import("routes/logos.zig");
const prometheus = @import("routes/prometheus.zig");
const v1 = @import("routes/v1.zig");
const web = @import("routes/web.zig");

/// The mount table.  Only two things live at the server root: the operator SPA
/// with its health probes, and the versioned operations API.
///
/// The HDHomeRun surface joins `web` at the root rather than under a version
/// prefix — Plex hard-codes `/discover.json`, `/lineup.json` and
/// `/lineup_status.json`, so those paths are fixed by the protocol and cannot
/// be versioned.
pub fn register(router: anytype) void {
    web.register(router);
    hdhomerun.register(router);
    exports.register(router);
    logos.register(router);
    prometheus.register(router);

    var api_v1 = router.group("/api/v1", .{});
    v1.register(&api_v1);
}

/// A stand-in for httpz's router that records the patterns `register` asks for,
/// so the shape of the mount table can be asserted without standing up a server.
const RecordingRouter = struct {
    allocator: std.mem.Allocator,
    patterns: *std.ArrayList([]const u8),
    prefix: []const u8 = "",

    fn record(self: *RecordingRouter, path: []const u8) void {
        const joined = std.fmt.allocPrint(self.allocator, "{s}{s}", .{ self.prefix, path }) catch @panic("out of memory");
        self.patterns.append(self.allocator, joined) catch @panic("out of memory");
    }

    pub fn get(self: *RecordingRouter, path: []const u8, _: anytype, _: anytype) void {
        self.record(path);
    }
    pub fn post(self: *RecordingRouter, path: []const u8, _: anytype, _: anytype) void {
        self.record(path);
    }
    pub fn put(self: *RecordingRouter, path: []const u8, _: anytype, _: anytype) void {
        self.record(path);
    }
    pub fn head(self: *RecordingRouter, path: []const u8, _: anytype, _: anytype) void {
        self.record(path);
    }
    pub fn delete(self: *RecordingRouter, path: []const u8, _: anytype, _: anytype) void {
        self.record(path);
    }
    pub fn group(self: *RecordingRouter, prefix: []const u8, _: anytype) RecordingRouter {
        return .{ .allocator = self.allocator, .patterns = self.patterns, .prefix = prefix };
    }
};

// httpz resolves a `:name` placeholder only when it spans a whole path segment:
// `getRoute` compares each segment literally unless its first byte is ':'. A
// pattern like `/auto/v:lcn` therefore registers the literal segment "v:lcn",
// matches nothing, and fails as a router-level 404 with no complaint at
// startup — which is exactly how the HDHomeRun stream URL stayed broken.
test "route parameters span whole path segments" {
    const allocator = std.testing.allocator;
    var patterns: std.ArrayList([]const u8) = .empty;
    defer {
        for (patterns.items) |pattern| allocator.free(pattern);
        patterns.deinit(allocator);
    }

    var router: RecordingRouter = .{ .allocator = allocator, .patterns = &patterns };
    register(&router);

    try std.testing.expect(patterns.items.len > 0);
    for (patterns.items) |pattern| {
        var segments = std.mem.splitScalar(u8, pattern, '/');
        while (segments.next()) |segment| {
            const colon = std.mem.indexOfScalar(u8, segment, ':') orelse continue;
            if (colon != 0) {
                std.debug.print("route \"{s}\" has a parameter inside segment \"{s}\"\n", .{ pattern, segment });
                return error.ParameterIsNotAWholeSegment;
            }
        }
    }
}

test {
    _ = exports;
    _ = hdhomerun;
    _ = prometheus;
    _ = v1;
    _ = web;
}
