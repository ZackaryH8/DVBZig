const std = @import("std");
const httpz = @import("httpz");
const app_module = @import("../app.zig");
const App = app_module.App;
const reply = @import("../response.zig");
const tls = @import("../../tls.zig");
const compression = @import("../compression.zig");

/// Static assets and health probes need no application state, so they are
/// served concurrently and a health check never waits behind the API.
pub fn register(router: anytype) void {
    router.get("/healthz", health, .{ .data = app_module.media });
    router.get("/readyz", ready, .{ .data = app_module.media });
    router.get("/", index, .{ .data = app_module.media });
    router.get("/index.html", index, .{ .data = app_module.media });
    router.get("/app.css", css, .{ .data = app_module.media });
    router.get("/app.js", javascript, .{ .data = app_module.media });
    // The TV client is a separate Vite application.  Its bundle uses hashed
    // nested asset names, so unlike the small operations SPA it needs an
    // explicitly scoped static mount rather than one literal route per file.
    // HTTPS details for the TV app, and DVBZig's own certificate authority
    // for anyone who wants their browsers to trust it without a warning.
    // Neither is secret; the authority's private key never leaves the server.
    router.get("/tls/info", tlsInfo, .{ .data = app_module.media });
    router.get("/tls/dvbzig-ca.crt", tlsAuthority, .{ .data = app_module.media });
    router.get("/tv", tvAsset, .{ .data = app_module.media });
    router.get("/tv/*", tvAsset, .{ .data = app_module.media });
}

fn health(_: *App, _: *httpz.Request, res: *httpz.Response) !void {
    reply.text(res, 200, "text/plain; charset=utf-8", "ok\n");
}

fn ready(_: *App, _: *httpz.Request, res: *httpz.Response) !void {
    reply.text(res, 200, "text/plain; charset=utf-8", "ready\n");
}

fn index(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return asset(app, req, res, "index.html", "text/html; charset=utf-8");
}

fn css(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return asset(app, req, res, "app.css", "text/css; charset=utf-8");
}

fn javascript(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    return asset(app, req, res, "app.js", "application/javascript; charset=utf-8");
}

fn tlsInfo(_: *App, _: *httpz.Request, res: *httpz.Response) !void {
    const body = try std.fmt.allocPrint(res.arena, "{{\"https_port\":{d},\"authority\":{s}}}", .{
        tls.port(),
        if (tls.ca_path != null and tls.port() != 0) "\"/tls/dvbzig-ca.crt\"" else "null",
    });
    reply.text(res, 200, "application/json", body);
}

fn tlsAuthority(app: *App, _: *httpz.Request, res: *httpz.Response) !void {
    const path = tls.ca_path orelse {
        reply.text(res, 404, "text/plain; charset=utf-8", "DVBZig is not using its own certificate\n");
        return;
    };
    const body = std.Io.Dir.cwd().readFileAlloc(app.io, path, res.arena, .limited(64 * 1024)) catch {
        reply.text(res, 404, "text/plain; charset=utf-8", "Certificate not found\n");
        return;
    };
    res.header("Content-Disposition", "attachment; filename=\"dvbzig-ca.crt\"");
    reply.text(res, 200, "application/x-x509-ca-cert", body);
}

fn tvAsset(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const name: []const u8 = if (std.mem.eql(u8, req.url.path, "/tv") or std.mem.eql(u8, req.url.path, "/tv/"))
        "index.html"
    else blk: {
        const prefix = "/tv/";
        if (!std.mem.startsWith(u8, req.url.path, prefix)) {
            reply.text(res, 404, "text/plain; charset=utf-8", "Asset not found\n");
            return;
        }
        const requested = req.url.path[prefix.len..];
        if (!isSafeTvAssetPath(requested)) {
            reply.text(res, 404, "text/plain; charset=utf-8", "Asset not found\n");
            return;
        }
        break :blk requested;
    };

    const file = openTvAsset(app, name) orelse {
        reply.text(res, 404, "text/plain; charset=utf-8", "Asset not found\n");
        return;
    };
    defer file.close(app.io);

    const stat = try file.stat(app.io);
    if (stat.kind != .file or stat.size > max_tv_asset_bytes) {
        reply.text(res, 404, "text/plain; charset=utf-8", "Asset not found\n");
        return;
    }
    // Vite names everything under assets/ by its content hash.
    const caching: Caching = if (std.mem.startsWith(u8, name, "assets/")) .immutable else .revalidate;
    return sendFile(app, req, res, file, stat, name, tvContentType(name), caching);
}

