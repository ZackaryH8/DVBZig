//! Built-in HTTPS. Browsers give their hardware video decoder (WebCodecs) only
//! to secure pages, so the TV app needs HTTPS to play HD channels; this makes
//! that work out of the box, with nothing to install or configure.
//!
//! On first start DVBZig creates a small certificate authority of its own and
//! a server certificate signed by it, naming this machine's host name and
//! addresses, in `<data dir>/tls/`. A browser then asks once whether to trust
//! the site. Anyone who wants no warning at all can install the authority
//! (served at `/tls/dvbzig-ca.crt`) on their devices; anyone with a real
//! certificate can set `DVBZIG_TLS_CERT` and `DVBZIG_TLS_KEY` instead.
//!
//! TLS is provided by the system's OpenSSL, loaded at run time, so DVBZig
//! builds without it and simply stays HTTP-only where it is missing.
//! Certificates are made with the `openssl` command.
//!
//! Each HTTPS connection is decrypted here and relayed to the ordinary HTTP
//! server over loopback, prefixed with a PROXY protocol line that carries the
//! real client address (accepted only from loopback; see the httpz patch in
//! vendor/httpz/src/request.zig), so trusted-network rules and logs still see
//! the viewer's own address.

const std = @import("std");
const thread_name = @import("thread_name.zig");
const linux = std.os.linux;
const config = @import("config.zig");
const discovery = @import("hdhomerun/discovery.zig");

const log = std.log.scoped(.tls);

// ---- OpenSSL, loaded at run time ----------------------------------------------

const Ssl = opaque {};
const SslCtx = opaque {};
const SslMethod = opaque {};

const Api = struct {
    TLS_server_method: *const fn () callconv(.c) ?*const SslMethod,
    SSL_CTX_new: *const fn (?*const SslMethod) callconv(.c) ?*SslCtx,
    SSL_CTX_free: *const fn (*SslCtx) callconv(.c) void,
    SSL_CTX_use_certificate_chain_file: *const fn (*SslCtx, [*:0]const u8) callconv(.c) c_int,
    SSL_CTX_use_PrivateKey_file: *const fn (*SslCtx, [*:0]const u8, c_int) callconv(.c) c_int,
    SSL_CTX_check_private_key: *const fn (*SslCtx) callconv(.c) c_int,
    SSL_CTX_ctrl: *const fn (*SslCtx, c_int, c_long, ?*anyopaque) callconv(.c) c_long,
    SSL_new: *const fn (*SslCtx) callconv(.c) ?*Ssl,
    SSL_free: *const fn (*Ssl) callconv(.c) void,
    SSL_set_fd: *const fn (*Ssl, c_int) callconv(.c) c_int,
    SSL_accept: *const fn (*Ssl) callconv(.c) c_int,
    SSL_read: *const fn (*Ssl, *anyopaque, c_int) callconv(.c) c_int,
    SSL_write: *const fn (*Ssl, *const anyopaque, c_int) callconv(.c) c_int,
    SSL_pending: *const fn (*Ssl) callconv(.c) c_int,
    SSL_get_error: *const fn (*Ssl, c_int) callconv(.c) c_int,
    SSL_shutdown: *const fn (*Ssl) callconv(.c) c_int,
};

const ssl_filetype_pem = 1;
const ssl_ctrl_set_min_proto_version = 123;
const tls1_2_version = 0x0303;
const ssl_error_want_read = 2;
const ssl_error_want_write = 3;

var api: Api = undefined;

fn loadOpenSsl() bool {
    var library = std.DynLib.open("libssl.so.3") catch std.DynLib.open("libssl.so") catch return false;
    inline for (@typeInfo(Api).@"struct".fields) |field| {
        @field(api, field.name) = library.lookup(field.type, field.name ++ "") orelse {
            log.warn("the system OpenSSL has no {s}; HTTPS is off", .{field.name});
            return false;
        };
    }
    return true;
}

// ---- state shared with the HTTP routes ----------------------------------------

var active_port: std.atomic.Value(u16) = .init(0);

