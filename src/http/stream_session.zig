const std = @import("std");
const thread_name = @import("../thread_name.zig");

const log = std.log.scoped(.stream);
const dvb = @import("../dvb.zig");
const httpz = @import("httpz");
const App = @import("app.zig").App;
const reply = @import("response.zig");
const streams = @import("../control/streams.zig");
const mux_stream = @import("../control/mux_stream.zig");
const trusted_network = @import("trusted_network.zig");
const logging = @import("../log.zig");
const alternates = @import("../alternates.zig");
const scan = @import("../control/scan.zig");

/// One service failover may try: resolved while the media connection is
/// held, attached after it is released.
const Attempt = struct {
    channel: @import("../db.zig").StreamChannel,
    target: dvb.ScanTarget,
    kind: alternates.Kind,
    /// The transmitter, or the multiplex name when no site is recorded.
    site: Text(48),
};

/// `alternates.Served` over the live hubs.
const ServedHubs = struct {
    hubs: *mux_stream.Manager,

    fn isServing(context: *anyopaque, frequency_hz: u32, delivery_system: []const u8) bool {
        const self: *ServedHubs = @ptrCast(@alignCast(context));
        const system = if (std.mem.eql(u8, delivery_system, "DVB-T2")) dvb.sys_dvbt2 else dvb.sys_dvbt;
        return self.hubs.isServing(frequency_hz, system);
    }
};

/// Owns the whole live-stream handover: reserving the MUX and session slot,
/// committing the HTTP response, and handing the socket to a detached worker.
/// Kept out of the route module because the router should only express the
/// path; everything below the header write is transport, not routing.
///
/// Live streams are deliberately LAN-only rather than cookie-authenticated:
/// a player opens the URL outside the browser cookie jar.  The trusted-network
/// allow-list is therefore the boundary for this endpoint.
pub fn open(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const channel_id = req.param("channel_id") orelse {
        reply.json(res, 400, "{\"error\":\"invalid channel id\"}");
        return;
    };
    return openById(app, req, res, channel_id);
}

/// `HEAD` on a stream URL answers what a `GET` would carry without tuning
/// anything. Some players probe a URL like this before opening it.
pub fn head(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    if (!trusted_network.allows(app, req)) return deny(app, req, res);
    res.status = 200;
    res.header("Content-Type", "video/mp2t");
    res.header("Cache-Control", "no-store");
    res.header("X-Content-Type-Options", "nosniff");
    res.body = "";
}

fn deny(app: *App, req: *httpz.Request, res: *httpz.Response) void {
    app.noteMediaRejected(req);
    reply.json(res, 403, "{\"error\":\"stream access is limited to DVBZIG_TRUSTED_NETWORKS\"}");
}

/// HDHomeRun reports tuner contention with this header, and Plex shows its
/// own "all tuners in use" message for it rather than a generic failure.
fn tunerError(res: *httpz.Response, status: u16, code: []const u8, body: []const u8) void {
    res.header("X-HDHomeRun-Error", code);
    reply.json(res, status, body);
}