const Caching = enum {
    /// The name changes whenever the content does.
    immutable,
    /// Same name, new content after an upgrade: check every time, cheaply.
    revalidate,
};

/// Send a static file with an ETag (a repeat visit gets 304 and no body),
/// a cache policy, and gzip when the client takes it.
fn sendFile(app: *App, req: *httpz.Request, res: *httpz.Response, file: std.Io.File, stat: std.Io.File.Stat, name: []const u8, content_type: []const u8, caching: Caching) !void {
    const etag = try std.fmt.allocPrint(res.arena, "W/\"{x}-{x}\"", .{ stat.size, @as(u128, @bitCast(@as(i128, stat.mtime.nanoseconds))) });
    res.header("ETag", etag);
    res.header("Cache-Control", switch (caching) {
        .immutable => "public, max-age=31536000, immutable",
        .revalidate => "no-cache",
    });
    if (std.mem.startsWith(u8, content_type, "text/html")) pageHeaders(res);
    const compress = compression.compressible(content_type) and stat.size >= 1024;
    if (compress) compression.vary(res);
    if (req.header("if-none-match")) |tags| {
        var candidates = std.mem.splitScalar(u8, tags, ',');
        while (candidates.next()) |candidate| {
            const tag = std.mem.trim(u8, candidate, " \t");
            if (std.mem.eql(u8, tag, etag) or std.mem.eql(u8, tag, etag[2..]) or std.mem.eql(u8, tag, "*")) {
                reply.empty(res, 304);
                return;
            }
        }
    }
    const body = try res.arena.alloc(u8, @intCast(stat.size));
    const length = try file.readPositionalAll(app.io, body, 0);
    if (compress and compression.acceptsGzip(req)) {
        const packed_body = try app.asset_gzip.get(app.io, app.allocator, res.arena, name, stat.size, stat.mtime.nanoseconds, body[0..length]);
        compression.markGzip(res);
        reply.text(res, 200, content_type, packed_body);
        return;
    }
    reply.text(res, 200, content_type, body[0..length]);
}

/// Headers for DVBZig's own pages: no other site may frame them (so a
/// signed-in console cannot be overlaid and clicked through), plugins and a
/// foreign `<base>` are refused, and addresses are not leaked in Referer.
fn pageHeaders(res: *httpz.Response) void {
    res.header("Content-Security-Policy", "frame-ancestors 'none'; object-src 'none'; base-uri 'self'; form-action 'self'");
    res.header("X-Frame-Options", "DENY");
    res.header("Referrer-Policy", "same-origin");
}

const max_tv_asset_bytes = 8 * 1024 * 1024;