/// HTTPS connections being served at once. Each holds a thread and a
/// connection to the HTTP server, so beyond this a new one is closed at once
/// rather than letting a flood of idle connections exhaust either.
const max_sessions = 128;
var open_sessions: std.atomic.Value(u32) = .init(0);

/// The HTTPS port, or 0 when HTTPS is not running.
pub fn port() u16 {
    return active_port.load(.acquire);
}

/// Path of the certificate authority to offer for download, when DVBZig made
/// its own certificate.
pub var ca_path: ?[]const u8 = null;

// ---- start-up ----------------------------------------------------------------

const Front = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    settings: *const config.Settings,
    listener: i32,
    ctx: std.atomic.Value(?*SslCtx) = .init(null),
    /// Where decrypted traffic goes: the HTTP server, over loopback.
    backend: linux.sockaddr.storage = undefined,
    backend_len: linux.socklen_t = 0,
    /// Whether the backend connection comes from loopback, so the HTTP
    /// server accepts the PROXY line that names the real client.
    send_proxy_line: bool = true,
    chain_path: [:0]u8 = undefined,
    key_path: [:0]u8 = undefined,
};

/// Start the HTTPS listener in the background. Failures are logged and leave
/// DVBZig serving HTTP only.
pub fn start(allocator: std.mem.Allocator, io: std.Io, settings: *const config.Settings) void {
    if (settings.https_port == 0) {
        log.info("HTTPS is turned off (DVBZIG_HTTPS_PORT=0); HD channels will not play in a web browser", .{});
        return;
    }
    if (!loadOpenSsl()) {
        log.warn("HTTPS is off: the system OpenSSL library (libssl.so.3) was not found. Install OpenSSL (Debian/Ubuntu: apt install openssl) so the TV app can play HD channels in a web browser", .{});
        return;
    }
    const front = allocator.create(Front) catch return;
    front.* = .{ .allocator = allocator, .io = io, .settings = settings, .listener = -1 };
    setUp(front) catch |err| {
        log.warn("HTTPS is off: {s}", .{@errorName(err)});
        allocator.destroy(front);
        return;
    };
    const thread = std.Thread.spawn(.{}, acceptLoop, .{front}) catch |err| {
        log.warn("HTTPS is off: could not start its listener thread ({s})", .{@errorName(err)});
        return;
    };
    thread.detach();
}

fn setUp(front: *Front) !void {
    const settings = front.settings;
    if (settings.tls_cert) |cert| {
        front.chain_path = try front.allocator.dupeZ(u8, cert);
        front.key_path = try front.allocator.dupeZ(u8, settings.tls_key.?);
        log.info("HTTPS uses the certificate in {s}", .{cert});
    } else {
        const dir = try std.fs.path.join(front.allocator, &.{ settings.data_dir, "tls" });
        try ensureCertificates(front.allocator, front.io, dir);
        front.chain_path = try std.fs.path.joinZ(front.allocator, &.{ dir, "server-chain.pem" });
        front.key_path = try std.fs.path.joinZ(front.allocator, &.{ dir, "server.key" });
        ca_path = try std.fs.path.join(front.allocator, &.{ dir, "ca.crt" });
    }
    front.ctx.store(try newContext(front.chain_path, front.key_path), .release);

    // Listen beside the HTTP server, on the same address.
    var address = settings.bind_address;
    switch (address) {
        .ip4 => |*a| a.port = settings.https_port,
        .ip6 => |*a| a.port = settings.https_port,
    }
    front.listener = try listen(address);
    errdefer _ = linux.close(front.listener);

    // Relay to the HTTP server over loopback where it listens on every
    // interface; otherwise to its own address (and then the PROXY line,
    // which is honoured only from loopback, is left out).
    const wildcard = std.mem.eql(u8, settings.bind_host, "0.0.0.0") or std.mem.eql(u8, settings.bind_host, "::");
    const loopback_host: []const u8 = if (settings.bind_address == .ip6) "::1" else "127.0.0.1";
    const target_text = if (wildcard) loopback_host else settings.bind_host;
    const target = try std.Io.net.IpAddress.parse(target_text, settings.http_port);
    front.backend_len = toSockaddr(target, &front.backend);
    front.send_proxy_line = wildcard or isLoopbackText(settings.bind_host);
    if (!front.send_proxy_line) {
        log.warn("DVBZIG_BIND_ADDRESS is {s}, so HTTPS viewers reach the HTTP server from that address and are logged and trusted as it", .{settings.bind_host});
    }
    active_port.store(settings.https_port, .release);
    log.info("HTTPS listening on {s}:{d}; the TV app at https://<this machine>:{d}/tv/ can play HD channels", .{ settings.bind_host, settings.https_port, settings.https_port });
}

