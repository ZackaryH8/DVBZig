const std = @import("std");

/// Process-local operational counters. Requests are handled on several
/// threads, so the counter is atomic.
pub const Registry = struct {
    started_at: i64,
    http_requests_total: std.atomic.Value(u64) = .init(0),

    pub fn init(io: std.Io) Registry {
        return .{ .started_at = std.Io.Clock.awake.now(io).toSeconds() };
    }

    pub fn recordRequest(self: *Registry) void {
        _ = self.http_requests_total.fetchAdd(1, .monotonic);
    }

    pub fn snapshot(self: *const Registry, io: std.Io) Snapshot {
        const elapsed = std.Io.Clock.awake.now(io).toSeconds() - self.started_at;
        return .{
            .uptime_seconds = @intCast(@max(elapsed, 0)),
            .http_requests_total = self.http_requests_total.load(.monotonic),
        };
    }
};

pub const Snapshot = struct {
    uptime_seconds: u64,
    http_requests_total: u64,
};

test "registry reports request count and a non-negative uptime" {
    var registry = Registry.init(std.testing.io);
    registry.recordRequest();
    registry.recordRequest();
    const snapshot = registry.snapshot(std.testing.io);
    try std.testing.expectEqual(@as(u64, 2), snapshot.http_requests_total);
    try std.testing.expect(snapshot.uptime_seconds >= 0);
}