/// A route glob sees the raw URL path.  Keep it a relative, unescaped set of
/// ordinary path segments before asking the OS to resolve it below the static
/// bundle directory.  That makes `/tv/` an asset mount, never a filesystem
/// mount.
fn isSafeTvAssetPath(path: []const u8) bool {
    if (path.len == 0 or path.len > 1024) return false;
    if (std.mem.indexOfScalar(u8, path, '\\') != null or std.mem.indexOfScalar(u8, path, '%') != null) return false;

    var segments = std.mem.splitScalar(u8, path, '/');
    while (segments.next()) |segment| {
        if (segment.len == 0 or std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return false;
    }
    return true;
}

fn openTvAsset(app: *App, name: []const u8) ?std.Io.File {
    const options: std.Io.Dir.OpenFileOptions = .{
        .allow_directory = false,
        .follow_symlinks = false,
        .resolve_beneath = true,
    };

    if (std.Io.Dir.cwd().openDir(app.io, app.settings.web_dir, .{})) |web_directory| {
        defer web_directory.close(app.io);
        if (web_directory.openDir(app.io, "tv", .{})) |directory| {
            defer directory.close(app.io);
            if (directory.openFile(app.io, name, options)) |file| return file else |_| {}
        } else |_| {}
    } else |_| {}

    if (std.Io.Dir.cwd().openDir(app.io, "web/dist/tv", .{})) |directory| {
        defer directory.close(app.io);
        if (directory.openFile(app.io, name, options)) |file| return file else |_| {}
    } else |_| {}

    return null;
}

fn tvContentType(name: []const u8) []const u8 {
    if (std.mem.endsWith(u8, name, ".html")) return "text/html; charset=utf-8";
    if (std.mem.endsWith(u8, name, ".css")) return "text/css; charset=utf-8";
    if (std.mem.endsWith(u8, name, ".js") or std.mem.endsWith(u8, name, ".mjs")) return "application/javascript; charset=utf-8";
    if (std.mem.endsWith(u8, name, ".json")) return "application/json; charset=utf-8";
    if (std.mem.endsWith(u8, name, ".webmanifest")) return "application/manifest+json; charset=utf-8";
    if (std.mem.endsWith(u8, name, ".svg")) return "image/svg+xml";
    if (std.mem.endsWith(u8, name, ".png")) return "image/png";
    if (std.mem.endsWith(u8, name, ".jpg") or std.mem.endsWith(u8, name, ".jpeg")) return "image/jpeg";
    if (std.mem.endsWith(u8, name, ".webp")) return "image/webp";
    if (std.mem.endsWith(u8, name, ".gif")) return "image/gif";
    if (std.mem.endsWith(u8, name, ".ico")) return "image/x-icon";
    if (std.mem.endsWith(u8, name, ".woff2")) return "font/woff2";
    if (std.mem.endsWith(u8, name, ".woff")) return "font/woff";
    if (std.mem.endsWith(u8, name, ".wasm")) return "application/wasm";
    return "application/octet-stream";
}

fn asset(app: *App, req: *httpz.Request, res: *httpz.Response, name: []const u8, content_type: []const u8) !void {
    var system_path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const configured = try std.fmt.bufPrint(&system_path, "{s}/{s}", .{ app.settings.web_dir, name });
    var development_path: [64]u8 = undefined;
    const relative = try std.fmt.bufPrint(&development_path, "web/{s}", .{name});
    var development_build_path: [80]u8 = undefined;
    const built_relative = try std.fmt.bufPrint(&development_build_path, "web/dist/{s}", .{name});
    const file = std.Io.Dir.cwd().openFile(app.io, configured, .{}) catch std.Io.Dir.cwd().openFile(app.io, built_relative, .{}) catch std.Io.Dir.cwd().openFile(app.io, relative, .{}) catch {
        reply.text(res, 404, "text/plain; charset=utf-8", "Asset not found\n");
        return;
    };
    defer file.close(app.io);
    const stat = try file.stat(app.io);
    if (stat.size > 1024 * 1024) return error.AssetTooLarge;
    return sendFile(app, req, res, file, stat, name, content_type, .revalidate);
}

test "TV asset paths remain beneath the TV mount" {
    try std.testing.expect(isSafeTvAssetPath("index.html"));
    try std.testing.expect(isSafeTvAssetPath("assets/main-abc123.js"));
    try std.testing.expect(isSafeTvAssetPath("assets/fonts/receiver.woff2"));

    try std.testing.expect(!isSafeTvAssetPath(""));
    try std.testing.expect(!isSafeTvAssetPath("../index.html"));
    try std.testing.expect(!isSafeTvAssetPath("assets/../index.html"));
    try std.testing.expect(!isSafeTvAssetPath("assets//main.js"));
    try std.testing.expect(!isSafeTvAssetPath("assets\\main.js"));
    try std.testing.expect(!isSafeTvAssetPath("%2e%2e/index.html"));
}