fn newContext(chain: [:0]const u8, key: [:0]const u8) !*SslCtx {
    const ctx = api.SSL_CTX_new(api.TLS_server_method()) orelse return error.OpenSslContextFailed;
    errdefer api.SSL_CTX_free(ctx);
    _ = api.SSL_CTX_ctrl(ctx, ssl_ctrl_set_min_proto_version, tls1_2_version, null);
    if (api.SSL_CTX_use_certificate_chain_file(ctx, chain.ptr) != 1) {
        log.err("could not load the HTTPS certificate {s}", .{chain});
        return error.CertificateUnreadable;
    }
    if (api.SSL_CTX_use_PrivateKey_file(ctx, key.ptr, ssl_filetype_pem) != 1 or api.SSL_CTX_check_private_key(ctx) != 1) {
        log.err("could not load the HTTPS key {s}, or it does not match the certificate", .{key});
        return error.KeyUnreadable;
    }
    return ctx;
}

fn isLoopbackText(host: []const u8) bool {
    return std.mem.startsWith(u8, host, "127.") or std.mem.eql(u8, host, "::1");
}

fn toSockaddr(address: std.Io.net.IpAddress, out: *linux.sockaddr.storage) linux.socklen_t {
    switch (address) {
        .ip4 => |a| {
            const sa: *linux.sockaddr.in = @ptrCast(@alignCast(out));
            sa.* = .{ .port = std.mem.nativeToBig(u16, a.port), .addr = @bitCast(a.bytes) };
            return @sizeOf(linux.sockaddr.in);
        },
        .ip6 => |a| {
            const sa: *linux.sockaddr.in6 = @ptrCast(@alignCast(out));
            sa.* = .{ .port = std.mem.nativeToBig(u16, a.port), .flowinfo = 0, .addr = a.bytes, .scope_id = 0 };
            return @sizeOf(linux.sockaddr.in6);
        },
    }
}

fn check(rc: usize) !usize {
    return switch (linux.errno(rc)) {
        .SUCCESS => rc,
        .ADDRINUSE => error.HttpsPortInUse,
        .ACCES, .PERM => error.HttpsPortNotPermitted,
        else => error.SocketFailed,
    };
}

fn listen(address: std.Io.net.IpAddress) !i32 {
    var storage: linux.sockaddr.storage = undefined;
    const len = toSockaddr(address, &storage);
    const family: u32 = if (address == .ip6) linux.AF.INET6 else linux.AF.INET;
    const fd: i32 = @intCast(try check(linux.socket(family, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0)));
    errdefer _ = linux.close(fd);
    const one: c_int = 1;
    _ = try check(linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, std.mem.asBytes(&one), @sizeOf(c_int)));
    _ = check(linux.bind(fd, @ptrCast(&storage), len)) catch |err| {
        if (err == error.HttpsPortInUse) log.err("port {d} is already in use; set DVBZIG_HTTPS_PORT to a free port, or 0 to turn HTTPS off", .{address.getPort()});
        return err;
    };
    _ = try check(linux.listen(fd, 64));
    return fd;
}

// ---- serving -------------------------------------------------------------------

