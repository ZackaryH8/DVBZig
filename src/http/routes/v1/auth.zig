const std = @import("std");

const log = std.log.scoped(.auth);
const auth = @import("../../../auth.zig");
const httpz = @import("httpz");
const app_module = @import("../../app.zig");
const App = app_module.App;
const guard = @import("../../middleware.zig");
const reply = @import("../../response.zig");
const trusted_network = @import("../../trusted_network.zig");

const Login = struct {
    username: ?[]const u8 = null,
    password: ?[]const u8 = null,
};

const BootstrapPassword = struct {
    password: ?[]const u8 = null,
};

const PasswordChange = struct {
    current_password: ?[]const u8 = null,
    password: ?[]const u8 = null,
};

/// Session lifecycle and the current identity.  Login, logout, `/me` and the
/// bootstrap password change deliberately use the bare `session` guard so they
/// remain reachable while a forced password change is outstanding.
pub fn register(router: anytype) void {
    router.post("/auth/login", login, .{ .data = app_module.login });
    router.get("/auth/bootstrap-status", bootstrapStatus, .{});
    router.post("/auth/logout", logout, .{});
    router.post("/auth/bootstrap-password", bootstrapPassword, .{});
    router.post("/auth/password", changePassword, .{});
    router.get("/me", me, .{});
}

fn login(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const payload = req.json(Login) catch {
        reply.json(res, 400, "{\"error\":\"invalid credentials\"}");
        return;
    } orelse {
        reply.json(res, 400, "{\"error\":\"username required\"}");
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
    if (!guard.validUsername(username) or password.len > 256) {
        reply.json(res, 400, "{\"error\":\"invalid credentials\"}");
        return;
    }
    const address = trusted_network.clientBytes(req);
    const user = (try app.db.findUser(username)) orelse {
        // Spend the same time as a wrong password, so a response time does
        // not reveal which usernames exist.
        _ = auth.verifyPassword(app.allocator, app.io, app.dummyHash(), password);
        app.login_limiter.recordFailure(app.io, address, app.now());
        // The name is not echoed: an unknown "username" is often a password
        // typed into the wrong box.
        log.warn("failed sign-in from {f}: no enabled account has that username", .{req.address});
        reply.json(res, 401, "{\"error\":\"invalid credentials\"}");
        return;
    };
    defer user.deinit(app.allocator);
    if (!auth.verifyPassword(app.allocator, app.io, user.password_hash, password)) {
        app.login_limiter.recordFailure(app.io, address, app.now());
        log.warn("failed sign-in as {s} from {f}: wrong password", .{ username, req.address });
        reply.json(res, 401, "{\"error\":\"invalid credentials\"}");
        return;
    }
    app.login_limiter.recordSuccess(app.io, address);
    const token = try app.createSession(user);
    log.info("{s} signed in from {f}{s}", .{ username, req.address, if (user.must_change_password) " (must change the initial password)" else "" });
    try res.setCookie("dvbzig_session", try res.arena.dupe(u8, &token), .{
        .path = "/",
        .http_only = true,
        .same_site = .strict,
        .secure = app.settings.cookie_secure,
        .max_age = @intCast(auth.idle_timeout_seconds),
    });
    reply.json(res, 200, "{\"ok\":true}");
}

fn logout(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const session = guard.session(app, req, res) orelse return;
    log.info("{s} signed out from {f}", .{ session.userName(), req.address });
    app.removeSession(req.cookies().get("dvbzig_session") orelse "");
    try res.setCookie("dvbzig_session", "", .{
        .path = "/",
        .max_age = 0,
        .http_only = true,
        .same_site = .strict,
        .secure = app.settings.cookie_secure,
    });
    reply.empty(res, 204);
}

fn me(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const session = guard.session(app, req, res) orelse return;
    const body = try std.fmt.allocPrint(res.arena, "{{\"username\":\"{s}\",\"role\":\"{s}\",\"must_change_password\":{s}}}", .{
        session.userName(), @tagName(session.role), if (session.must_change_password) "true" else "false",
    });
    reply.json(res, 200, body);
}

/// Unauthenticated: whether the sign-in page should mention the first-run
/// credentials. Once the bootstrap password has been changed it never does.
fn bootstrapStatus(app: *App, _: *httpz.Request, res: *httpz.Response) !void {
    reply.json(res, 200, if (try app.db.bootstrapPending()) "{\"bootstrap_pending\":true}" else "{\"bootstrap_pending\":false}");
}

fn bootstrapPassword(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const session = guard.session(app, req, res) orelse return;
    if (!session.must_change_password) {
        reply.json(res, 409, "{\"error\":\"password already changed\"}");
        return;
    }
    const payload = req.json(BootstrapPassword) catch {
        reply.json(res, 400, "{\"error\":\"password required\"}");
        return;
    } orelse {
        reply.json(res, 400, "{\"error\":\"password required\"}");
        return;
    };
    const password = payload.password orelse {
        reply.json(res, 400, "{\"error\":\"password required\"}");
        return;
    };
    if (!validPassword(password)) {
        reply.json(res, 400, "{\"error\":\"password must be 12-256 characters\"}");
        return;
    }
    const hash = try auth.hashPassword(app.allocator, app.io, password);
    defer app.allocator.free(hash);
    try app.db.changePassword(session.userName(), hash);
    session.must_change_password = false;
    app.invalidateUserSessions(session.userName(), session);
    log.info("{s} replaced the initial password", .{session.userName()});
    reply.json(res, 200, "{\"ok\":true}");
}

fn changePassword(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const session = guard.requireUser(app, req, res) orelse return;
    const payload = req.json(PasswordChange) catch {
        reply.json(res, 400, "{\"error\":\"invalid password payload\"}");
        return;
    } orelse {
        reply.json(res, 400, "{\"error\":\"password required\"}");
        return;
    };
    const current_password = payload.current_password orelse {
        reply.json(res, 400, "{\"error\":\"current password required\"}");
        return;
    };
    const password = payload.password orelse {
        reply.json(res, 400, "{\"error\":\"password required\"}");
        return;
    };
    if (!validPassword(password)) {
        reply.json(res, 400, "{\"error\":\"password must be 12-256 characters\"}");
        return;
    }
    const user = (try app.db.findUser(session.userName())) orelse {
        reply.json(res, 401, "{\"error\":\"account is no longer active\"}");
        return;
    };
    defer user.deinit(app.allocator);
    if (!auth.verifyPassword(app.allocator, app.io, user.password_hash, current_password)) {
        log.warn("{s} tried to change their password from {f} but gave the wrong current password", .{ session.userName(), req.address });
        reply.json(res, 401, "{\"error\":\"current password is incorrect\"}");
        return;
    }
    const hash = try auth.hashPassword(app.allocator, app.io, password);
    defer app.allocator.free(hash);
    try app.db.changePassword(session.userName(), hash);
    // Anyone holding another of this account's sessions loses it; the
    // browser that made the change stays signed in.
    app.invalidateUserSessions(session.userName(), session);
    log.info("{s} changed their password; their other sessions were signed out", .{session.userName()});
    reply.json(res, 200, "{\"ok\":true}");
}

pub fn validPassword(password: []const u8) bool {
    return password.len >= 12 and password.len <= 256;
}