/// The HDHomeRun surface resolves a channel number to an id first, then joins
/// the same path, so both entry points share one implementation.
pub fn openById(app: *App, req: *httpz.Request, res: *httpz.Response, channel_id: []const u8) !void {
    const started_ms = std.Io.Clock.awake.now(app.io).toMilliseconds();
    if (!trusted_network.allows(app, req)) return deny(app, req, res);
    // Any web page open in a browser on the LAN could otherwise embed a
    // stream URL and quietly occupy a tuner. Browsers label such a request
    // cross-site; media players, Plex and ffmpeg send no Sec-Fetch headers,
    // and DVBZig's own web clients are same-origin.
    if (req.header("sec-fetch-site")) |site| if (std.ascii.eqlIgnoreCase(site, "cross-site")) {
        reply.json(res, 403, "{\"error\":\"live streams cannot be embedded by other websites\"}");
        return;
    };
    app.noteMediaRequest(req, "stream");
    // Resolve the channel and the stand-ins failover may use (see
    // `alternates.zig`). The connection is only needed for that; release it
    // before the stream starts so a long viewing session never holds it.
    var attempts: [alternates.max_attempts]Attempt = undefined;
    var attempt_count: usize = 0;
    defer for (attempts[0..attempt_count]) |attempt| attempt.channel.deinit(app.allocator);
    var requested_name: Text(96) = .{};
    {
        const media = app.acquireMediaDb();
        defer media.release();
        const catalogue = try media.db.listChannels();
        defer {
            for (catalogue) |entry| entry.deinit(app.allocator);
            app.allocator.free(catalogue);
        }
        const requested = for (catalogue) |entry| {
            if (std.mem.eql(u8, entry.id, channel_id)) break entry;
        } else {
            log.info("refused a stream of unknown channel {s} for {f}; the client's channel list may be out of date", .{ channel_id, req.address });
            tunerError(res, 404, "801 Unknown Channel", "{\"error\":\"channel was not found\"}");
            return;
        };
        requested_name = .init(requested.name);
        const plan = scan.selectedPlan(media.db) catch {
            reply.json(res, 500, "{\"error\":\"unable to load the configured transmitter plan\"}");
            return;
        };
        const stored = try media.db.alternatesOf(channel_id);
        defer {
            for (stored) |item| item.deinit(app.allocator);
            app.allocator.free(stored);
        }
        var fallback_ids: [16][]const u8 = undefined;
        const fallback_count = @min(stored.len, fallback_ids.len);
        for (stored[0..fallback_count], fallback_ids[0..fallback_count]) |item, *id| id.* = item.alternate_id;
        var served: ServedHubs = .{ .hubs = &app.mux_streams };
        const list = try alternates.candidates(app.allocator, catalogue, &plan, channel_id, fallback_ids[0..fallback_count], .{ .context = &served, .isServing = ServedHubs.isServing });
        defer app.allocator.free(list);
        for (list) |candidate| {
            const channel = media.db.streamChannel(candidate.channel.id) catch |err| switch (err) {
                // A service whose PMT was never captured cannot be filtered.
                error.InvalidState => continue,
                else => return err,
            } orelse continue;
            const delivery_system = switch (channel.delivery_system) {
                .dvbt => dvb.sys_dvbt,
                .dvbt2 => dvb.sys_dvbt2,
            };
            const target = for (plan.slice()) |target| {
                if (target.frequency_hz == channel.frequency_hz and target.delivery_system == delivery_system) break target;
            } else {
                channel.deinit(app.allocator);
                continue;
            };
            const site = if (candidate.channel.transmitter_site.len > 0) candidate.channel.transmitter_site else candidate.channel.multiplex_name;
            attempts[attempt_count] = .{ .channel = channel, .target = target, .kind = candidate.kind, .site = .init(site) };
            attempt_count += 1;
        }
        if (attempt_count == 0) {
            if (requested.is_stale) {
                log.warn("refused \"{s}\" for {f}: the last scan of its multiplex no longer found it", .{ requested.name, req.address });
                tunerError(res, 409, "801 Unknown Channel", "{\"error\":\"channel is no longer broadcast on its multiplex; rescan\"}");
            } else if (!alternates.streamable(requested, &plan)) {
                log.warn("refused \"{s}\" for {f}: {f} is not in the selected transmitter plan", .{ requested.name, req.address, logging.mhz(requested.frequency_hz) });
                tunerError(res, 409, "801 Unknown Channel", "{\"error\":\"channel is outside the configured transmitter plan; select its transmitter or relay and rescan\"}");
            } else {
                reply.json(res, 409, "{\"error\":\"channel is missing live-stream metadata\"}");
            }
            return;
        }
    }
    // The control plane chooses the existing warm/serving MUX first, then an
    // idle frontend, reclaiming a lingering one if it has to. Each stand-in is
    // tried in turn when it cannot.
    var contention = false;
    var chosen: ?usize = null;
    var client: mux_stream.ClientHandle = undefined;
    for (attempts[0..attempt_count], 0..) |attempt, index| {
        if (app.muxes.attachService(&app.mux_streams, attempt.target, attempt.channel.pmt_pid)) |handle| {
            client = handle;
            chosen = index;
            break;
        } else |err| {
            if (err != error.TuneFailed) contention = true;
            const more = index + 1 < attempt_count;
            log.warn("could not start \"{s}\" from {s} for {f} ({f}): {s}{s}", .{
                attempt.channel.name,
                attempt.site.slice(),
                req.address,
                logging.mhz(attempt.channel.frequency_hz),
                if (err == error.TuneFailed) "the tuner did not lock; check the aerial and signal" else @errorName(err),
                if (more) "; trying the next stand-in" else "",
            });
        }
    }
    const served_index = chosen orelse {
        app.noteStreamFailure(contention);
        if (contention) {
            tunerError(res, 503, "805 All Tuners In Use", "{\"error\":\"no available DVB frontend could serve this multiplex\"}");
        } else {
            tunerError(res, 503, "806 Tune Failed", "{\"error\":\"the tuner could not lock this multiplex; check the aerial and signal\"}");
        }
        return;
    };
    const served = attempts[served_index];
    const channel = served.channel;
    var served_by: Text(96) = .{};
    if (served.kind != .requested) {
        var served_by_buffer: [192]u8 = undefined;
        served_by = .init(std.fmt.bufPrint(&served_by_buffer, "{s} from {s}", .{ channel.name, served.site.slice() }) catch channel.name);
        log.info("\"{s}\" for {f} is served by {s}, a {s}", .{ requested_name.slice(), req.address, served_by.slice(), if (served.kind == .copy) "copy on another transmitter" else "fallback" });
    }
    // Every stream resource must be reserved before the response is committed.
    // Once `disown` runs the response can no longer report an error: writing a
    // header afterwards trips httpz's `written == false` assertion, and nothing
    // else would close the socket or release the MUX client.
    errdefer app.mux_streams.leave(client);
    var client_ip_buffer: [64]u8 = undefined;
    const client_ip = clientIp(req, &client_ip_buffer);
    const stream_handle = app.streams.start(
        client.adapter_index,
        client.frontend_index,
        channel_id,
        requested_name.slice(),
        client_ip,
        req.header("user-agent") orelse "Unknown client",
        app.telemetry.snapshot(app.io).uptime_seconds,
    ) orelse {
        log.warn("could not start \"{s}\" for {f}: every stream session slot is in use", .{ requested_name.slice(), req.address });
        app.mux_streams.leave(client);
        app.noteStreamFailure(true);
        tunerError(res, 503, "805 All Tuners In Use", "{\"error\":\"stream session capacity reached\"}");
        return;
    };
    errdefer app.streams.finish(stream_handle);
    // DVBZig's own TV app, which can tell its viewer why a stream ended.
    if (req.query() catch null) |query| if (query.get("viewer")) |token| app.streams.noteViewer(stream_handle, token);
    if (served_by.len > 0) app.streams.noteServedBy(stream_handle, served_by.slice());

    try res.conn.blockingMode();
    // HTTP/1.0 clients cannot receive chunked framing; they get the body
    // delimited by connection close, which is also valid for HTTP/1.1.
    const chunked = req.protocol != .HTTP10;
    var worker = StreamWorker{
        .app = app,
        .io = app.io,
        .adapter_index = client.adapter_index,
        .frontend_index = client.frontend_index,
        .client = client,
        .filter = dvb.LiveSession.sharedFilter(app.io, channel.service_id, channel.pmt_pid),
        .stream_handle = stream_handle,
        .stream = res.conn.stream,
        .chunked = chunked,
        .started_ms = started_ms,
    };
    worker.label = .init(requested_name.slice());
    worker.client_ip = .init(client_ip);
    worker.user_agent = .init(req.header("user-agent") orelse "unknown client");
    worker.frequency_hz = channel.frequency_hz;
    res.keepalive = false;
    // The head is written here rather than through httpz: its writer frames a
    // body it owns (a Content-Length, or a chunk it writes itself), while this
    // body is produced by a detached worker for as long as the viewer stays.
    try res.conn.writeAll(if (chunked) stream_head_chunked else stream_head_close);
    try res.disown();
    configureStreamSocket(worker.stream);

    // Register before spawning: App shutdown can then interrupt this exact
    // disowned socket and wait until the worker has finished every App access.
    app.registerLiveStreamWorker(stream_handle, worker.stream);
    const thread = std.Thread.spawn(.{}, streamWorker, .{worker}) catch |err| {
        // The socket is disowned, so this handler now owns closing it. Return
        // normally: httpz must not try to write a response over a taken socket.
        app.finishLiveStreamWorker(stream_handle);
        app.mux_streams.leave(client);
        worker.stream.close(worker.io);
        log.err("could not start \"{s}\" for {s}: unable to create the stream worker thread: {s}", .{ worker.label.slice(), worker.client_ip.slice(), @errorName(err) });
        return;
    };
    thread.detach();
}