fn acceptLoop(front: *Front) void {
    thread_name.set("tls-accept", .{});
    var last_check = monotonicSeconds();
    while (true) {
        var fds = [_]linux.pollfd{.{ .fd = front.listener, .events = linux.POLL.IN, .revents = 0 }};
        _ = linux.poll(&fds, 1, 60 * 60 * 1000);
        // Once a day, renew a certificate that is due (or the machine's
        // addresses changed) without a restart.
        if (front.settings.tls_cert == null and monotonicSeconds() - last_check > 24 * 60 * 60) {
            last_check = monotonicSeconds();
            renew(front);
        }
        if (fds[0].revents & linux.POLL.IN == 0) continue;
        var client: linux.sockaddr.storage = undefined;
        var client_len: linux.socklen_t = @sizeOf(linux.sockaddr.storage);
        const rc = linux.accept4(front.listener, @ptrCast(&client), &client_len, linux.SOCK.CLOEXEC);
        if (linux.errno(rc) != .SUCCESS) continue;
        const fd: i32 = @intCast(rc);
        if (open_sessions.fetchAdd(1, .acq_rel) >= max_sessions) {
            _ = open_sessions.fetchSub(1, .acq_rel);
            _ = linux.close(fd);
            continue;
        }
        const thread = std.Thread.spawn(.{}, session, .{ front, fd, client }) catch {
            _ = open_sessions.fetchSub(1, .acq_rel);
            _ = linux.close(fd);
            continue;
        };
        thread.detach();
    }
}

fn renew(front: *Front) void {
    const dir = std.fs.path.dirname(front.chain_path) orelse return;
    ensureCertificates(front.allocator, front.io, dir) catch return;
    const ctx = newContext(front.chain_path, front.key_path) catch return;
    // Sessions hold their own reference, so the old context can go now.
    if (front.ctx.swap(ctx, .acq_rel)) |old| api.SSL_CTX_free(old);
}

fn monotonicSeconds() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return ts.sec;
}

fn setTimeout(fd: i32, seconds: i64) void {
    const tv = linux.timeval{ .sec = seconds, .usec = 0 };
    _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.RCVTIMEO, std.mem.asBytes(&tv), @sizeOf(linux.timeval));
    _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.SNDTIMEO, std.mem.asBytes(&tv), @sizeOf(linux.timeval));
}

/// One HTTPS connection: TLS handshake, then relay to the HTTP server.
fn session(front: *Front, fd: i32, client: linux.sockaddr.storage) void {
    thread_name.set("tls-conn", .{});
    defer _ = open_sessions.fetchSub(1, .acq_rel);
    defer _ = linux.close(fd);
    const ctx = front.ctx.load(.acquire) orelse return;
    const ssl = api.SSL_new(ctx) orelse return;
    defer api.SSL_free(ssl);
    _ = api.SSL_set_fd(ssl, fd);

    // A client that stalls mid-handshake must not hold a thread for ever.
    setTimeout(fd, 15);
    if (api.SSL_accept(ssl) != 1) return; // typically a browser that has not trusted the certificate yet
    setTimeout(fd, 0);

    const family: u32 = if (front.backend.family == linux.AF.INET6) linux.AF.INET6 else linux.AF.INET;
    const backend_rc = linux.socket(family, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(backend_rc) != .SUCCESS) return;
    const backend: i32 = @intCast(backend_rc);
    defer _ = linux.close(backend);
    if (linux.errno(linux.connect(backend, @ptrCast(&front.backend), front.backend_len)) != .SUCCESS) return;

    if (front.send_proxy_line) {
        var line_buffer: [160]u8 = undefined;
        const line = proxyLine(&line_buffer, fd, client) orelse return;
        if (!writeAll(backend, line)) return;
    }
    relay(ssl, fd, backend);
    _ = api.SSL_shutdown(ssl);
}

