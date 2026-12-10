const std = @import("std");

const log = std.log.scoped(.app);
const httpz = @import("httpz");
const auth = @import("../auth.zig");
const config = @import("../config.zig");
const database = @import("../db.zig");
const dvb = @import("../dvb.zig");
const epg_refresh = @import("../control/epg_refresh.zig");
const metrics = @import("../metrics.zig");
const scan = @import("../control/scan.zig");
const streams = @import("../control/streams.zig");
const mux_stream = @import("../control/mux_stream.zig");
const tuner = @import("../control/tuner_manager.zig");
const mux_control = @import("../control/mux_manager.zig");
const device_monitor = @import("../control/device_monitor.zig");
const hdhomerun_discovery = @import("../hdhomerun/discovery.zig");
const reply = @import("response.zig");
const compression = @import("compression.zig");
const host_check = @import("host_check.zig");
const logging = @import("../log.zig");

const http_log = std.log.scoped(.http);

/// A request slower than this is logged as a warning even when it succeeded.
const slow_request_us = 2 * std.time.us_per_s;

/// Microseconds as `850 us`, `3.2 ms` or `1.4 s`.
const Elapsed = struct {
    us: i64,

    pub fn format(self: Elapsed, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const us: u64 = @intCast(@max(0, self.us));
        if (us < 1000) return writer.print("{d} us", .{us});
        if (us < 1_000_000) return writer.print("{d:.1} ms", .{@as(f64, @floatFromInt(us)) / 1000.0});
        return writer.print("{d:.1} s", .{@as(f64, @floatFromInt(us)) / 1_000_000.0});
    }
};

/// How a route is dispatched. Set through httpz route data.
pub const RouteClass = enum {
    /// Operations API: serialised behind `api_mutex`, so the shared request
    /// connection `db`, the session store and other request-owned state keep
    /// the single-owner model they were written for.
    api,
    /// Sign-in: an API route that is admitted through `login_gate` and the
    /// per-address limiter before it may queue for the API lock, because each
    /// attempt costs a deliberately slow password hash.
    login,
    /// Plex/HDHomeRun, exports, live streams, static assets and health probes.
    /// They run concurrently and never wait behind the operations API -- a
    /// burst of sign-in attempts or a slow settings save used to delay a Plex
    /// tune by seconds. They use `acquireMediaDb` rather than `db`.
    media,
};

pub const media_route: RouteClass = .media;
pub const login_route: RouteClass = .login;

/// Route data for the concurrent surface: `.{ .data = app.media }`.
pub const media: *const anyopaque = @ptrCast(&media_route);
pub const login: *const anyopaque = @ptrCast(&login_route);

const media_db_count = 4;

/// A pooled database connection for concurrent (media) routes.
pub const MediaDb = struct {
    app: *App,
    index: usize,
    db: database.Database,

    pub fn release(self: MediaDb) void {
        self.app.media_dbs[self.index].mutex.unlock(self.app.io);
    }
};

/// What the Plex/HDHomeRun surface has seen recently, for the operations UI.
pub const MediaActivity = struct {
    last_client: [48]u8 = @splat(0),
    last_client_len: u8 = 0,
    last_path: [48]u8 = @splat(0),
    last_path_len: u8 = 0,
    last_user_agent: [96]u8 = @splat(0),
    last_user_agent_len: u8 = 0,
    last_at: i64 = 0,
    rejected_total: u64 = 0,
    last_rejected: [48]u8 = @splat(0),
    last_rejected_len: u8 = 0,
    last_rejected_at: i64 = 0,
    tune_failures: u64 = 0,
    busy_rejections: u64 = 0,
    /// When `last_*` was last written to the database. Plex polls every few
    /// seconds while it records, so the row is refreshed at most once per
    /// `media_contact_save_seconds` rather than on every request.
    saved_at: i64 = 0,
};

const media_contact_save_seconds = 60;
/// A media client silent this long is logged again when it comes back.
const media_quiet_seconds = 10 * 60;

/// `192.168.0.20:53211` -> `192.168.0.20`, `[::1]:80` -> `[::1]`, so a new
/// connection from the same device is not taken for a different client.
fn clientHost(address: []const u8) []const u8 {
    const colon = std.mem.lastIndexOfScalar(u8, address, ':') orelse return address;
    if (std.mem.indexOfScalar(u8, address, ']')) |bracket| if (bracket > colon) return address;
    return address[0..colon];
}

const XmltvCache = struct {
    mutex: std.Io.Mutex = .init,
    body: ?[]u8 = null,
    /// `body` gzipped, made on the first request that takes gzip.
    gzip_body: ?[]u8 = null,
    built_at_ms: i64 = 0,
    /// The base URL the cached guide's logo links were written against. A
    /// client reaching DVBZig by another host name gets a fresh build.
    base: [256]u8 = undefined,
    base_len: usize = 0,
};