const stream_head_common = "HTTP/1.1 200 OK\r\n" ++
    "Content-Type: video/mp2t\r\n" ++
    "Cache-Control: no-store\r\n" ++
    "X-Content-Type-Options: nosniff\r\n" ++
    "Connection: close\r\n";
const stream_head_chunked = stream_head_common ++ "Transfer-Encoding: chunked\r\n\r\n";
/// HTTP/1.0 clients cannot receive chunked framing; the body is delimited by
/// the connection closing.
const stream_head_close = stream_head_common ++ "\r\n";

/// A client that vanishes without closing its connection (Wi-Fi drop, a TV
/// put to sleep) would otherwise leave the worker blocked in `write` until
/// TCP gave up many minutes later, holding a stream slot all that time.
fn configureStreamSocket(stream: std.Io.net.Stream) void {
    const fd = stream.socket.handle;
    const timeout = std.posix.timeval{ .sec = 15, .usec = 0 };
    std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&timeout)) catch {};
    const enable: c_int = 1;
    std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.KEEPALIVE, std.mem.asBytes(&enable)) catch {};
    const idle: c_int = 20;
    const interval: c_int = 5;
    const probes: c_int = 3;
    std.posix.setsockopt(fd, std.posix.IPPROTO.TCP, std.os.linux.TCP.KEEPIDLE, std.mem.asBytes(&idle)) catch {};
    std.posix.setsockopt(fd, std.posix.IPPROTO.TCP, std.os.linux.TCP.KEEPINTVL, std.mem.asBytes(&interval)) catch {};
    std.posix.setsockopt(fd, std.posix.IPPROTO.TCP, std.os.linux.TCP.KEEPCNT, std.mem.asBytes(&probes)) catch {};
}