fn proxyLine(buffer: []u8, fd: i32, client: linux.sockaddr.storage) ?[]const u8 {
    var local: linux.sockaddr.storage = undefined;
    var local_len: linux.socklen_t = @sizeOf(linux.sockaddr.storage);
    if (linux.errno(linux.getsockname(fd, @ptrCast(&local), &local_len)) != .SUCCESS) return null;
    if (client.family == linux.AF.INET) {
        const c: *const linux.sockaddr.in = @ptrCast(@alignCast(&client));
        const l: *const linux.sockaddr.in = @ptrCast(@alignCast(&local));
        const cb: [4]u8 = @bitCast(c.addr);
        const lb: [4]u8 = @bitCast(l.addr);
        return std.fmt.bufPrint(buffer, "PROXY TCP4 {d}.{d}.{d}.{d} {d}.{d}.{d}.{d} {d} {d}\r\n", .{
            cb[0], cb[1], cb[2], cb[3], lb[0], lb[1], lb[2], lb[3], std.mem.bigToNative(u16, c.port), std.mem.bigToNative(u16, l.port),
        }) catch null;
    }
    const c: *const linux.sockaddr.in6 = @ptrCast(@alignCast(&client));
    const l: *const linux.sockaddr.in6 = @ptrCast(@alignCast(&local));
    const ca = std.Io.net.Ip6Address{ .bytes = c.addr, .port = 0 };
    const la = std.Io.net.Ip6Address{ .bytes = l.addr, .port = 0 };
    var cbuf: [64]u8 = undefined;
    var lbuf: [64]u8 = undefined;
    const ctext = ip6Text(&cbuf, ca) orelse return null;
    const ltext = ip6Text(&lbuf, la) orelse return null;
    return std.fmt.bufPrint(buffer, "PROXY TCP6 {s} {s} {d} {d}\r\n", .{ ctext, ltext, std.mem.bigToNative(u16, c.port), std.mem.bigToNative(u16, l.port) }) catch null;
}

fn ip6Text(buffer: []u8, address: std.Io.net.Ip6Address) ?[]const u8 {
    // "{f}" prints "[addr]:port"; the PROXY line wants the bare address.
    const text = std.fmt.bufPrint(buffer, "{f}", .{address}) catch return null;
    const end = std.mem.lastIndexOfScalar(u8, text, ']') orelse return null;
    return text[1..end];
}

fn writeAll(fd: i32, data: []const u8) bool {
    var rest = data;
    while (rest.len != 0) {
        const rc = linux.write(fd, rest.ptr, rest.len);
        if (linux.errno(rc) != .SUCCESS or rc == 0) return false;
        rest = rest[rc..];
    }
    return true;
}

fn relay(ssl: *Ssl, fd: i32, backend: i32) void {
    var buffer: [16 * 1024]u8 = undefined;
    while (true) {
        var fds = [_]linux.pollfd{
            .{ .fd = fd, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = backend, .events = linux.POLL.IN, .revents = 0 },
        };
        // Decrypted bytes already buffered inside OpenSSL do not show on the socket.
        const pending = api.SSL_pending(ssl) > 0;
        const ready = linux.poll(&fds, 2, if (pending) 0 else 10 * 60 * 1000);
        if (linux.errno(ready) != .SUCCESS) {
            if (linux.errno(ready) == .INTR) continue;
            return;
        }
        if (ready == 0 and !pending) return; // idle for ten minutes

        if (pending or fds[0].revents & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR) != 0) {
            const n = api.SSL_read(ssl, &buffer, buffer.len);
            if (n <= 0) {
                const err = api.SSL_get_error(ssl, n);
                if (err != ssl_error_want_read and err != ssl_error_want_write) return;
            } else if (!writeAll(backend, buffer[0..@intCast(n)])) return;
        }
        if (fds[1].revents & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR) != 0) {
            const rc = linux.read(backend, &buffer, buffer.len);
            if (linux.errno(rc) != .SUCCESS or rc == 0) return;
            var rest = buffer[0..rc];
            while (rest.len != 0) {
                const n = api.SSL_write(ssl, rest.ptr, @intCast(rest.len));
                if (n <= 0) {
                    const err = api.SSL_get_error(ssl, n);
                    if (err == ssl_error_want_write or err == ssl_error_want_read) continue;
                    return;
                }
                rest = rest[@intCast(n)..];
            }
        }
    }
}

// ---- certificates ---------------------------------------------------------------

/// Days a server certificate is issued for; browsers refuse much longer ones.
const leaf_days = 397;
/// Renew when fewer than this many days remain.
const renew_days = 30;

