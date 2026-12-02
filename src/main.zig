const std = @import("std");
const config = @import("config.zig");
const http = @import("http.zig");
const logging = @import("log.zig");
const tls = @import("tls.zig");

const log = std.log.scoped(.main);

/// Every level is compiled in; `logging.configure` decides at run time what is
/// written, so a release build can be switched to debug output by setting
/// DVBZIG_LOG_LEVEL rather than by rebuilding.
pub const std_options: std.Options = .{
    .log_level = .debug,
    .logFn = logging.logFn,
};

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    try logging.configure(init.environ_map);
    var describe_buffer: [256]u8 = undefined;
    log.info("DVBZig {s} starting (pid {d}); logging at {s}", .{ config.version, std.os.linux.getpid(), logging.describe(&describe_buffer) });

    const settings = try config.load(allocator, init.environ_map);
    defer settings.deinit(allocator);
    try checkDataDir(init.io, settings.data_dir);
    log.info("data directory {s}; web console from {s}; tuner linger {d}s; fast start {d}s", .{ settings.data_dir, settings.web_dir, settings.tuner_linger_seconds, settings.fast_start_seconds });
    log.info("trusted networks for Plex/HDHomeRun, playlists and streams: {s}", .{settings.trusted_networks});

    // Before any thread exists, so every thread inherits the blocked mask and
    // only the dedicated signal thread receives SIGINT/SIGTERM.
    try http.installSignalHandling(init.io);
    raiseFileLimit();

    var app = try http.App.init(allocator, init.io, &settings);
    var app_live = true;
    defer if (app_live) app.deinit();
    // Only now is the application at the address its background workers will
    // hold a pointer to.
    app.startScheduledWork();
    tls.start(allocator, init.io, &settings);
    try http.serve(&app);
    log.info("HTTP server stopped; releasing tuners and closing the database", .{});
    const shutdown_started = std.Io.Clock.awake.now(init.io).toMilliseconds();
    app.deinit();
    app_live = false;
    log.info("shutdown complete in {f}", .{logging.duration(std.Io.Clock.awake.now(init.io).toMilliseconds() - shutdown_started)});
}

/// SQLite reports an unwritable directory only as "cannot open database",
/// which says nothing about the usual cause: a Docker bind mount created by
/// root for a container that runs as an ordinary user. Probe it up front and
/// say exactly what to fix.
fn checkDataDir(io: std.Io, data_dir: []const u8) !void {
    const uid = std.os.linux.getuid();
    const gid = std.os.linux.getgid();
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, data_dir) catch |err| {
        log.err("cannot create the data directory {s} ({s}). Create it and make it writable by uid {d} (gid {d}), or set DVBZIG_DATA_DIR to a directory that is.", .{ data_dir, @errorName(err), uid, gid });
        return err;
    };
    var directory = cwd.openDir(io, data_dir, .{}) catch |err| {
        log.err("cannot open the data directory {s} ({s}); it must be readable and writable by uid {d} (gid {d})", .{ data_dir, @errorName(err), uid, gid });
        return err;
    };
    defer directory.close(io);
    const probe = ".dvbzig-write-test";
    const file = directory.createFile(io, probe, .{}) catch |err| {
        log.err("the data directory {s} is not writable by uid {d} (gid {d}): {s}. Fix it with: sudo chown -R {d}:{d} <that directory on the host>", .{ data_dir, uid, gid, @errorName(err), uid, gid });
        return err;
    };
    file.close(io);
    directory.deleteFile(io, probe) catch {};
}

// Each namespace file ends with a `test` block that references its own
// parts, so listing the namespaces here reaches every test in the tree. A new
// file is registered in the test block of the directory's namespace file.
test {
    _ = @import("alternates.zig");
    _ = @import("auth.zig");
    _ = @import("cidr.zig");
    _ = @import("config.zig");
    _ = @import("control.zig");
    _ = @import("db.zig");
    _ = @import("dvb.zig");
    _ = @import("hdhomerun.zig");
    _ = @import("http.zig");
    _ = @import("tls.zig");
    _ = @import("lineup.zig");
    _ = @import("logos.zig");
    _ = @import("log.zig");
    _ = @import("thread_name.zig");
    _ = @import("metrics.zig");
    _ = @import("playlists.zig");
    _ = @import("psi.zig");
}

/// systemd and many shells start services with a soft limit of 1024 open
/// files. The HTTP server alone may hold 512 connections, and each HTTPS
/// viewer takes two more descriptors, so lift the soft limit to the hard one
/// (as Go and most servers do) rather than fail with EMFILE under load.
fn raiseFileLimit() void {
    const linux = std.os.linux;
    var limit: linux.rlimit = undefined;
    if (linux.errno(linux.getrlimit(.NOFILE, &limit)) != .SUCCESS) return;
    if (limit.cur >= limit.max) return;
    const before = limit.cur;
    limit.cur = limit.max;
    if (linux.errno(linux.setrlimit(.NOFILE, &limit)) != .SUCCESS) return;
    log.debug("raised the open-file limit from {d} to {d}", .{ before, limit.cur });
}