const StreamWorker = struct {
    app: *App,
    // Retain the I/O context by value so the final socket close does not need
    // to dereference App after it has unregistered from App's shutdown fence.
    io: std.Io,
    adapter_index: u8,
    frontend_index: u8,
    client: mux_stream.ClientHandle,
    filter: dvb.LiveSession,
    stream_handle: u16 = 0,
    stream: std.Io.net.Stream,
    chunked: bool,
    started_ms: i64,
    // Copies for the session's log lines, which outlive the request.
    label: Text(96) = .{},
    client_ip: Text(64) = .{},
    user_agent: Text(96) = .{},
    frequency_hz: u32 = 0,
};

/// A short string held by value, so a detached worker owns its copy.
fn Text(comptime capacity: usize) type {
    return struct {
        bytes: [capacity]u8 = undefined,
        len: usize = 0,

        fn init(source: []const u8) @This() {
            var text: @This() = .{};
            var count = @min(capacity, source.len);
            // Never cut a UTF-8 sequence in half.
            if (count < source.len) {
                while (count > 0 and source[count] & 0xc0 == 0x80) count -= 1;
            }
            @memcpy(text.bytes[0..count], source[0..count]);
            text.len = count;
            return text;
        }

        fn slice(self: *const @This()) []const u8 {
            return self.bytes[0..self.len];
        }
    };
}