/// Long-lived application state shared by route handlers.
pub const App = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    settings: *const config.Settings,
    /// The operations API's connection. Only touched while `api_mutex` is
    /// held, i.e. from `.api` and `.login` routes.
    db: database.Database,
    api_mutex: std.Io.Mutex = .init,
    media_dbs: [media_db_count]struct { db: database.Database, mutex: std.Io.Mutex = .init },
    sessions: auth.Store,
    login_limiter: auth.LoginLimiter = .{},
    /// Sign-in attempts admitted past `login_gate`. Beyond two, further
    /// attempts are refused at once rather than tying up request threads.
    logins_in_flight: std.atomic.Value(u32) = .init(0),
    /// Verified against when a sign-in names no account, so a missing
    /// username takes as long to reject as a wrong password.
    dummy_password_hash: ?[]u8 = null,
    scans: scan.Manager,
    epg_refreshes: epg_refresh.Manager,
    /// Started once the application is at its final address, because the
    /// scheduler's worker dereferences the managers above. Null until then, and
    /// on an installation where the worker could not be spawned.
    epg_scheduler: ?*epg_refresh.Scheduler,
    telemetry: metrics.Registry,
    tuners: *tuner.Manager,
    /// The sole control-plane authority for warm pins, scans, and service
    /// allocation. It is heap allocated so pin watchdog threads always hold a
    /// stable address, even while `App.init` returns its value to the caller.
    muxes: *mux_control.Manager,
    devices: *device_monitor.Monitor,
    discovery: *hdhomerun_discovery.Responder,
    mux_streams: mux_stream.Manager,
    streams: streams.Registry,
    media_activity_mutex: std.Io.Mutex = .init,
    media_activity: MediaActivity = .{},
    xmltv_cache: XmltvCache = .{},
    /// gzip copies of the web bundles.
    asset_gzip: compression.AssetCache = .{},
    /// This machine's host name, which `Host` may always name.
    machine_name: [64]u8 = @splat(0),
    machine_name_len: u8 = 0,
    /// Requests refused for naming a host DVBZig does not answer to.
    foreign_host_refusals: std.atomic.Value(u64) = .init(0),
    // Disowned HTTP live-stream workers outlive the request worker. Keep the
    // sockets by their already-allocated stream-registry handle so shutdown
    // can interrupt a blocked write and wait until no detached worker can
    // dereference this App.
    stream_worker_mutex: std.Io.Mutex = .init,
    stream_worker_sockets: [streams.max_streams]?std.Io.net.Stream = @splat(null),

    pub fn init(allocator: std.mem.Allocator, io: std.Io, settings: *const config.Settings) !App {
        const tuners = try allocator.create(tuner.Manager);
        tuners.* = tuner.Manager.init(io);
        errdefer allocator.destroy(tuners);
        const muxes = try allocator.create(mux_control.Manager);
        muxes.* = mux_control.Manager.init(io, tuners);
        errdefer {
            muxes.deinit();
            allocator.destroy(muxes);
        }
        const devices = try allocator.create(device_monitor.Monitor);
        devices.* = device_monitor.Monitor.init(allocator, io, tuners);
        devices.data_dir = settings.data_dir;
        errdefer {
            devices.deinit();
            allocator.destroy(devices);
        }
        const discovery = try allocator.create(hdhomerun_discovery.Responder);
        errdefer allocator.destroy(discovery);
        var app: App = undefined;
        app = .{
            .allocator = allocator,
            .io = io,
            .settings = settings,
            .db = try database.Database.init(allocator, io, settings.data_dir),
            .media_dbs = undefined,
            .sessions = auth.Store.init(),
            .scans = scan.Manager.init(allocator, io, settings.data_dir, muxes),
            .epg_refreshes = epg_refresh.Manager.init(io, settings.data_dir, muxes),
            .epg_scheduler = null,
            .telemetry = metrics.Registry.init(io),
            .tuners = tuners,
            .muxes = muxes,
            .devices = devices,
            .discovery = discovery,
            .mux_streams = undefined,
            .streams = streams.Registry.init(io),
        };
        errdefer app.db.deinit();
        var uts: std.os.linux.utsname = undefined;
        if (std.os.linux.errno(std.os.linux.uname(&uts)) == .SUCCESS) {
            const name = std.mem.sliceTo(&uts.nodename, 0);
            const length = @min(name.len, app.machine_name.len);
            @memcpy(app.machine_name[0..length], name[0..length]);
            app.machine_name_len = @intCast(length);
        }
        var opened: usize = 0;
        errdefer for (app.media_dbs[0..opened]) |slot| slot.db.deinit();
        for (&app.media_dbs) |*slot| {
            slot.* = .{ .db = try database.Database.init(allocator, io, settings.data_dir) };
            opened += 1;
        }
        app.mux_streams = mux_stream.Manager.init(allocator, io, tuners);
        app.mux_streams.linger_ms = settings.tuner_linger_seconds * 1000;
        app.mux_streams.history_bytes = mux_stream.history_bytes_per_second * settings.fast_start_seconds;
        // The environment names a *new* deployment; from then on the stored
        // setting owns the name, because that is what the UI edits and what
        // `/discover.json` publishes to Plex.
        if (settings.instance_name) |name| {
            if (try app.db.seedInstanceName(name)) {
                log.info("named this instance \"{s}\" from DVBZIG_INSTANCE_NAME", .{name});
            }
        }
        if (try app.db.tunerLingerSeconds()) |seconds| app.mux_streams.setLinger(seconds);
        // Before anything looks at the hardware: a disabled tuner is not opened.
        const modes = try app.db.listTunerModes();
        defer {
            for (modes) |item| item.deinit(allocator);
            allocator.free(modes);
        }
        for (modes) |item| {
            const mode = std.meta.stringToEnum(dvb.TunerMode, item.mode) orelse continue;
            if (!dvb.tuner_policy.set(io, item.tuner_key, mode)) log.warn("too many tuners have a mode; {s} is left shared", .{item.tuner_key});
        }
        const restrictions = try app.db.listTunerSystems();
        defer {
            for (restrictions) |item| item.deinit(allocator);
            allocator.free(restrictions);
        }
        for (restrictions) |item| {
            const systems = std.meta.stringToEnum(dvb.TunerSystems, item.systems) orelse continue;
            if (!dvb.tuner_policy.setSystems(io, item.tuner_key, systems)) log.warn("too many tuners have a restriction; {s} is left unrestricted", .{item.tuner_key});
        }
        const ports = try app.db.listTunerPorts();
        defer {
            for (ports) |item| item.deinit(allocator);
            allocator.free(ports);
        }
        for (ports) |item| dvb.tuner_ports.restore(io, item.serial_key, item.port_key, item.is_owner);
        try app.devices.start();
        // Stored at once the first time, so the next start agrees.
        if (dvb.tuner_ports.takeChanged(io)) |found| try app.db.saveTunerPorts(found.bindings[0..found.count]);
        const adapters = try app.devices.snapshot(allocator);
        defer allocator.free(adapters);
        dvb.logDiagnostics(adapters);
        for (adapters) |adapter| for (adapter.frontends[0..adapter.frontend_count]) |*frontend| {
            try app.db.adoptTunerPin(frontend.key.slice(), adapter.index, frontend.index);
        };

        // The device id must be stable across restarts or a client re-adopts
        // this tuner as a brand new DVR, so it is generated once and persisted.
        var seed_bytes: [4]u8 = undefined;
        try io.randomSecure(&seed_bytes);
        const device_id = try app.db.hdhomerunDeviceId(std.mem.readInt(u32, &seed_bytes, .big));
        var frontend_count: u8 = 0;
        for (adapters) |adapter| frontend_count +|= @intCast(adapter.frontend_count);
        discovery.* = hdhomerun_discovery.Responder.init(io, device_id, frontend_count, settings.http_port, settings.trusted_networks);
        discovery.tuners = tuners;
        // From here on the responder may own a worker thread that dereferences
        // it, so a later failure has to stop that thread before the memory
        // behind it is destroyed.
        errdefer discovery.deinit();
        discovery.start() catch |err| {
            log.warn("unable to start HDHomeRun discovery: {s}", .{@errorName(err)});
        };
        if (try app.db.userCount() == 0) {
            const bootstrap_hash = try auth.hashPassword(allocator, io, "admin");
            defer allocator.free(bootstrap_hash);
            try app.db.createBootstrapAdmin(bootstrap_hash);
        }
        try app.restoreSessions();
        app.restoreMediaContact();
        const pins = try app.db.listTunerPins();
        defer {
            for (pins) |pin| pin.deinit(allocator);
            allocator.free(pins);
        }
        for (pins) |pin| {
            const target = app.selectedTarget(pin.frequency_hz, pin.delivery_system) catch |err| blk: {
                log.warn("unable to resolve warm MUX pin for adapter{d}/frontend{d}: {s}", .{ pin.adapter_index, pin.frontend_index, @errorName(err) });
                break :blk null;
            };
            app.muxes.restoreWarmPin(.{ .adapter_index = pin.adapter_index, .frontend_index = pin.frontend_index }, .{
                .tuner_key = pin.tuner_key,
                .multiplex_id = pin.multiplex_id,
                .multiplex_name = pin.multiplex_name,
                .frequency_hz = pin.frequency_hz,
                .bandwidth_hz = if (target) |item| item.bandwidth_hz else 0,
                .delivery_system = pin.delivery_system,
                .target = target,
            });
        }
        // Do not reconcile here: `App.init` still returns this value by copy,
        // while reconciliation may start a detached resident MUX reader that
        // holds `&app.mux_streams`. `startScheduledWork` runs only after the
        // caller has placed App at its final address.
        return app;
    }

    /// Start the workers that hold a pointer into this application. They can
    /// only be spawned once it has reached its final address, so this is a
    /// separate step the owner calls after `init` rather than part of it.
    pub fn startScheduledWork(self: *App) void {
        // Restored pins may already have an RF watchdog. Start their resident
        // readers only now that `self` (and its embedded mux-stream manager)
        // has a stable address for detached workers to retain.
        self.muxes.reconcile(&self.mux_streams);
        // The warm-MUX controller has to run without a browser polling it:
        // lock recovery must restart its resident reader, and a released hub
        // must eventually return its frontend to the idle pool.
        self.muxes.startMaintenance(&self.mux_streams) catch |err| {
            log.warn("unable to start warm-MUX maintenance: {s}", .{@errorName(err)});
        };
        const scheduler = self.allocator.create(epg_refresh.Scheduler) catch |err| {
            log.warn("unable to start the EPG refresh scheduler: {s}", .{@errorName(err)});
            return;
        };
        scheduler.* = epg_refresh.Scheduler.init(self.allocator, self.io, self.settings.data_dir, &self.epg_refreshes, &self.scans);
        scheduler.start() catch |err| {
            self.allocator.destroy(scheduler);
            log.warn("unable to start the EPG refresh scheduler: {s}", .{@errorName(err)});
            return;
        };
        self.epg_scheduler = scheduler;
    }

    pub fn deinit(self: *App) void {
        self.discovery.deinit();
        self.allocator.destroy(self.discovery);
        self.devices.deinit();
        self.allocator.destroy(self.devices);
        // The scheduler can start a refresh, and scan/refresh workers release
        // leases through the control plane in their defers. Stop/join all of
        // them before draining hubs or freeing their shared controller.
        if (self.epg_scheduler) |scheduler| {
            scheduler.deinit();
            self.allocator.destroy(scheduler);
            self.epg_scheduler = null;
        }
        self.epg_refreshes.deinit();
        self.scans.deinit();
        // The controller worker reads hub state, so it must stop before the
        // data plane begins its own shutdown drain.
        self.muxes.stopMaintenance();
        // A client may be blocked in a socket write, so clearing the MUX
        // client alone cannot guarantee the detached HTTP worker exits. Shut
        // down every disowned socket first, drain the MUX readers, then wait
        // for those workers before freeing any App-owned state they access.
        self.stopLiveStreamWorkers();
        self.mux_streams.deinit();
        self.waitForLiveStreamWorkers();
        self.muxes.deinit();
        self.allocator.destroy(self.muxes);
        if (self.xmltv_cache.body) |body| self.allocator.free(body);
        if (self.xmltv_cache.gzip_body) |body| self.allocator.free(body);
        self.asset_gzip.deinit(self.allocator);
        if (self.dummy_password_hash) |hash| self.allocator.free(hash);
        for (self.media_dbs) |slot| slot.db.deinit();
        self.db.deinit();
        self.allocator.destroy(self.tuners);
    }

    /// A connection for a concurrent route. Release it before any long-running
    /// work (a live stream releases it before handing off its socket).
    pub fn acquireMediaDb(self: *App) MediaDb {
        while (true) {
            for (&self.media_dbs, 0..) |*slot, index| {
                if (slot.mutex.tryLock()) return .{ .app = self, .index = index, .db = slot.db };
            }
            std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(2), .awake) catch {};
        }
    }

    /// Warm-pin workers and resident MUX hubs stop asynchronously. Reconcile
    /// their physical release before any operation observes tuner capacity.
    pub fn releaseCompletedPins(self: *App) void {
        self.muxes.reconcile(&self.mux_streams);
    }

    // ---- sessions (API lock held) -------------------------------------

    pub fn now(self: *App) i64 {
        return std.Io.Clock.real.now(self.io).toSeconds();
    }

    fn restoreSessions(self: *App) !void {
        const current = self.now();
        const stored = try self.db.loadSessions(current - auth.idle_timeout_seconds, current - auth.absolute_timeout_seconds);
        defer {
            for (stored) |item| item.deinit(self.allocator);
            self.allocator.free(stored);
        }
        for (stored) |item| {
            const hash = auth.parseHashHex(item.token_hash) orelse continue;
            self.sessions.restore(hash, item.username, item.role, item.must_change_password, item.created_at, item.last_seen_at, current);
        }
        if (stored.len > 0) log.info("restored {d} signed-in session(s)", .{stored.len});
    }

    pub fn createSession(self: *App, user: database.User) ![64]u8 {
        const created = try self.sessions.create(self.io, self.now(), user.username, user.role, user.must_change_password);
        if (created.evicted) |hash| self.db.deleteSession(&auth.hashHex(hash)) catch {};
        self.db.insertSession(&auth.hashHex(created.session.token_hash), user.username, created.session.created_at) catch |err| {
            log.warn("session will not survive a restart: {s}", .{@errorName(err)});
        };
        return created.token;
    }

    pub fn findSession(self: *App, token: []const u8) ?*auth.Session {
        const current = self.now();
        const session = self.sessions.find(token, current) orelse return null;
        if (current - session.persisted_seen_at > 3600) {
            session.persisted_seen_at = current;
            self.db.touchSession(&auth.hashHex(session.token_hash), current) catch {};
        }
        return session;
    }

    pub fn removeSession(self: *App, token: []const u8) void {
        if (self.sessions.remove(token)) |hash| self.db.deleteSession(&auth.hashHex(hash)) catch {};
    }

    /// End a user's sessions, optionally keeping the one making the request.
    pub fn invalidateUserSessions(self: *App, username: []const u8, keep: ?*const auth.Session) void {
        const keep_hash: ?auth.TokenHash = if (keep) |session| session.token_hash else null;
        self.sessions.invalidateUser(username, keep_hash);
        if (keep_hash) |hash| {
            self.db.deleteSessionsForUser(username, &auth.hashHex(hash)) catch {};
        } else {
            self.db.deleteSessionsForUser(username, null) catch {};
        }
    }

    /// The hash a missing account is "verified" against. Built on first use.
    pub fn dummyHash(self: *App) []const u8 {
        if (self.dummy_password_hash) |hash| return hash;
        self.dummy_password_hash = auth.hashPassword(self.allocator, self.io, "dvbzig-no-such-account") catch return "";
        return self.dummy_password_hash.?;
    }

    // ---- live streams --------------------------------------------------

    /// Called after a response socket has been disowned but before its worker
    /// is spawned. The stream registry already assigned the same slot, so
    /// capacity remains bounded and shutdown has an exact socket to interrupt.
    pub fn registerLiveStreamWorker(self: *App, handle: u16, stream: std.Io.net.Stream) void {
        if (handle >= streams.max_streams) return;
        self.stream_worker_mutex.lockUncancelable(self.io);
        self.stream_worker_sockets[handle] = stream;
        self.stream_worker_mutex.unlock(self.io);
    }

    /// Must be the final App access in a detached stream worker. App.deinit
    /// waits for this slot to clear before it tears down shared managers.
    ///
    /// The registry entry and the socket go together under one lock: freeing
    /// the entry first would let a new stream take the slot and then lose its
    /// own socket to this call.
    pub fn finishLiveStreamWorker(self: *App, handle: u16) void {
        if (handle >= streams.max_streams) return;
        self.stream_worker_mutex.lockUncancelable(self.io);
        self.streams.finish(handle);
        self.stream_worker_sockets[handle] = null;
        self.stream_worker_mutex.unlock(self.io);
    }

    /// End one live stream. Its worker normally notices within milliseconds
    /// and finishes the response cleanly. One blocked writing to a client that
    /// has stopped reading cannot, so its socket is shut down instead.
    /// Returns false when the stream had already ended.
    pub fn endStream(self: *App, id: u64, message: []const u8) bool {
        if (self.streams.requestStop(id, message) == null) return false;
        if (self.streamGone(id)) return true;
        self.stream_worker_mutex.lockUncancelable(self.io);
        // Looked up again under the lock that `finishLiveStreamWorker` takes,
        // so the slot still belongs to this stream.
        if (self.streams.requestStop(id, message)) |handle| {
            if (self.stream_worker_sockets[handle]) |stream| stream.shutdown(self.io, .both) catch {};
        }
        self.stream_worker_mutex.unlock(self.io);
        _ = self.streamGone(id);
        return true;
    }

    /// Wait briefly for a stream that was asked to end. The caller holds
    /// `api_mutex`, so this must stay short.
    fn streamGone(self: *App, id: u64) bool {
        var waited: u32 = 0;
        while (waited < 300) : (waited += 10) {
            if (self.streams.find(id) == null) return true;
            std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(10), .awake) catch return false;
        }
        return self.streams.find(id) == null;
    }

    fn stopLiveStreamWorkers(self: *App) void {
        self.stream_worker_mutex.lockUncancelable(self.io);
        // Keep the registry lock while issuing shutdown. A worker only clears
        // its slot before it closes the descriptor, so this prevents a copied
        // file descriptor from being closed and reused between lookup and
        // shutdown.
        for (self.stream_worker_sockets) |maybe_stream| if (maybe_stream) |stream| {
            stream.shutdown(self.io, .both) catch {};
        };
        self.stream_worker_mutex.unlock(self.io);
    }

    fn waitForLiveStreamWorkers(self: *App) void {
        while (true) {
            self.stream_worker_mutex.lockUncancelable(self.io);
            var active = false;
            for (self.stream_worker_sockets) |maybe_stream| {
                if (maybe_stream != null) {
                    active = true;
                    break;
                }
            }
            self.stream_worker_mutex.unlock(self.io);
            if (!active) return;
            std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(10), .awake) catch return;
        }
    }

    // ---- media activity ------------------------------------------------

    /// Callers must not hold a media connection: a due save takes one.
    pub fn noteMediaRequest(self: *App, req: *httpz.Request, label: []const u8) void {
        const due = blk: {
            self.media_activity_mutex.lockUncancelable(self.io);
            defer self.media_activity_mutex.unlock(self.io);
            const activity = &self.media_activity;
            // Plex polls every few seconds, so only a client that is new, or
            // back after a quiet spell, is worth a line at the default level.
            var host_buffer: [48]u8 = undefined;
            const host = clientHost(std.fmt.bufPrint(&host_buffer, "{f}", .{req.address}) catch "");
            const previous_host = clientHost(activity.last_client[0..activity.last_client_len]);
            const current = self.now();
            const returning = activity.last_at != 0 and current - activity.last_at >= media_quiet_seconds;
            if (!std.mem.eql(u8, host, previous_host) or returning) {
                log.info("media client {s} ({s}) is in touch: {s}", .{ host, req.header("user-agent") orelse "no user agent", label });
            }
            const client = std.fmt.bufPrint(&activity.last_client, "{f}", .{req.address}) catch "";
            activity.last_client_len = @intCast(client.len);
            copyInto(&activity.last_path, &activity.last_path_len, label);
            copyInto(&activity.last_user_agent, &activity.last_user_agent_len, req.header("user-agent") orelse "");
            activity.last_at = current;
            if (activity.last_at - activity.saved_at < media_contact_save_seconds) break :blk null;
            activity.saved_at = activity.last_at;
            break :blk activity.*;
        };
        const snapshot = due orelse return;
        const pooled = self.acquireMediaDb();
        defer pooled.release();
        pooled.db.saveMediaContact(
            snapshot.last_client[0..snapshot.last_client_len],
            snapshot.last_path[0..snapshot.last_path_len],
            snapshot.last_user_agent[0..snapshot.last_user_agent_len],
            snapshot.last_at,
        ) catch |err| log.warn("unable to record the last media client: {s}", .{@errorName(err)});
    }

    /// Carry the last Plex contact across a restart, so the console does not
    /// report Plex as never connected until Plex next happens to get in touch.
    fn restoreMediaContact(self: *App) void {
        const stored = (self.db.loadMediaContact() catch |err| {
            log.warn("unable to load the last media client: {s}", .{@errorName(err)});
            return;
        }) orelse return;
        defer stored.deinit(self.allocator);
        const activity = &self.media_activity;
        copyInto(&activity.last_client, &activity.last_client_len, stored.client);
        copyInto(&activity.last_path, &activity.last_path_len, stored.path);
        copyInto(&activity.last_user_agent, &activity.last_user_agent_len, stored.user_agent);
        activity.last_at = stored.seen_at;
        activity.saved_at = stored.seen_at;
    }

    pub fn noteMediaRejected(self: *App, req: *httpz.Request) void {
        self.media_activity_mutex.lockUncancelable(self.io);
        defer self.media_activity_mutex.unlock(self.io);
        const activity = &self.media_activity;
        const first = activity.rejected_total == 0;
        activity.rejected_total +|= 1;
        const client = std.fmt.bufPrint(&activity.last_rejected, "{f}", .{req.address}) catch "";
        activity.last_rejected_len = @intCast(client.len);
        activity.last_rejected_at = self.now();
        if (first or activity.rejected_total % 100 == 0) {
            log.warn("refused a media request from {s}: it is outside DVBZIG_TRUSTED_NETWORKS ({d} refused so far)", .{ client, activity.rejected_total });
        }
    }

    pub fn noteStreamFailure(self: *App, busy: bool) void {
        self.media_activity_mutex.lockUncancelable(self.io);
        defer self.media_activity_mutex.unlock(self.io);
        if (busy) self.media_activity.busy_rejections +|= 1 else self.media_activity.tune_failures +|= 1;
    }

    pub fn mediaActivity(self: *App) MediaActivity {
        self.media_activity_mutex.lockUncancelable(self.io);
        defer self.media_activity_mutex.unlock(self.io);
        return self.media_activity;
    }

    // ---- plans ---------------------------------------------------------

    pub fn selectedScanPlan(self: *App) !dvb.ScanPlan {
        return scan.selectedPlan(self.db);
    }

    /// The narrower plan a schedule grab uses: only the multiplexes a scan has
    /// actually received here.
    pub fn epgRefreshPlan(self: *App) !dvb.ScanPlan {
        return epg_refresh.receivedPlan(self.db);
    }

    pub fn selectedTarget(self: *App, frequency_hz: u32, delivery_system: []const u8) !?dvb.ScanTarget {
        return targetIn(self.db, frequency_hz, delivery_system);
    }

    pub fn targetIn(db: database.Database, frequency_hz: u32, delivery_system: []const u8) !?dvb.ScanTarget {
        const plan = try scan.selectedPlan(db);
        for (plan.slice()) |target| {
            if (target.frequency_hz == frequency_hz and std.mem.eql(u8, dvb.deliverySystemName(target.delivery_system), delivery_system)) return target;
        }
        return null;
    }

    /// httpz calls this before every route action.
    /// The single collection point for request telemetry: every routed request
    /// passes through here, including ones that fail or hand off their socket.
    pub fn dispatch(self: *App, action: httpz.Action(*App), req: *httpz.Request, res: *httpz.Response) !void {
        self.telemetry.recordRequest();
        const class: RouteClass = if (req.route_data) |data| @as(*const RouteClass, @ptrCast(@alignCast(data))).* else .api;
        const started_us = std.Io.Clock.awake.now(self.io).toMicroseconds();
        if (!self.acceptsHost(req, res)) return;
        if (class != .media and !self.sameOrigin(req, res)) return;
        self.route(class, action, req, res) catch |err| {
            const elapsed_us = std.Io.Clock.awake.now(self.io).toMicroseconds() - started_us;
            http_log.err("{s} {s} from {f} failed after {f}: {s}", .{ methodName(req), req.url.path, req.address, logging.duration(@divTrunc(elapsed_us, 1000)), @errorName(err) });
            return err;
        };
        const elapsed_us = std.Io.Clock.awake.now(self.io).toMicroseconds() - started_us;
        logRequest(class, req, res, elapsed_us);
    }

    /// Refuse a request whose `Host` is not a name of this server, the
    /// defence against DNS rebinding (see host_check.zig).
    fn acceptsHost(self: *App, req: *httpz.Request, res: *httpz.Response) bool {
        const host = req.header("host");
        if (host_check.allowed(host, self.machine_name[0..self.machine_name_len], self.settings.allowed_hosts)) return true;
        const name = host_check.hostPart(host orelse "") orelse (host orelse "");
        const count = self.foreign_host_refusals.fetchAdd(1, .monotonic) + 1;
        if (count == 1 or count % 100 == 0) {
            http_log.warn("refused a request from {f} for the host name \"{s}\" ({d} so far); if that is how you reach DVBZig, add it to DVBZIG_ALLOWED_HOSTS", .{ req.address, name, count });
        }
        res.status = 421;
        res.header("Content-Type", "text/plain; charset=utf-8");
        res.header("X-Content-Type-Options", "nosniff");
        res.header("Cache-Control", "no-store");
        res.body = std.fmt.allocPrint(res.arena, "DVBZig does not answer to the name \"{s}\".\nIf that is how you reach it, add it to DVBZIG_ALLOWED_HOSTS and restart DVBZig, or use its IP address.\n", .{name}) catch "DVBZig does not answer to this host name.\n";
        return false;
    }

    /// A state-changing API call from a browser must come from DVBZig's own
    /// pages. The session cookie is SameSite=Strict, but every port on the
    /// same address counts as the same site, so another web app on this
    /// machine could otherwise make signed-in requests.
    fn sameOrigin(self: *App, req: *httpz.Request, res: *httpz.Response) bool {
        switch (req.method) {
            .GET, .HEAD, .OPTIONS => return true,
            else => {},
        }
        // Browsers send Origin with every POST/PUT/DELETE; tools such as curl
        // do not, and are not what this defends against.
        const origin = req.header("origin") orelse return true;
        if (originAllowed(origin, req.header("host") orelse "", self.settings.allowed_hosts)) return true;
        std.log.scoped(.auth).warn("refused a {s} {s} from {f}: it came from the page {s}, not DVBZig's own", .{ methodName(req), req.url.path, req.address, origin });
        reply.json(res, 403, "{\"error\":\"this request came from another site's page; if you reach DVBZig through a proxy, add its name to DVBZIG_ALLOWED_HOSTS\"}");
        return false;
    }

    /// The access log. Routine requests are `debug` under the `http` scope
    /// (DVBZIG_LOG_LEVEL=info,http=debug shows them all); only what someone
    /// should look at is louder.
    fn logRequest(class: RouteClass, req: *httpz.Request, res: *httpz.Response, elapsed_us: i64) void {
        const elapsed: Elapsed = .{ .us = elapsed_us };
        // A live stream answers by handing its socket to a worker, which logs
        // the session itself; this is only how long the hand-over took.
        if (res.conn.handover == .disown) {
            http_log.debug("{s} {s} from {f} handed to a stream worker after {f}", .{ methodName(req), req.url.path, req.address, elapsed });
            return;
        }
        if (res.status >= 500) {
            http_log.warn("{s} {s} from {f} -> {d} in {f}", .{ methodName(req), req.url.path, req.address, res.status, elapsed });
        } else if (elapsed_us >= slow_request_us and class != .login) {
            // Sign-in is slow on purpose: it runs a deliberately costly hash.
            http_log.warn("{s} {s} from {f} -> {d} was slow: {f} ({t} route)", .{ methodName(req), req.url.path, req.address, res.status, elapsed, class });
        } else if (!std.mem.startsWith(u8, req.url.path, "/api/v1/logs")) {
            // Settings → Logs polls every couple of seconds; logging those
            // polls would fill the very view that shows them.
            http_log.debug("{s} {s} from {f} -> {d} in {f}", .{ methodName(req), req.url.path, req.address, res.status, elapsed });
        }
    }

    fn route(self: *App, class: RouteClass, action: httpz.Action(*App), req: *httpz.Request, res: *httpz.Response) !void {
        switch (class) {
            .media => return action(self, req, res),
            .api => {
                self.api_mutex.lockUncancelable(self.io);
                defer self.api_mutex.unlock(self.io);
                return action(self, req, res);
            },
            .login => {
                if (self.logins_in_flight.fetchAdd(1, .acq_rel) >= 2) {
                    _ = self.logins_in_flight.fetchSub(1, .acq_rel);
                    res.header("Retry-After", "1");
                    reply.json(res, 429, "{\"error\":\"another sign-in is being checked; try again in a moment\"}");
                    return;
                }
                defer _ = self.logins_in_flight.fetchSub(1, .acq_rel);
                const address = @import("trusted_network.zig").clientBytes(req);
                if (self.login_limiter.retryAfter(self.io, address, self.now())) |seconds| {
                    std.log.scoped(.auth).warn("refused a sign-in from {f}: too many failed attempts, locked out for another {d}s", .{ req.address, seconds });
                    // httpz keeps the header slice until the response is
                    // written, so it must outlive this function.
                    res.header("Retry-After", std.fmt.allocPrint(res.arena, "{d}", .{seconds}) catch "60");
                    reply.json(res, 429, "{\"error\":\"too many failed sign-ins from this device; wait a few minutes and try again\"}");
                    return;
                }
                self.api_mutex.lockUncancelable(self.io);
                defer self.api_mutex.unlock(self.io);
                return action(self, req, res);
            },
        }
    }

    pub fn notFound(_: *App, req: *httpz.Request, res: *httpz.Response) !void {
        http_log.debug("{s} {s} from {f} -> 404 (no such route)", .{ methodName(req), req.url.path, req.address });
        reply.json(res, 404, "{\"error\":\"not found\"}");
    }

    /// httpz calls this when a handler returns an error; `dispatch` has
    /// already logged it with the request's details.
    pub fn uncaughtError(_: *App, _: *httpz.Request, res: *httpz.Response, _: anyerror) void {
        if (res.written) return;
        reply.json(res, 500, "{\"error\":\"internal server error; the server log has the details\"}");
    }
};

