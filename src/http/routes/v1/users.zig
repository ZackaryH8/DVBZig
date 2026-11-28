const std = @import("std");

const log = std.log.scoped(.auth);
const auth = @import("../../../auth.zig");
const db = @import("../../../db.zig");
const httpz = @import("httpz");
const render = @import("../../json.zig");
const App = @import("../../app.zig").App;
const guard = @import("../../middleware.zig");
const passwords = @import("auth.zig");
const reply = @import("../../response.zig");

const UserCreate = struct { username: ?[]const u8 = null, password: ?[]const u8 = null, role: ?[]const u8 = null };
const UserRoleUpdate = struct { role: ?[]const u8 = null };
const PasswordReset = struct { password: ?[]const u8 = null };

/// User administration.  Every route here is admin-only.
pub fn register(router: anytype) void {
    router.get("/users", list, .{});
    router.post("/users", create, .{});
    router.put("/users/:username", updateRole, .{});
    router.post("/users/:username/reset-password", resetPassword, .{});
    router.post("/users/:username/disable", disable, .{});
    router.post("/users/:username/enable", enable, .{});
    router.post("/users/:username/sign-out", signOut, .{});
}

fn list(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    _ = guard.requireAdmin(app, req, res) orelse return;
    try sendUsers(app, res);
}

fn create(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const session = guard.requireAdmin(app, req, res) orelse return;
    const payload = req.json(UserCreate) catch {
        reply.json(res, 400, "{\"error\":\"invalid user payload\"}");
        return;
    } orelse {
        reply.json(res, 400, "{\"error\":\"invalid user payload\"}");
        return;
    };
    const username = payload.username orelse {
        reply.json(res, 400, "{\"error\":\"username required\"}");
        return;
    };
    const password = payload.password orelse {
        reply.json(res, 400, "{\"error\":\"password required\"}");
        return;
    };
    const role = parseRole(payload.role) orelse {
        reply.json(res, 400, "{\"error\":\"role must be admin or viewer\"}");
        return;
    };
    if (!guard.validUsername(username) or !passwords.validPassword(password)) {
        reply.json(res, 400, "{\"error\":\"username or password is invalid\"}");
        return;
    }
    const hash = try auth.hashPassword(app.allocator, app.io, password);
    defer app.allocator.free(hash);
    app.db.createUser(username, hash, role) catch {
        reply.json(res, 409, "{\"error\":\"username is already in use\"}");
        return;
    };
    log.info("{s} created the {t} account {s}", .{ session.userName(), role, username });
    try sendUsers(app, res);
}

fn updateRole(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const session = guard.requireAdmin(app, req, res) orelse return;
    const username = target(req, res) orelse return;
    const payload = req.json(UserRoleUpdate) catch {
        reply.json(res, 400, "{\"error\":\"invalid user payload\"}");
        return;
    } orelse {
        reply.json(res, 400, "{\"error\":\"invalid user payload\"}");
        return;
    };
    const role = parseRole(payload.role) orelse {
        reply.json(res, 400, "{\"error\":\"role must be admin or viewer\"}");
        return;
    };
    if (std.mem.eql(u8, session.userName(), username)) {
        reply.json(res, 409, "{\"error\":\"change your own access through another administrator\"}");
        return;
    }
    const current = (try app.db.findUser(username)) orelse {
        reply.json(res, 404, "{\"error\":\"user was not found\"}");
        return;
    };
    defer current.deinit(app.allocator);
    if (current.role == .admin and role != .admin and try app.db.enabledAdminCount() <= 1) {
        reply.json(res, 409, "{\"error\":\"at least one enabled administrator is required\"}");
        return;
    }
    _ = try app.db.updateUserRole(username, role);
    app.invalidateUserSessions(username, null);
    log.info("{s} changed {s} from {t} to {t}; their sessions were signed out", .{ session.userName(), username, current.role, role });
    try sendUsers(app, res);
}