/// What the end-of-session log line reports.
const SessionTotals = struct {
    bytes: u64 = 0,
    continuity_errors: u64 = 0,
    /// Why the worker stopped, in words for the log.
    reason: []const u8 = "the stream worker stopped",
    /// The viewer left or an administrator ended the stream, rather than
    /// DVBZig cutting it off.
    routine: bool = false,
};

fn logSessionEnd(worker: *const StreamWorker, totals: *const SessionTotals) void {
    const elapsed_ms = std.Io.Clock.awake.now(worker.io).toMilliseconds() - worker.started_ms;
    const kbps: u64 = if (elapsed_ms > 0) totals.bytes * 8 / @as(u64, @intCast(elapsed_ms)) else 0;
    const format = "\"{s}\" for {s} ended after {f}: {f} sent ({d}.{d} Mb/s), {d} continuity error(s); {s}";
    const args = .{
        worker.label.slice(),
        worker.client_ip.slice(),
        logging.duration(elapsed_ms),
        logging.bytes(totals.bytes),
        kbps / 1000,
        (kbps % 1000) / 100,
        totals.continuity_errors,
        totals.reason,
    };
    // A viewer closing the player, or an administrator ending a stream, is
    // routine; DVBZig cutting a stream off is something to look at.
    if (totals.routine) log.info(format, args) else log.warn(format, args);
}

/// The longest a new client waits for its hub to collect history.
const activate_cap_ms = 1500;

/// Packets read from the client's queue per iteration.
const read_packets = 348;
const packet_bytes = 188;

