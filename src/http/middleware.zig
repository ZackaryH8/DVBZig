const std = @import("std");
const auth = @import("../auth.zig");
const httpz = @import("httpz");
const App = @import("app.zig").App;
const reply = @import("response.zig");

/// Request guards shared by every resource router.  Each returns `null` after
/// writing the rejection response, so a handler body starts with a single
/// `orelse return` line rather than repeating the whole ladder.
/// Only the identity check.  Reserved for the routes that must stay reachable
/// while a forced password change is outstanding: `/me`, logout, and the
/// bootstrap password change itself.
pub fn session(app: *App, req: *httpz.Request, res: *httpz.Response) ?*auth.Session {
    const token = req.cookies().get("dvbzig_session") orelse {
        reply.json(res, 401, "{\"error\":\"authentication required\"}");
        return null;
    };
    const found = app.findSession(token) orelse {
        reply.json(res, 401, "{\"error\":\"authentication required\"}");
        return null;
    };
    return found;
}

/// The default guard: authenticated and not blocked behind a forced password
/// change.
pub fn requireUser(app: *App, req: *httpz.Request, res: *httpz.Response) ?*auth.Session {
    const found = session(app, req, res) orelse return null;
    if (found.must_change_password) {
        reply.json(res, 403, "{\"error\":\"password change required\"}");
        return null;
    }
    return found;
}

/// `requireUser` plus the administrator role.
pub fn requireAdmin(app: *App, req: *httpz.Request, res: *httpz.Response) ?*auth.Session {
    const found = requireUser(app, req, res) orelse return null;
    if (found.role != .admin) {
        reply.json(res, 403, "{\"error\":\"admin role required\"}");
        return null;
    }
    return found;
}

pub fn validUsername(username: []const u8) bool {
    if (username.len == 0 or username.len > 64) return false;
    for (username) |character| {
        if (!(std.ascii.isAlphanumeric(character) or character == '_' or character == '-' or character == '.')) return false;
    }
    return true;
}

pub fn validGuideTimestamp(value: []const u8) bool {
    if (value.len != 20) return false;
    const fixed = [_]struct { index: usize, byte: u8 }{
        .{ .index = 4, .byte = '-' },  .{ .index = 7, .byte = '-' },
        .{ .index = 10, .byte = 'T' }, .{ .index = 13, .byte = ':' },
        .{ .index = 16, .byte = ':' }, .{ .index = 19, .byte = 'Z' },
    };
    for (fixed) |item| if (value[item.index] != item.byte) return false;
    for (value, 0..) |byte, index| switch (index) {
        4, 7, 10, 13, 16, 19 => {},
        else => if (!std.ascii.isDigit(byte)) return false,
    };
    return true;
}

test "guide timestamps remain RFC3339 UTC only" {
    try std.testing.expect(validGuideTimestamp("2026-07-26T20:00:00Z"));
    try std.testing.expect(!validGuideTimestamp("2026-07-26T20:00:00+01:00"));
}