/// Make the certificate authority and server certificate if they are missing,
/// close to expiry, or no longer name every address of this machine.
fn ensureCertificates(allocator: std.mem.Allocator, io: std.Io, dir: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, dir);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = struct {
        fn of(a: std.mem.Allocator, d: []const u8, name: []const u8) []const u8 {
            return std.fs.path.join(a, &.{ d, name }) catch "";
        }
    }.of;

    const host = hostName(arena);
    const names = try subjectNames(arena, host);

    const ca_key = path(arena, dir, "ca.key");
    const ca_crt = path(arena, dir, "ca.crt");
    const ca_constraints_file = path(arena, dir, "ca.constraints");
    const constraints = try nameConstraints(arena, host);
    var new_authority = false;
    if (exists(io, ca_key) and exists(io, ca_crt)) {
        // An authority made before it was restricted (or for another host
        // name) can vouch for any website to every device that trusts it.
        // Its key is destroyed, which leaves the copies people installed
        // harmless; they trust the new one instead.
        const recorded = cwd.readFileAlloc(io, ca_constraints_file, arena, .limited(4096)) catch "";
        if (!std.mem.eql(u8, recorded, constraints)) {
            log.warn("replacing DVBZig's certificate authority with one that can only vouch for this machine's local names and addresses; " ++
                "devices that trusted the old one must trust the new one (download it from /tls/dvbzig-ca.crt). The old one's key has been destroyed, so it can no longer be misused.", .{});
            destroyKey(io, ca_key);
            cwd.deleteFile(io, ca_crt) catch {};
        }
    }
    if (!exists(io, ca_key) or !exists(io, ca_crt)) {
        log.info("creating DVBZig's own certificate authority in {s}", .{dir});
        const subject = try std.fmt.allocPrint(arena, "/CN=DVBZig on {s}/O=DVBZig", .{host});
        // Created owner-only, so the key is never readable by others even
        // for the moment before openssl finishes.
        cwd.deleteFile(io, ca_key) catch {};
        const created = std.os.linux.open(try arena.dupeZ(u8, ca_key), .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, 0o600);
        if (std.os.linux.errno(created) == .SUCCESS) _ = std.os.linux.close(@intCast(created));
        try openssl(allocator, io, &.{
            "openssl",                                         "req",     "-x509",  "-new",
            "-newkey",                                         "ec",      "-pkeyopt", "ec_paramgen_curve:P-256",
            "-nodes",                                          "-keyout", ca_key,   "-out",
            ca_crt,                                            "-days",   "3650",   "-subj",
            subject,                                           "-addext", "basicConstraints=critical,CA:TRUE,pathlen:0",
            "-addext",                                         "keyUsage=critical,keyCertSign,cRLSign",
            "-addext",                                         constraints,
        });
        _ = std.os.linux.chmod(try arena.dupeZ(u8, ca_key), 0o600);
        try cwd.writeFile(io, .{ .sub_path = ca_constraints_file, .data = constraints });
        new_authority = true;
    }

    const server_key = path(arena, dir, "server.key");
    const server_crt = path(arena, dir, "server.crt");
    const chain = path(arena, dir, "server-chain.pem");
    const names_file = path(arena, dir, "server.names");
    const previous = cwd.readFileAlloc(io, names_file, arena, .limited(4096)) catch "";
    const fresh = !new_authority and exists(io, server_key) and exists(io, chain) and std.mem.eql(u8, previous, names) and !expiresSoon(allocator, io, server_crt);
    if (fresh) return;

    log.info("issuing the HTTPS certificate for {s}", .{names});
    const csr = path(arena, dir, "server.csr");
    const ext = path(arena, dir, "server.ext");
    try cwd.writeFile(io, .{ .sub_path = ext, .data = try std.fmt.allocPrint(arena, "subjectAltName={s}\nbasicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\n", .{names}) });
    try openssl(allocator, io, &.{
        "openssl", "req",      "-new", "-newkey", "ec",    "-pkeyopt",                                        "ec_paramgen_curve:P-256", "-nodes",
        "-keyout", server_key, "-out", csr,       "-subj", try std.fmt.allocPrint(arena, "/CN={s}", .{host}),
    });
    _ = std.os.linux.chmod(try arena.dupeZ(u8, server_key), 0o600);
    var serial: [16]u8 = undefined;
    std.Io.random(io, &serial);
    serial[0] &= 0x7f;
    try openssl(allocator, io, &.{
        "openssl",     "x509",                                             "-req",  "-in",                                      csr,       "-CA",      ca_crt, "-CAkey", ca_key,
        "-set_serial", try std.fmt.allocPrint(arena, "0x{x}", .{&serial}), "-days", std.fmt.comptimePrint("{d}", .{leaf_days}), "-sha256", "-extfile", ext,    "-out",   server_crt,
    });
    const leaf = try cwd.readFileAlloc(io, server_crt, arena, .limited(64 * 1024));
    const authority = try cwd.readFileAlloc(io, ca_crt, arena, .limited(64 * 1024));
    try cwd.writeFile(io, .{ .sub_path = chain, .data = try std.mem.concat(arena, u8, &.{ leaf, authority }) });
    try cwd.writeFile(io, .{ .sub_path = names_file, .data = names });
    cwd.deleteFile(io, csr) catch {};
    cwd.deleteFile(io, ext) catch {};
}