fn streamWorker(worker_value: StreamWorker) void {
    thread_name.set("stream a{d}/f{d}", .{ worker_value.adapter_index, worker_value.frontend_index });
    var worker = worker_value;
    // Defer order is deliberate. Finish all App-owned bookkeeping, then
    // unregister the socket, and only then close it using the copied I/O
    // context. While a socket is registered App shutdown holds the registry
    // lock as it calls shutdown, so no stale descriptor can be reused before
    // that shutdown reaches the live worker.
    defer worker.stream.close(worker.io);
    defer worker.app.finishLiveStreamWorker(worker.stream_handle);
    defer worker.app.mux_streams.leave(worker.client);
    var totals: SessionTotals = .{};
    defer logSessionEnd(&worker, &totals);
    // A freshly tuned hub needs a moment of history before the client's PMT
    // can be trimmed of silent audio; see mux_stream.min_history_ms. A
    // source that never delivers is started anyway after the cap.
    const activate_started = std.Io.Clock.awake.now(worker.io).toMilliseconds();
    const started = while (true) {
        if (worker.app.streams.stopRequested(worker.stream_handle)) return endCleanly(&worker, &totals);
        const force = std.Io.Clock.awake.now(worker.io).toMilliseconds() - activate_started >= activate_cap_ms;
        const result = worker.app.mux_streams.activate(worker.client, worker.filter.service_id, force) catch |err| {
            totals.reason = if (err == error.StreamClosed) "its multiplex reader stopped before the first packet" else @errorName(err);
            return;
        };
        if (result) |value| break value;
        std.Io.sleep(worker.io, std.Io.Duration.fromMilliseconds(10), .awake) catch {
            totals.reason = "server shutting down";
            return;
        };
    };
    worker.filter.omitPids(started.silent());
    if (started.silent_count > 0) {
        log.debug("\"{s}\" for {s}: left {d} silent audio PID(s) out of the PMT (first 0x{x})", .{ worker.label.slice(), worker.client_ip.slice(), started.silent_count, started.silent_pids[0] });
    }
    // The input batch and the output chunk live on the heap: together they
    // are larger than is comfortable on a detached thread's stack.
    const input = worker.app.allocator.alloc(u8, packet_bytes * read_packets) catch {
        totals.reason = "out of memory";
        return;
    };
    defer worker.app.allocator.free(input);
    // Room for the chunk-size line and trailer around the selected packets,
    // so each chunk goes out in a single write.
    const output = worker.app.allocator.alloc(u8, packet_bytes * read_packets + 32) catch {
        totals.reason = "out of memory";
        return;
    };
    defer worker.app.allocator.free(output);
    var continuity = ContinuityTracker{};
    var known_generation = worker.filter.pidGeneration();
    var first_byte = true;
    while (true) {
        if (worker.app.streams.stopRequested(worker.stream_handle)) return endCleanly(&worker, &totals);
        const length = worker.app.mux_streams.read(worker.client, input) catch |err| {
            // The hub closes its clients when its reader stops: shutdown, a
            // retune for a scan, or the tuner failing or being unplugged.
            totals.reason = switch (err) {
                error.StreamClosed => "its multiplex reader stopped (shutdown, tuner lost or reclaimed)",
                error.ClientTooSlow => "dropped: the client fell several seconds behind and its queue overflowed (slow network or a paused player)",
            };
            return;
        };
        if (length == 0) {
            // A full-MUX source can add a batch in a few ms. Poll promptly so
            // a new client drains its queue before a broadcast burst fills it.
            std.Io.sleep(worker.io, std.Io.Duration.fromMilliseconds(4), .awake) catch {
                totals.reason = "server shutting down";
                return;
            };
            continue;
        }
        const header_room = 16;
        const selected_length = worker.filter.filterPackets(input[0..length], output[header_room .. output.len - 2]) catch |err| {
            totals.reason = @errorName(err);
            return;
        };
        if (worker.filter.pidGeneration() != known_generation) {
            known_generation = worker.filter.pidGeneration();
            worker.app.mux_streams.addPids(worker.client, worker.filter.servicePids()) catch |err| {
                totals.reason = if (err == error.StreamClosed) "its multiplex reader stopped" else "the service's PIDs could not be added to the multiplex filter";
                return;
            };
        }
        if (selected_length == 0) continue;
        const payload = output[header_room .. header_room + selected_length];
        const errors = continuity.check(payload);
        // Pass the selected transport stream through unchanged. A client can
        // connect between video access units; withholding H.264 packets here
        // discarded the SPS/PPS that a later IDR needs and could make VLC
        // abandon the stream. MPEG-TS players already resynchronise at the
        // next broadcast random-access point.
        const frame = if (worker.chunked) frameChunk(output, header_room, selected_length) else payload;
        writeAll(worker.io, worker.stream, frame) catch {
            totals.routine = true;
            if (worker.app.streams.stopRequested(worker.stream_handle)) {
                totals.reason = ended_by_administrator;
                return;
            }
            // Closing the player, or a client that stopped reading for the
            // 15 s send timeout (a TV asleep, a dropped Wi-Fi link).
            totals.reason = "the client disconnected or stopped reading";
            return;
        };
        if (first_byte) {
            first_byte = false;
            const elapsed = std.Io.Clock.awake.now(worker.io).toMilliseconds() - worker.started_ms;
            log.info("\"{s}\" started for {s} ({s}) on adapter{d}/frontend{d} at {f}: first byte after {f}, {f} fast-start backlog", .{
                worker.label.slice(),
                worker.client_ip.slice(),
                worker.user_agent.slice(),
                worker.adapter_index,
                worker.frontend_index,
                logging.mhz(worker.frequency_hz),
                logging.duration(elapsed),
                logging.bytes(started.backlog_bytes),
            });
            worker.app.streams.noteStart(worker.stream_handle, started.backlog_bytes, @intCast(@max(0, @min(elapsed, std.math.maxInt(u32)))));
        }
        worker.app.streams.addBytes(worker.stream_handle, selected_length, errors);
        totals.bytes += selected_length;
        totals.continuity_errors += errors;
    }
}

const ended_by_administrator = "ended by an administrator";

