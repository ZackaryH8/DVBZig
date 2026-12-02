const std = @import("std");
const thread_name = @import("../thread_name.zig");

const log = std.log.scoped(.http);
const httpz = @import("httpz");
const App = @import("app.zig").App;
const routes = @import("routes.zig");

const Server = httpz.Server(*App);

/// The running server, for the signal thread to stop.
var active_server: std.atomic.Value(?*Server) = .init(null);

pub fn serve(app: *App) !void {
    var server = try Server.init(app.io, app.allocator, .{
        .address = .{ .ip = app.settings.bind_address },
        // One event-loop worker accepts and parses; handlers run on the
        // thread pool. Operations-API handlers are still serialised by
        // `App.api_mutex` (see `App.dispatch`), which keeps the request
        // connection, the session store and the rest of the request-owned
        // state single-owner. The Plex/HDHomeRun surface, exports, live
        // streams and static assets are dispatched without that lock, so
        // they are never queued behind a slow API call or a sign-in hash.
        //
        // `max_conn` is a purely I/O-level cap on how many sockets the
        // worker will hold open. It must not be small: on reaching the cap
        // httpz calls `pauseAccept` and stops accepting altogether, and Plex
        // holds keep-alive connections while issuing `discover.json` and
        // `lineup.json` in parallel.
        //
        // The timeouts are what stop idle sockets from holding that cap: a
        // client that connects and sends nothing (or trickles a request) is
        // dropped after `request` seconds, and an idle keep-alive after
        // `keepalive` seconds. Without them a few hundred silent connections
        // from anywhere on the network stopped the server accepting until a
        // restart. Neither covers a running handler or a live stream, which
        // has left the worker by then.
        .workers = .{ .count = 1, .min_conn = 4, .max_conn = 512 },
        .timeout = .{ .request = 15, .keepalive = 75 },
        .thread_pool = .{ .count = 8 },
        // A configuration restore is the one large body: a backup lists every
        // playlist entry. Everything else is a few hundred bytes.
        .request = .{ .max_body_size = 1024 * 1024 },
    }, app);
    defer server.deinit();

    const router = try server.router(.{});
    routes.register(router);
    active_server.store(&server, .release);
    defer active_server.store(null, .release);
    const all_interfaces = std.mem.eql(u8, app.settings.bind_host, "0.0.0.0") or std.mem.eql(u8, app.settings.bind_host, "::");
    log.info("HTTP server listening on {s}:{d}{s}", .{ app.settings.bind_host, app.settings.http_port, if (all_interfaces) " (every interface)" else "" });
    try server.listen();
}

/// Stop accepting and return from `serve`. Safe to call from any thread.
pub fn stop() void {
    if (active_server.load(.acquire)) |server| server.stop();
}

/// Block SIGINT and SIGTERM in every thread and handle them on a dedicated
/// one, which stops the server so `main` can run the orderly shutdown in
/// `App.deinit`. Without this a container stop never reached that code: as
/// PID 1 the process ignored SIGTERM until Docker gave up and killed it.
/// Call before any other thread is spawned so they all inherit the mask.
pub fn installSignalHandling(io: std.Io) !void {
    var set = std.posix.sigemptyset();
    std.posix.sigaddset(&set, .INT);
    std.posix.sigaddset(&set, .TERM);
    std.posix.sigprocmask(std.posix.SIG.BLOCK, &set, null);
    const thread = try std.Thread.spawn(.{}, signalWorker, .{ io, set });
    thread.detach();
}

fn signalName(number: c_int) []const u8 {
    return switch (number) {
        @intFromEnum(std.posix.SIG.INT) => "SIGINT",
        @intFromEnum(std.posix.SIG.TERM) => "SIGTERM",
        else => "a signal",
    };
}

fn signalWorker(io: std.Io, initial: std.posix.sigset_t) void {
    thread_name.set("signals", .{});
    var set = initial;
    var received: c_int = 0;
    while (true) {
        if (std.c.sigwait(&set, &received) != 0) continue;
        log.info("received {s}; shutting down (streams are drained and tuners released first)", .{signalName(received)});
        // A server that is still starting is retried until it can be stopped.
        while (active_server.load(.acquire) == null) {
            std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch return;
        }
        stop();
        return;
    }
}