/// httpz fills `method_string` only for methods it has no enum value for.
fn methodName(req: *const httpz.Request) []const u8 {
    return if (req.method == .OTHER) req.method_string else @tagName(req.method);
}

fn copyInto(destination: []u8, length: *u8, source: []const u8) void {
    var count = @min(destination.len, source.len);
    if (count < source.len) {
        while (count > 0 and source[count] & 0xc0 == 0x80) count -= 1;
    }
    @memcpy(destination[0..count], source[0..count]);
    length.* = @intCast(count);
}

test "client host drops the port but keeps IPv6 addresses whole" {
    try std.testing.expectEqualStrings("192.168.0.20", clientHost("192.168.0.20:53211"));
    try std.testing.expectEqualStrings("[::1]", clientHost("[::1]:6565"));
    try std.testing.expectEqualStrings("", clientHost(""));
}

/// `https://tv.example.com:8443` against the request's `Host`: the same
/// authority, or a name the operator listed in DVBZIG_ALLOWED_HOSTS (a reverse
/// proxy usually rewrites `Host` to DVBZig's own address).
fn originAllowed(origin: []const u8, host: []const u8, allowed_hosts: []const u8) bool {
    const separator = std.mem.indexOf(u8, origin, "://") orelse return false;
    const authority = origin[separator + 3 ..];
    if (authority.len == 0 or std.mem.indexOfScalar(u8, authority, '/') != null) return false;
    if (std.ascii.eqlIgnoreCase(authority, std.mem.trim(u8, host, " \t"))) return true;
    // Default ports are left out of Origin but may be written in Host.
    const scheme = origin[0..separator];
    const default_port: []const u8 = if (std.ascii.eqlIgnoreCase(scheme, "https")) ":443" else ":80";
    const trimmed_host = std.mem.trim(u8, host, " \t");
    if (trimmed_host.len == authority.len + default_port.len and std.ascii.eqlIgnoreCase(trimmed_host[0..authority.len], authority) and std.mem.eql(u8, trimmed_host[authority.len..], default_port)) return true;
    if (allowed_hosts.len == 0) return false;
    const origin_host = host_check.hostPart(authority) orelse return false;
    // Only the operator's own entries count here; the built-in local names
    // are exactly the other apps on this network the check is about.
    var entries = std.mem.splitScalar(u8, allowed_hosts, ',');
    while (entries.next()) |entry_raw| {
        const entry = std.mem.trim(u8, entry_raw, " \t");
        if (entry.len == 0) continue;
        if (std.mem.eql(u8, entry, "*")) return true;
        if (entry[0] == '.') {
            if (std.ascii.eqlIgnoreCase(origin_host, entry[1..])) return true;
            if (origin_host.len > entry.len and std.ascii.eqlIgnoreCase(origin_host[origin_host.len - entry.len ..], entry)) return true;
        } else if (std.ascii.eqlIgnoreCase(origin_host, entry)) return true;
    }
    return false;
}

test "state-changing requests must come from DVBZig's own pages" {
    try std.testing.expect(originAllowed("http://192.168.1.20:6565", "192.168.1.20:6565", ""));
    try std.testing.expect(originAllowed("https://media-server:6443", "media-server:6443", ""));
    try std.testing.expect(originAllowed("http://tv.lan", "tv.lan:80", ""));
    // Another app on the same machine: same site, different origin.
    try std.testing.expect(!originAllowed("http://192.168.1.20:8123", "192.168.1.20:6565", ""));
    try std.testing.expect(!originAllowed("null", "192.168.1.20:6565", ""));
    try std.testing.expect(!originAllowed("https://attacker.example", "192.168.1.20:6565", ""));
    // Behind a reverse proxy that passes DVBZig's own address as Host.
    try std.testing.expect(originAllowed("https://tv.example.com", "192.168.1.20:6565", "tv.example.com"));
    try std.testing.expect(!originAllowed("https://tv.example.com.attacker.example", "192.168.1.20:6565", "tv.example.com"));
}