fn resetPassword(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const session = guard.requireAdmin(app, req, res) orelse return;
    const username = target(req, res) orelse return;
    const payload = req.json(PasswordReset) catch {
        reply.json(res, 400, "{\"error\":\"invalid password payload\"}");
        return;
    } orelse {
        reply.json(res, 400, "{\"error\":\"password required\"}");
        return;
    };
    const password = payload.password orelse {
        reply.json(res, 400, "{\"error\":\"password required\"}");
        return;
    };
    if (!passwords.validPassword(password)) {
        reply.json(res, 400, "{\"error\":\"password must be 12-256 characters\"}");
        return;
    }
    const hash = try auth.hashPassword(app.allocator, app.io, password);
    defer app.allocator.free(hash);
    if (!try app.db.resetUserPassword(username, hash)) {
        reply.json(res, 404, "{\"error\":\"enabled user was not found\"}");
        return;
    }
    app.invalidateUserSessions(username, null);
    log.info("{s} reset the password of {s}; their sessions were signed out", .{ session.userName(), username });
    reply.json(res, 200, "{\"ok\":true}");
}

fn disable(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const session = guard.requireAdmin(app, req, res) orelse return;
    const username = target(req, res) orelse return;
    if (std.mem.eql(u8, session.userName(), username)) {
        reply.json(res, 409, "{\"error\":\"you cannot disable your own account\"}");
        return;
    }
    const current = (try app.db.findUser(username)) orelse {
        reply.json(res, 404, "{\"error\":\"enabled user was not found\"}");
        return;
    };
    defer current.deinit(app.allocator);
    if (current.role == .admin and try app.db.enabledAdminCount() <= 1) {
        reply.json(res, 409, "{\"error\":\"at least one enabled administrator is required\"}");
        return;
    }
    _ = try app.db.setUserDisabled(username, true);
    app.invalidateUserSessions(username, null);
    log.info("{s} disabled the account {s}", .{ session.userName(), username });
    try sendUsers(app, res);
}

fn enable(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const session = guard.requireAdmin(app, req, res) orelse return;
    const username = target(req, res) orelse return;
    // `findUser` deliberately hides disabled accounts, so enable is idempotent
    // for existing disabled users and reports a clear error otherwise.
    if (!try app.db.setUserDisabled(username, false)) {
        reply.json(res, 404, "{\"error\":\"disabled user was not found\"}");
        return;
    }
    log.info("{s} re-enabled the account {s}", .{ session.userName(), username });
    try sendUsers(app, res);
}

/// End every session of an account, for a lost or shared device.
fn signOut(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const session = guard.requireAdmin(app, req, res) orelse return;
    const username = target(req, res) orelse return;
    const keep = if (std.mem.eql(u8, session.userName(), username)) session else null;
    app.invalidateUserSessions(username, keep);
    log.info("{s} signed out every {s}session of {s}", .{ session.userName(), if (keep != null) "other " else "", username });
    try sendUsers(app, res);
}

fn sendUsers(app: *App, res: *httpz.Response) !void {
    const users = try app.db.listUsers();
    defer {
        for (users) |user| user.deinit(app.allocator);
        app.allocator.free(users);
    }
    var out = std.Io.Writer.Allocating.init(res.arena);
    const writer = &out.writer;
    try writer.writeAll("{\"users\":[");
    for (users, 0..) |user, index| {
        if (index > 0) try writer.writeAll(",");
        try writer.writeAll("{\"username\":");
        try render.writeString(writer, user.username);
        try writer.print(",\"role\":\"{s}\",\"must_change_password\":{s},\"disabled\":{s},\"active_sessions\":{d},\"created_at\":", .{ @tagName(user.role), if (user.must_change_password) "true" else "false", if (user.disabled) "true" else "false", app.sessions.countFor(user.username, app.now()) });
        try render.writeString(writer, user.created_at);
        try writer.writeAll("}");
    }
    try writer.writeAll("]}");
    reply.json(res, 200, writer.buffered());
}

fn parseRole(value: ?[]const u8) ?db.Role {
    const raw = value orelse return null;
    if (std.mem.eql(u8, raw, "admin")) return .admin;
    if (std.mem.eql(u8, raw, "viewer")) return .viewer;
    return null;
}

fn target(req: *httpz.Request, res: *httpz.Response) ?[]const u8 {
    const username = req.param("username") orelse {
        reply.json(res, 400, "{\"error\":\"username required\"}");
        return null;
    };
    if (!guard.validUsername(username)) {
        reply.json(res, 400, "{\"error\":\"invalid username\"}");
        return null;
    }
    return username;
}