/// The names and addresses DVBZig's authority may vouch for: this machine's
/// name and the local-only name suffixes, and the private, loopback,
/// link-local and carrier-grade NAT (Tailscale) ranges. A browser refuses any
/// certificate it signs for a public name, such as a bank's.
fn nameConstraints(arena: std.mem.Allocator, host: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "nameConstraints=critical");
    try out.print(arena, ",permitted;DNS:{s}", .{host});
    for ([_][]const u8{ "localhost", "local", "lan", "home", "internal", "home.arpa" }) |suffix| {
        if (!std.ascii.eqlIgnoreCase(suffix, host)) try out.print(arena, ",permitted;DNS:{s}", .{suffix});
    }
    for (permitted_ip4) |range| try out.print(arena, ",permitted;IP:{d}.{d}.{d}.{d}/{d}.{d}.{d}.{d}", .{
        range.network[0], range.network[1], range.network[2], range.network[3],
        range.mask[0],    range.mask[1],    range.mask[2],    range.mask[3],
    });
    try out.appendSlice(arena, ",permitted;IP:::1/ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff,permitted;IP:fc00::/fe00::,permitted;IP:fe80::/ffc0::");
    return out.items;
}

const Ip4Range = struct { network: [4]u8, mask: [4]u8 };
const permitted_ip4 = [_]Ip4Range{
    .{ .network = .{ 127, 0, 0, 0 }, .mask = .{ 255, 0, 0, 0 } },
    .{ .network = .{ 10, 0, 0, 0 }, .mask = .{ 255, 0, 0, 0 } },
    .{ .network = .{ 172, 16, 0, 0 }, .mask = .{ 255, 240, 0, 0 } },
    .{ .network = .{ 192, 168, 0, 0 }, .mask = .{ 255, 255, 0, 0 } },
    .{ .network = .{ 169, 254, 0, 0 }, .mask = .{ 255, 255, 0, 0 } },
    .{ .network = .{ 100, 64, 0, 0 }, .mask = .{ 255, 192, 0, 0 } },
};

fn permittedIp4(address: [4]u8) bool {
    for (permitted_ip4) |range| {
        var inside = true;
        for (address, range.network, range.mask) |byte, network, mask| inside = inside and byte & mask == network;
        if (inside) return true;
    }
    return false;
}

/// Overwrite a private key before removing it, so it cannot be recovered
/// from the data folder or a copy of it taken later.
fn destroyKey(io: std.Io, key_path: []const u8) void {
    const cwd = std.Io.Dir.cwd();
    const zeros: [4096]u8 = @splat(0);
    cwd.writeFile(io, .{ .sub_path = key_path, .data = &zeros }) catch {};
    cwd.deleteFile(io, key_path) catch {};
}

fn exists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn expiresSoon(allocator: std.mem.Allocator, io: std.Io, certificate: []const u8) bool {
    // `-checkend` exits non-zero when the certificate ends within the time given.
    const seconds = std.fmt.comptimePrint("{d}", .{renew_days * 24 * 60 * 60});
    openssl(allocator, io, &.{ "openssl", "x509", "-checkend", seconds, "-noout", "-in", certificate }) catch return true;
    return false;
}