/// Finish a stream an administrator ended. The terminating chunk tells the
/// player this is the end of the stream rather than a dropped connection, which
/// some players answer by reconnecting.
fn endCleanly(worker: *const StreamWorker, totals: *SessionTotals) void {
    totals.reason = ended_by_administrator;
    totals.routine = true;
    if (worker.chunked) writeAll(worker.io, worker.stream, "0\r\n\r\n") catch {};
}

/// Put the chunk-size line immediately before the payload that already sits
/// at `payload_start`, and the CRLF trailer after it; return the whole frame.
fn frameChunk(buffer: []u8, payload_start: usize, payload_length: usize) []const u8 {
    var size_line: [16]u8 = undefined;
    const line = std.fmt.bufPrint(&size_line, "{x}\r\n", .{payload_length}) catch unreachable;
    const start = payload_start - line.len;
    @memcpy(buffer[start..payload_start], line);
    const end = payload_start + payload_length;
    buffer[end] = '\r';
    buffer[end + 1] = '\n';
    return buffer[start .. end + 2];
}

fn writeAll(io: std.Io, stream: std.Io.net.Stream, data: []const u8) !void {
    var writer = stream.writer(io, &.{});
    try writer.interface.writeAll(data);
    try writer.interface.flush();
}

/// Counts continuity-counter gaps in the packets a client is sent, as a
/// per-stream health figure. Duplicates (same counter) and packets without
/// payload are not errors; a discontinuity flag resets the expectation.
const ContinuityTracker = struct {
    pids: [32]u16 = @splat(0x1fff),
    counters: [32]u4 = @splat(0),
    count: usize = 0,

    fn check(self: *ContinuityTracker, data: []const u8) u32 {
        var errors: u32 = 0;
        var offset: usize = 0;
        while (offset + packet_bytes <= data.len) : (offset += packet_bytes) {
            const packet = data[offset .. offset + packet_bytes];
            const pid = (@as(u16, packet[1] & 0x1f) << 8) | packet[2];
            if (pid == 0x0000 or pid == 0x1fff) continue; // PAT is rewritten
            const adaptation = (packet[3] >> 4) & 0x03;
            if (adaptation == 0 or adaptation == 2) continue;
            const counter: u4 = @intCast(packet[3] & 0x0f);
            const discontinuity = adaptation == 3 and packet[4] > 0 and packet[5] & 0x80 != 0;
            const slot = self.slotFor(pid) orelse continue;
            if (slot.fresh or discontinuity) {
                self.counters[slot.index] = counter;
                continue;
            }
            const previous = self.counters[slot.index];
            if (counter != previous and counter != previous +% 1) errors += 1;
            self.counters[slot.index] = counter;
        }
        return errors;
    }

    fn slotFor(self: *ContinuityTracker, pid: u16) ?struct { index: usize, fresh: bool } {
        for (self.pids[0..self.count], 0..) |known, index| {
            if (known == pid) return .{ .index = index, .fresh = false };
        }
        if (self.count == self.pids.len) return null;
        self.pids[self.count] = pid;
        self.count += 1;
        return .{ .index = self.count - 1, .fresh = true };
    }
};

fn clientIp(req: *httpz.Request, buffer: *[64]u8) []const u8 {
    return std.fmt.bufPrint(buffer, "{f}", .{req.address}) catch "Unknown IP";
}

test "chunk framing wraps the payload in place" {
    var buffer: [64]u8 = undefined;
    @memcpy(buffer[16..21], "hello");
    try std.testing.expectEqualStrings("5\r\nhello\r\n", frameChunk(&buffer, 16, 5));
}

test "continuity tracking counts gaps but not duplicates or the first packet" {
    var packets: [packet_bytes * 4]u8 = @splat(0xff);
    const counters = [_]u8{ 3, 4, 4, 7 };
    for (counters, 0..) |counter, index| {
        const packet = packets[index * packet_bytes ..][0..packet_bytes];
        packet[0] = 0x47;
        packet[1] = 0x01;
        packet[2] = 0x00;
        packet[3] = 0x10 | counter;
    }
    var tracker = ContinuityTracker{};
    try std.testing.expectEqual(@as(u32, 1), tracker.check(&packets));
}