fn openssl(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8) !void {
    const result = std.process.run(allocator, io, .{ .argv = argv, .stdout_limit = .limited(64 * 1024), .stderr_limit = .limited(64 * 1024) }) catch |err| {
        if (err == error.FileNotFound) log.err("the openssl command is not installed (Debian/Ubuntu: apt install openssl); it is needed to make DVBZig's HTTPS certificate", .{});
        return error.OpensslCommandFailed;
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code == 0) return,
        else => {},
    }
    if (!std.mem.eql(u8, argv[1], "x509") or std.mem.indexOf(u8, argv[2], "checkend") == null) {
        log.err("openssl {s} failed: {s}", .{ argv[1], std.mem.trim(u8, result.stderr, " \r\n") });
    }
    return error.OpensslCommandFailed;
}

fn hostName(arena: std.mem.Allocator) []const u8 {
    var uts: linux.utsname = undefined;
    if (linux.errno(linux.uname(&uts)) != .SUCCESS) return "dvbzig";
    const name = std.mem.sliceTo(&uts.nodename, 0);
    return arena.dupe(u8, if (name.len == 0) "dvbzig" else name) catch "dvbzig";
}

/// "DNS:host,DNS:host.local,DNS:localhost,IP:127.0.0.1,IP:<each LAN address>".
fn subjectNames(arena: std.mem.Allocator, host: []const u8) ![]const u8 {
    var names: std.ArrayList(u8) = .empty;
    try names.print(arena, "DNS:{s},DNS:localhost,IP:127.0.0.1,IP:::1", .{host});
    if (std.mem.indexOfScalar(u8, host, '.') == null) try names.print(arena, ",DNS:{s}.local", .{host});
    var list: ?*discovery.ifaddrs = null;
    if (discovery.getifaddrs(&list) == 0) {
        defer discovery.freeifaddrs(list);
        var seen: [32][4]u8 = undefined;
        var count: usize = 0;
        var node = list;
        while (node) |entry| : (node = entry.next) {
            const local = entry.address orelse continue;
            if (local.family != linux.AF.INET or local.address[0] == 127) continue;
            // The authority may only vouch for local addresses; a public one
            // would make browsers refuse the whole certificate.
            if (!permittedIp4(local.address)) continue;
            var duplicate = false;
            for (seen[0..count]) |s| duplicate = duplicate or std.mem.eql(u8, &s, &local.address);
            if (duplicate or count == seen.len) continue;
            seen[count] = local.address;
            count += 1;
        }
        // Sorted, so the list (and with it the decision to re-issue) does not
        // depend on interface order.
        std.mem.sort([4]u8, seen[0..count], {}, struct {
            fn less(_: void, a: [4]u8, b: [4]u8) bool {
                return std.mem.order(u8, &a, &b) == .lt;
            }
        }.less);
        for (seen[0..count]) |a| try names.print(arena, ",IP:{d}.{d}.{d}.{d}", .{ a[0], a[1], a[2], a[3] });
    }
    return names.items;
}

test "the authority is limited to local names and addresses" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const text = try nameConstraints(arena_state.allocator(), "media-server");
    try std.testing.expect(std.mem.startsWith(u8, text, "nameConstraints=critical,permitted;DNS:media-server,"));
    try std.testing.expect(std.mem.indexOf(u8, text, "permitted;IP:192.168.0.0/255.255.0.0") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "permitted;IP:172.16.0.0/255.240.0.0") != null);
    try std.testing.expect(permittedIp4(.{ 192, 168, 1, 20 }));
    try std.testing.expect(permittedIp4(.{ 172, 31, 255, 1 }));
    try std.testing.expect(permittedIp4(.{ 100, 101, 2, 3 }));
    try std.testing.expect(!permittedIp4(.{ 172, 32, 0, 1 }));
    try std.testing.expect(!permittedIp4(.{ 8, 8, 8, 8 }));
}
