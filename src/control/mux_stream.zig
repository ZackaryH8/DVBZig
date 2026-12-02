const std = @import("std");
const thread_name = @import("../thread_name.zig");

const log = std.log.scoped(.mux);
const logging = @import("../log.zig");
const dvb = @import("../dvb.zig");
const ts = @import("../psi.zig").ts;
const tuner = @import("tuner_manager.zig");
const Hub = @import("mux_stream/Hub.zig");
const Client = @import("mux_stream/Client.zig");

pub const max_hubs = 8;
// One tuned multiplex is a shared source, not an eight-viewer device.  A
// player can briefly overlap old and new HTTP requests while changing channel,
// so leave headroom above ordinary household viewing without allocating any
// packet buffers until a client actually joins.
pub const max_clients_per_hub = 32;
pub const max_client_pids = 32;
pub const packet_bytes = 188;
/// Each client's queue holds only its own service's packets, so this is
/// several seconds of even an HD channel. It has to absorb a Wi-Fi stall or a
/// Plex transcoder pause without the client being dropped as slow, and it also
/// carries the fast-start backlog (half of it, up to ~4.6 MB, about 5 s of
/// a UK HD service).
pub const buffer_bytes = packet_bytes * 49152;
/// The most of a new client's queue that the fast-start backlog may take, so
/// live packets arriving behind it still have room.
pub const max_backlog_bytes = buffer_bytes / 2;
/// Recent packets of the whole multiplex kept per hub, for one second at a
/// full DVB-T2 MUX rate (40 Mbit/s). `Manager.history_bytes` is this times
/// DVBZIG_FAST_START_SECONDS: a viewer joining a running MUX starts from a
/// decodable frame with that much video already queued.
///
/// Plex's recorder cuts 1-second segments, so the backlog becomes segments a
/// player has at once. Measured 2026-11-28: at 5 s (3-4 segments) the Nvidia
/// Shield started a warm channel in ~2 s instead of ~3 s at 2.5 s, but Plex
/// Web's DASH player in Firefox stalled, fetching only on manifest refresh.
/// The cost of more is also starting that much further behind live.
pub const history_bytes_per_second = packet_bytes * 26596;
const default_history_bytes = history_bytes_per_second * 5;
/// A hub reads up to this much per DVR read.
const read_batch_bytes = packet_bytes * 256;

/// A handle is generation-tagged so a detached HTTP worker from an old hub
/// can never clear a client that happens to reuse the same array slot later.
pub const ClientHandle = struct {
    hub: u8,
    client: u8,
    generation: u64,
    adapter_index: u8,
    frontend_index: u8,
};

/// Joining distinguishes "there is no source for this MUX" from a source
/// that is deliberately draining or cannot accept another service. The
/// control plane can then use a different idle frontend without ever creating
/// a second reader on the same pinned frontend.
pub const JoinOutcome = union(enum) {
    joined: ClientHandle,
    none,
    draining,
    saturated,
    /// Another request is tuning this MUX right now. Waiting for it is far
    /// cheaper than tuning a second frontend to the same frequency, and it is
    /// exactly what Plex causes by opening a channel twice in quick succession.
    starting,
};

/// The control plane uses this small projection to distinguish a locked
/// frontend from a genuinely warm MUX reader.  `psi_ready` means the resident
/// reader has observed PSI (at least PAT) on the multiplex; per-service PMTs
/// are added as clients attach.
pub const HubSnapshot = struct {
    running: bool = false,
    borrowed_pin: bool = false,
    keep_warm: bool = false,
    psi_ready: bool = false,
    /// No viewers, but kept tuned for a short while after the last one left.
    lingering: bool = false,
    client_count: u8 = 0,
    frequency_hz: u32 = 0,
    bandwidth_hz: u32 = 0,
    delivery_system: u8 = 0,
};

/// What a new client was started with, for logging and tests.
pub const FastStart = struct {
    backlog_bytes: usize = 0,
    from_key_frame: bool = false,
    /// Audio PIDs listed in the PMT with no packet in the hub's history. The
    /// HTTP worker leaves them out of the client's PMT (LiveSession.omitPids).
    silent_pids: [dvb.LiveSession.max_omitted_pids]u16 = @splat(0),
    silent_count: usize = 0,

    pub fn silent(self: *const FastStart) []const u16 {
        return self.silent_pids[0..self.silent_count];
    }
};

/// How much of the multiplex a hub must have seen before a client is started
/// from it. It is long enough to tell a silent audio PID from one between PES
/// packets (UK DVB-T2 audio PES arrive every ~128 ms), and short next to a
/// GOP (~1 s): a cold-tuned client cannot be probed before its first key
/// frame anyway, and nothing is lost while it waits because the backlog is
/// replayed from history.
pub const min_history_ms = 500;

/// Owns one reader per tuned MUX and gives each HTTP worker its own bounded
/// packet queue. A slow client is isolated and disconnected instead of
/// stalling the other viewers sharing the multiplex.
pub const Manager = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    tuners: *tuner.Manager,
    mutex: std.Io.Mutex = .init,
    hubs: [max_hubs]Hub = @splat(.{}),
    next_generation: u64 = 1,
    /// How long an on-demand MUX stays tuned after its last viewer leaves.
    /// Plex routinely closes a tuner stream and reopens it moments later (a
    /// probe connection, then the real one; or a client hopping back), and a
    /// retune each time costs seconds. A lingering hub is reclaimed at once
    /// when its frontend is needed for something else.
    linger_ms: u32 = 30_000,
    /// Size of each hub's history ring; see `history_bytes_per_second`.
    history_bytes: usize = default_history_bytes,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, tuners: *tuner.Manager) Manager {
        return .{ .allocator = allocator, .io = io, .tuners = tuners };
    }

    pub fn deinit(self: *Manager) void {
        self.mutex.lockUncancelable(self.io);
        for (&self.hubs) |*hub| {
            // Shutdown is the one case that overrides a durable warm intent:
            // workers must drain and close before the owning process frees its
            // controller and tuner registry.
            hub.keep_warm = false;
            hub.release_now = true;
            for (&hub.clients) |*client| self.clearClient(client);
        }
        self.mutex.unlock(self.io);
        while (true) {
            self.mutex.lockUncancelable(self.io);
            var running = false;
            for (self.hubs) |hub| {
                if (hub.running or hub.starting) running = true;
            }
            self.mutex.unlock(self.io);
            if (!running) return;
            std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(10), .awake) catch return;
        }
    }

    /// Whether a running hub would take a new client on this multiplex now.
    /// Read-only: it claims nothing, so the answer can be stale by the time a
    /// caller acts on it. Used only to prefer a multiplex that is already
    /// tuned; `join` still decides.
    pub fn isServing(self: *Manager, frequency_hz: u32, delivery_system: u8) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (&self.hubs) |*hub| {
            if (hub.frequency_hz != frequency_hz or hub.delivery_system != delivery_system) continue;
            if (hub.running and !hub.stopping and !hub.release_now and !hub.draining and hub.accepting_clients) return true;
        }
        return false;
    }

    pub fn join(self: *Manager, frequency_hz: u32, bandwidth_hz: u32, delivery_system: u8, pmt_pid: u16) JoinOutcome {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (&self.hubs, 0..) |*hub, hub_index| {
            if (hub.frequency_hz != frequency_hz or hub.bandwidth_hz != bandwidth_hz or hub.delivery_system != delivery_system) continue;
            if (hub.starting and !hub.running) return .starting;
            if (!hub.running) continue;
            if (hub.stopping or hub.release_now or hub.draining or !hub.accepting_clients) return .draining;
            const client = self.addClient(hub, hub_index) orelse return .saturated;
            hub.clients[client.client].pmt_pid = pmt_pid;
            addClientPids(hub, &hub.clients[client.client], &.{ 0x0000, pmt_pid }) catch {
                self.clearClient(&hub.clients[client.client]);
                removeUnusedPids(hub);
                return .saturated;
            };
            hub.idle_since_ms = null;
            return .{ .joined = client };
        }
        return .none;
    }

    /// Start the resident reader for a warm-pinned MUX. It deliberately has
    /// no client at first: the source worker keeps draining PSI until a
    /// service joins. Repeated calls are idempotent for the same frontend.
    pub fn warmPinned(self: *Manager, adapter_index: u8, frontend_index: u8, frequency_hz: u32, bandwidth_hz: u32, delivery_system: u8, tune_epoch: u64) !void {
        self.mutex.lockUncancelable(self.io);
        for (&self.hubs) |*hub| {
            if (!hub.running or hub.stopping) continue;
            if (hub.adapter_index != adapter_index or hub.frontend_index != frontend_index) continue;
            if (hub.frequency_hz != frequency_hz or hub.bandwidth_hz != bandwidth_hz or hub.delivery_system != delivery_system) {
                self.mutex.unlock(self.io);
                return error.FrontendAlreadyServingAnotherMux;
            }
            hub.keep_warm = true;
            // Do not make a recovered hub joinable merely because the
            // watchdog regained RF lock.  A PAT from this tune epoch must
            // arrive first; otherwise an old PSI-ready bit could advertise a
            // stale MUX as immediately usable.
            if (tune_epoch < hub.tune_epoch) {
                self.mutex.unlock(self.io);
                return;
            }
            if (tune_epoch > hub.tune_epoch) {
                hub.tune_epoch = tune_epoch;
                hub.fencePsi();
            }
            hub.enablePsiGate();
            self.mutex.unlock(self.io);
            return;
        }
        const slot = self.reserveSlot(frequency_hz, bandwidth_hz, delivery_system) orelse {
            self.mutex.unlock(self.io);
            return error.StreamCapacityReached;
        };
        self.mutex.unlock(self.io);

        var source = dvb.MuxSource.openPinned(self.io, adapter_index, frontend_index) catch |err| {
            self.releaseSlot(slot.hub);
            return err;
        };
        source.addPid(0x0000) catch |err| { // PAT proves the resident PSI path is live.
            source.deinit();
            self.releaseSlot(slot.hub);
            return err;
        };
        const history = self.allocator.alloc(u8, self.history_bytes) catch null;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        slot.hub.* = .{
            .running = true,
            .generation = self.takeGeneration(),
            .adapter_index = adapter_index,
            .frontend_index = frontend_index,
            .frequency_hz = frequency_hz,
            .bandwidth_hz = bandwidth_hz,
            .delivery_system = delivery_system,
            .borrowed_pin = true,
            .keep_warm = true,
            .accepting_clients = false,
            .tune_epoch = tune_epoch,
            .rf_ready_for_psi = true,
            .psi_gate_epoch = 1,
            .source = source,
            .history = history,
        };
        const thread = std.Thread.spawn(.{}, sourceWorker, .{ self, @as(u8, @intCast(slot.index)) }) catch |err| {
            self.resetHub(slot.hub);
            return err;
        };
        thread.detach();
    }

    /// Stop retaining an otherwise idle warm reader. If viewers are attached,
    /// their hub remains alive until the final client leaves; the control
    /// plane retains the pin lease until that reader has fully drained.
    pub fn stopWarmPinned(self: *Manager, adapter_index: u8, frontend_index: u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (&self.hubs) |*hub| {
            if (!hub.running or hub.adapter_index != adapter_index or hub.frontend_index != frontend_index) continue;
            if (hub.borrowed_pin) {
                hub.keep_warm = false;
                hub.fencePsi();
            }
            return;
        }
    }

    /// Fence a resident pinned reader while its watchdog is recovering RF
    /// lock. Existing clients remain attached, but no new client may join and
    /// the next ready signal must come from a PAT observed after this epoch.
    pub fn fenceWarmPinned(self: *Manager, adapter_index: u8, frontend_index: u8, tune_epoch: u64) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (&self.hubs) |*hub| {
            if (!hub.running or !hub.borrowed_pin or hub.adapter_index != adapter_index or hub.frontend_index != frontend_index) continue;
            // Reconciliation can observe an older snapshot after a later
            // recovery has already fenced this hub. Never roll the reader
            // backwards to an old epoch, or an old packet batch could satisfy
            // the readiness check again.
            if (tune_epoch < hub.tune_epoch) return;
            hub.tune_epoch = tune_epoch;
            hub.fencePsi();
            return;
        }
    }

    pub fn snapshotFor(self: *Manager, adapter_index: u8, frontend_index: u8) HubSnapshot {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.hubs) |hub| {
            if (!hub.running or hub.adapter_index != adapter_index or hub.frontend_index != frontend_index) continue;
            var client_count: u8 = 0;
            for (hub.clients) |client| {
                if (client.active and !client.closing) client_count +|= 1;
            }
            return .{
                .running = true,
                .borrowed_pin = hub.borrowed_pin,
                .keep_warm = hub.keep_warm,
                .psi_ready = hub.psi_ready,
                .lingering = client_count == 0 and hub.owns_lease and !hub.keep_warm and !hub.stopping,
                .client_count = client_count,
                .frequency_hz = hub.frequency_hz,
                .bandwidth_hz = hub.bandwidth_hz,
                .delivery_system = hub.delivery_system,
            };
        }
        return .{};
    }

    /// End one client-less, lingering on-demand hub so its frontend returns to
    /// the pool, and wait (briefly) until it has. The one idle longest goes
    /// first, since it is the least likely to be reopened. Returns false when
    /// there was nothing to reclaim.
    ///
    /// Only a frontend the caller could then use is taken: one it has not
    /// tried and, for a viewer, one that receives `delivery_system`.
    pub fn reclaimLingering(self: *Manager, delivery_system: ?u8, tried: *const tuner.Manager.Tried) bool {
        self.mutex.lockUncancelable(self.io);
        var target: ?struct { index: usize, generation: u64 } = null;
        var longest: i64 = std.math.maxInt(i64);
        for (&self.hubs, 0..) |*hub, index| {
            if (!hub.running or !hub.owns_lease or hub.keep_warm or hub.stopping or hub.release_now or hub.hasClients()) continue;
            if (tried.isSet(tuner.Manager.triedIndex(.{ .adapter_index = hub.adapter_index, .frontend_index = hub.frontend_index, .owner = .stream }))) continue;
            if (delivery_system) |system| if (!self.tuners.canReceive(hub.adapter_index, hub.frontend_index, system)) continue;
            // Null means its last viewer left so recently that its reader has
            // not looked yet.
            const since = hub.idle_since_ms orelse std.math.maxInt(i64) - 1;
            if (since >= longest) continue;
            longest = since;
            target = .{ .index = index, .generation = hub.generation };
        }
        if (target) |found| self.hubs[found.index].release_now = true;
        self.mutex.unlock(self.io);
        const found = target orelse return false;
        var waited: u32 = 0;
        while (waited < 2000) : (waited += 10) {
            self.mutex.lockUncancelable(self.io);
            const hub = &self.hubs[found.index];
            // A worker releases its lease in the same step as its hub.
            const gone = !hub.running or hub.generation != found.generation;
            self.mutex.unlock(self.io);
            if (gone) return true;
            std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(10), .awake) catch return true;
        }
        return true;
    }

    pub fn setLinger(self: *Manager, seconds: u32) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.linger_ms = seconds * 1000;
    }

    pub fn lingerSeconds(self: *Manager) u32 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.linger_ms / 1000;
    }

    /// While a frontend is disabled its hub keeps its viewers but takes no
    /// more, and ends when the last of them leaves.
    pub fn setDraining(self: *Manager, adapter_index: u8, frontend_index: u8, draining: bool) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (&self.hubs) |*hub| {
            if (hub.running and hub.adapter_index == adapter_index and hub.frontend_index == frontend_index) hub.draining = draining;
        }
    }

    /// `lease` must already belong to this frontend. The source worker releases
    /// it after the final client disconnects and the linger has passed.
    pub fn open(self: *Manager, adapter_index: u8, frontend_index: u8, target: dvb.ScanTarget, pmt_pid: u16) !ClientHandle {
        self.mutex.lockUncancelable(self.io);
        const slot = self.reserveSlot(target.frequency_hz, target.bandwidth_hz, target.delivery_system) orelse {
            self.mutex.unlock(self.io);
            return error.StreamCapacityReached;
        };
        self.mutex.unlock(self.io);
        const tune_started = std.Io.Clock.awake.now(self.io).toMilliseconds();
        var source = dvb.MuxSource.open(self.io, adapter_index, frontend_index, target) catch |err| {
            log.debug("adapter{d}/frontend{d} could not tune {f} ({s}): {s}", .{ adapter_index, frontend_index, logging.mhz(target.frequency_hz), dvb.deliverySystemName(target.delivery_system), @errorName(err) });
            self.releaseSlot(slot.hub);
            return err;
        };
        log.info("adapter{d}/frontend{d} tuned to {f} ({s}) for a viewer in {f}", .{
            adapter_index,
            frontend_index,
            logging.mhz(target.frequency_hz),
            dvb.deliverySystemName(target.delivery_system),
            logging.duration(std.Io.Clock.awake.now(self.io).toMilliseconds() - tune_started),
        });
        source.addPid(0x0000) catch |err| {
            source.deinit();
            self.releaseSlot(slot.hub);
            return err;
        };
        source.addPid(pmt_pid) catch |err| {
            source.deinit();
            self.releaseSlot(slot.hub);
            return err;
        };
        const history = self.allocator.alloc(u8, self.history_bytes) catch null;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        slot.hub.* = .{ .running = true, .generation = self.takeGeneration(), .adapter_index = adapter_index, .frontend_index = frontend_index, .frequency_hz = target.frequency_hz, .bandwidth_hz = target.bandwidth_hz, .delivery_system = target.delivery_system, .owns_lease = true, .source = source, .history = history };
        const client = self.addClient(slot.hub, slot.index) orelse {
            self.resetHub(slot.hub);
            return error.StreamCapacityReached;
        };
        const entry = &slot.hub.clients[client.client];
        entry.pmt_pid = pmt_pid;
        entry.setPids(&.{ 0x0000, pmt_pid });
        const thread = std.Thread.spawn(.{}, sourceWorker, .{ self, @as(u8, @intCast(slot.index)) }) catch |err| {
            self.clearClient(entry);
            self.resetHub(slot.hub);
            return err;
        };
        thread.detach();
        return client;
    }

    /// Start a reader on a frontend held by PinnedMuxManager.  It opens its
    /// own DVR/demux handles, but deliberately does not tune, close, or
    /// release the pinned frontend.
    pub fn openPinned(self: *Manager, adapter_index: u8, frontend_index: u8, frequency_hz: u32, bandwidth_hz: u32, delivery_system: u8, pmt_pid: u16) !ClientHandle {
        self.mutex.lockUncancelable(self.io);
        for (self.hubs) |hub| {
            if ((hub.running or hub.starting) and hub.adapter_index == adapter_index and hub.frontend_index == frontend_index) {
                self.mutex.unlock(self.io);
                return error.FrontendAlreadyServingAnotherMux;
            }
        }
        const slot = self.reserveSlot(frequency_hz, bandwidth_hz, delivery_system) orelse {
            self.mutex.unlock(self.io);
            return error.StreamCapacityReached;
        };
        self.mutex.unlock(self.io);
        var source = dvb.MuxSource.openPinned(self.io, adapter_index, frontend_index) catch |err| {
            self.releaseSlot(slot.hub);
            return err;
        };
        source.addPid(0x0000) catch |err| {
            source.deinit();
            self.releaseSlot(slot.hub);
            return err;
        };
        source.addPid(pmt_pid) catch |err| {
            source.deinit();
            self.releaseSlot(slot.hub);
            return err;
        };
        const history = self.allocator.alloc(u8, self.history_bytes) catch null;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        slot.hub.* = .{ .running = true, .generation = self.takeGeneration(), .adapter_index = adapter_index, .frontend_index = frontend_index, .frequency_hz = frequency_hz, .bandwidth_hz = bandwidth_hz, .delivery_system = delivery_system, .borrowed_pin = true, .source = source, .history = history };
        const client = self.addClient(slot.hub, slot.index) orelse {
            self.resetHub(slot.hub);
            return error.StreamCapacityReached;
        };
        const entry = &slot.hub.clients[client.client];
        entry.pmt_pid = pmt_pid;
        entry.setPids(&.{ 0x0000, pmt_pid });
        const thread = std.Thread.spawn(.{}, sourceWorker, .{ self, @as(u8, @intCast(slot.index)) }) catch |err| {
            self.clearClient(entry);
            self.resetHub(slot.hub);
            return err;
        };
        thread.detach();
        return client;
    }

    pub fn addPids(self: *Manager, handle: ClientHandle, pids: []const u16) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (handle.hub >= max_hubs or handle.client >= max_clients_per_hub) return error.StreamClosed;
        const hub = &self.hubs[handle.hub];
        if (!hub.running or hub.generation != handle.generation) return error.StreamClosed;
        const client = &hub.clients[handle.client];
        if (!client.active) return error.StreamClosed;
        try addClientPids(hub, client, pids);
    }

    /// Enable source delivery after the detached HTTP worker has taken over
    /// the socket. This closes the startup race where a busy full-MUX reader
    /// could overflow a new client's ring before its first `read`.
    ///
    /// It is also where a client joining a running MUX is fast-started: the
    /// hub's recent history is searched for the service's PMT and the latest
    /// key frame, and the client's queue is primed with PAT, PMT and every
    /// packet of the service from that key frame on. A player then decodes
    /// immediately instead of waiting up to a full GOP for the next key frame,
    /// and Plex's transcoder gets enough data to probe the stream at once.
    ///
    /// Returns null while the hub has seen less than `min_history_ms` of the
    /// multiplex (a fresh tune); the worker calls again shortly. `force`
    /// starts the client regardless, without silent-PID detection, for a
    /// source that never delivers.
    pub fn activate(self: *Manager, handle: ClientHandle, service_id: u16, force: bool) !?FastStart {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const client = getClient(self, handle) orelse return error.StreamClosed;
        if (client.closing) return error.StreamClosed;
        const hub = &self.hubs[handle.hub];
        const covered = if (hub.history_started_ms) |since|
            std.Io.Clock.awake.now(self.io).toMilliseconds() - since >= min_history_ms
        else
            false;
        if (hub.history != null and !covered and !force) return null;
        const result = hub.primeFromHistory(client, service_id, covered);
        client.receiving = true;
        return result;
    }

    pub fn read(self: *Manager, handle: ClientHandle, destination: []u8) !usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const client = getClient(self, handle) orelse return error.StreamClosed;
        // `closing` is only ever set when the client's queue overflowed.
        if (client.closing) return error.ClientTooSlow;
        const count = @min(destination.len, client.used);
        if (count == 0) return 0;
        const first = @min(count, buffer_bytes - client.start);
        const buffer = client.buffer orelse return error.StreamClosed;
        @memcpy(destination[0..first], buffer[client.start .. client.start + first]);
        if (first < count) @memcpy(destination[first..count], buffer[0 .. count - first]);
        client.start = (client.start + count) % buffer_bytes;
        client.used -= count;
        return count;
    }

    pub fn leave(self: *Manager, handle: ClientHandle) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const client = getClient(self, handle) orelse return;
        self.clearClient(client);
        removeUnusedPids(&self.hubs[handle.hub]);
    }

    fn sourceWorker(self: *Manager, hub_index: u8) void {
        {
            self.mutex.lockUncancelable(self.io);
            const hub = &self.hubs[hub_index];
            const adapter = hub.adapter_index;
            const frontend = hub.frontend_index;
            self.mutex.unlock(self.io);
            thread_name.set("mux a{d}/f{d}", .{ adapter, frontend });
        }
        var stop_reason: []const u8 = "its reader could not allocate a packet buffer";
        var failed = true;
        defer {
            self.mutex.lockUncancelable(self.io);
            const hub = &self.hubs[hub_index];
            const adapter = hub.adapter_index;
            const frontend = hub.frontend_index;
            const frequency_hz = hub.frequency_hz;
            const owns_lease = hub.owns_lease;
            var source = hub.source;
            const history = hub.history;
            // The reader also stops on a read failure, and then its clients
            // are still attached and still own their rings.  Release them
            // before the hub is reset: `leave` refuses a hub that is no
            // longer running, so afterwards nothing can reach them.
            for (&hub.clients) |*client| self.clearClient(client);
            // The slot stays taken until the devices are closed, and is then
            // freed in one step with the lease. Anyone waiting for this hub to
            // go can therefore claim its frontend as soon as it has.
            hub.stopping = true;
            hub.source = null;
            hub.history = null;
            self.mutex.unlock(self.io);
            if (source) |*item| item.deinit();
            if (history) |buffer| self.allocator.free(buffer);
            self.mutex.lockUncancelable(self.io);
            if (owns_lease) self.tuners.release(.{ .adapter_index = adapter, .frontend_index = frontend, .owner = .stream });
            hub.* = .{};
            self.mutex.unlock(self.io);
            if (failed) {
                log.warn("adapter{d}/frontend{d} stopped reading {f}: {s}; its viewers were disconnected", .{ adapter, frontend, logging.mhz(frequency_hz), stop_reason });
            } else {
                log.info("adapter{d}/frontend{d} stopped reading {f}: {s}", .{ adapter, frontend, logging.mhz(frequency_hz), stop_reason });
            }
        }
        const packets = self.allocator.alloc(u8, read_batch_bytes) catch return;
        defer self.allocator.free(packets);
        while (true) {
            self.mutex.lockUncancelable(self.io);
            const hub = &self.hubs[hub_index];
            if (!self.keepRunning(hub)) {
                failed = false;
                stop_reason = if (hub.draining)
                    "its tuner was disabled and the last viewer left"
                else if (hub.release_now)
                    "released on request (shutdown, or the frontend was needed elsewhere)"
                else if (!hub.owns_lease)
                    "its warm pin was released and the last viewer left"
                else if (self.linger_ms == 0)
                    "the last viewer left"
                else
                    "no viewers during the linger period";
                hub.stopping = true;
                self.mutex.unlock(self.io);
                return;
            }
            const tune_epoch = hub.tune_epoch;
            const psi_gate_epoch = hub.psi_gate_epoch;
            const dvr = if (hub.source) |*source| source.dvrFile() else null;
            self.mutex.unlock(self.io);
            const handle = dvr orelse {
                stop_reason = "its DVR device was closed";
                return;
            };
            // The DVR is read without the manager lock: only this worker ever
            // closes the handle, and holding the one lock shared by every hub
            // across a syscall serialised all readers and viewers behind it.
            const length = dvb.readMuxBatch(handle, packets) catch {
                stop_reason = "reading the DVR device failed (the tuner may have been unplugged or reset)";
                return;
            };
            if (length == 0) {
                dvb.waitReadable(handle, 50);
                continue;
            }
            const complete = length - (length % packet_bytes);
            if (complete == 0) continue;
            self.observePsi(hub_index, tune_epoch, psi_gate_epoch, packets[0..complete]);
            self.publish(hub_index, packets[0..complete]);
        }
    }

    /// Called with the lock held. A warm hub runs until released; an on-demand
    /// hub runs while it has viewers and then lingers for `linger_ms`.
    fn keepRunning(self: *Manager, hub: *Hub) bool {
        if (hub.release_now) return false;
        if (hub.hasClients()) {
            hub.idle_since_ms = null;
            return true;
        }
        if (hub.draining) return false;
        if (hub.keep_warm) return true;
        // A pinned hub that is no longer warm only drains its viewers; its pin
        // lease is returned by the control plane once it stops.
        if (!hub.owns_lease or self.linger_ms == 0) return false;
        const now = std.Io.Clock.awake.now(self.io).toMilliseconds();
        const since = hub.idle_since_ms orelse {
            hub.idle_since_ms = now;
            return true;
        };
        return now - since < self.linger_ms;
    }

    fn observePsi(self: *Manager, hub_index: u8, tune_epoch: u64, psi_gate_epoch: u64, data: []const u8) void {
        var offset: usize = 0;
        var seen = false;
        while (offset + packet_bytes <= data.len) : (offset += packet_bytes) {
            const packet = data[offset .. offset + packet_bytes];
            if (packet[0] != 0x47) continue;
            const pid = (@as(u16, packet[1] & 0x1f) << 8) | packet[2];
            if (pid == 0x0000) {
                seen = true;
                break;
            }
        }
        if (!seen) return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (hub_index >= max_hubs) return;
        const hub = &self.hubs[hub_index];
        if (!hub.running or hub.tune_epoch != tune_epoch or hub.psi_gate_epoch != psi_gate_epoch) return;
        // Only borrowed warm hubs are controller-gated. A normal stream hub
        // has no pin watchdog and should continue to report ordinary PSI.
        if (hub.borrowed_pin and !hub.rf_ready_for_psi) return;
        hub.psi_ready = true;
        // Pinned warm hubs start and recover behind this gate. Normal stream
        // hubs already accept their initial client immediately.
        if (hub.borrowed_pin and hub.keep_warm) hub.accepting_clients = true;
    }

    /// Record a batch in the hub's history and route it to each client. Each
    /// client receives only the PIDs of its own service: queueing the whole
    /// multiplex for every viewer left a few hundred milliseconds of headroom
    /// before a viewer was cut off as slow, and that shrank with every other
    /// viewer on the same MUX.
    fn publish(self: *Manager, hub_index: u8, data: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const hub = &self.hubs[hub_index];
        if (hub.history_started_ms == null) hub.history_started_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
        hub.appendHistory(data);
        for (&hub.clients) |*client| {
            if (!client.active or !client.receiving or client.closing) continue;
            if (!client.route(data)) client.closing = true;
        }
    }

    fn addClient(self: *Manager, hub: *Hub, hub_index: usize) ?ClientHandle {
        for (&hub.clients, 0..) |*client, index| {
            if (client.active) continue;
            const buffer = self.allocator.alloc(u8, buffer_bytes) catch return null;
            client.* = .{ .active = true, .buffer = buffer };
            return .{ .hub = @intCast(hub_index), .client = @intCast(index), .generation = hub.generation, .adapter_index = hub.adapter_index, .frontend_index = hub.frontend_index };
        }
        return null;
    }

    fn clearClient(self: *Manager, client: *Client) void {
        if (client.buffer) |buffer| self.allocator.free(buffer);
        client.* = .{};
    }

    /// Called with the lock held. Reserves a free hub slot for a MUX that is
    /// about to be opened, so concurrent requests for the same MUX wait for
    /// it instead of tuning a second frontend.
    const Slot = struct { hub: *Hub, index: usize };

    fn reserveSlot(self: *Manager, frequency_hz: u32, bandwidth_hz: u32, delivery_system: u8) ?Slot {
        for (&self.hubs, 0..) |*hub, index| {
            if (hub.running or hub.stopping or hub.starting) continue;
            hub.* = .{ .starting = true, .frequency_hz = frequency_hz, .bandwidth_hz = bandwidth_hz, .delivery_system = delivery_system };
            return .{ .hub = hub, .index = index };
        }
        return null;
    }

    fn releaseSlot(self: *Manager, hub: *Hub) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!hub.running) hub.* = .{};
    }

    /// Called with the lock held, for a hub whose worker never started.
    fn resetHub(self: *Manager, hub: *Hub) void {
        if (hub.source) |*source| source.deinit();
        if (hub.history) |buffer| self.allocator.free(buffer);
        for (&hub.clients) |*client| self.clearClient(client);
        hub.* = .{};
    }

    fn addClientPids(hub: *Hub, client: *Client, pids: []const u16) !void {
        const source = if (hub.source) |*item| item else return error.StreamClosed;
        for (pids) |pid| {
            if (client.hasPid(pid)) continue;
            if (client.pid_count == client.pids.len) return error.TooManyServicePids;
            try source.addPid(pid);
            client.pids[client.pid_count] = pid;
            client.pid_count += 1;
            client.pid_set.set(pid & 0x1fff);
        }
    }

    fn removeUnusedPids(hub: *Hub) void {
        const source = if (hub.source) |*item| item else return;
        var index: usize = 0;
        while (index < source.pid_count) {
            const pid = source.pids[index];
            // PAT is the resident reader's one permanent filter. All other
            // filters belong to one or more active client services.
            if (pid == 0x0000 or hub.usesPid(pid)) {
                index += 1;
            } else {
                source.removePid(pid);
            }
        }
    }

    fn takeGeneration(self: *Manager) u64 {
        const generation = self.next_generation;
        self.next_generation +|= 1;
        if (self.next_generation == 0) self.next_generation = 1;
        return generation;
    }
};

fn getClient(manager: *Manager, handle: ClientHandle) ?*Client {
    if (handle.hub >= max_hubs or handle.client >= max_clients_per_hub) return null;
    const hub = &manager.hubs[handle.hub];
    if (!hub.running or hub.generation != handle.generation) return null;
    const client = &hub.clients[handle.client];
    return if (client.active) client else null;
}

test "a hub whose reader fails releases the ring buffers of live clients" {
    var tuners = tuner.Manager.init(std.testing.io);
    var manager = Manager.init(std.testing.allocator, std.testing.io, &tuners);

    // The state `open`/`openPinned` leave behind, except that the source's
    // DVR handle is gone -- so `read` fails, which is the branch under test.
    manager.hubs[0] = .{
        .running = true,
        .frequency_hz = 482_000_000,
        .bandwidth_hz = 8_000_000,
        .delivery_system = dvb.sys_dvbt,
        .owns_lease = false,
        .source = dvb.MuxSource{ .io = std.testing.io, .adapter_index = 0, .frontend_index = 0 },
    };
    const client = manager.addClient(&manager.hubs[0], 0) orelse return error.TestUnexpectedResult;

    Manager.sourceWorker(&manager, 0);

    // What the HTTP stream worker does on its way out.  It cannot recover the
    // ring by itself: `getClient` refuses a hub that is no longer running.
    manager.leave(client);
    try std.testing.expect(!manager.hubs[0].running);
    manager.deinit();
}

test "a stale client handle cannot clear a reused hub slot" {
    var tuners = tuner.Manager.init(std.testing.io);
    var manager = Manager.init(std.testing.allocator, std.testing.io, &tuners);
    defer manager.deinit();

    manager.hubs[0] = .{ .running = true, .generation = 11, .adapter_index = 0, .frontend_index = 0 };
    const stale = manager.addClient(&manager.hubs[0], 0) orelse return error.TestUnexpectedResult;
    manager.clearClient(&manager.hubs[0].clients[stale.client]);
    manager.hubs[0] = .{ .running = true, .generation = 12, .adapter_index = 1, .frontend_index = 0 };
    const current = manager.addClient(&manager.hubs[0], 0) orelse return error.TestUnexpectedResult;

    manager.leave(stale);
    try std.testing.expect(manager.hubs[0].clients[current.client].active);
    manager.clearClient(&manager.hubs[0].clients[current.client]);
    manager.hubs[0] = .{};
}

test "a new client starts receiving only after its HTTP worker activates" {
    var tuners = tuner.Manager.init(std.testing.io);
    var manager = Manager.init(std.testing.allocator, std.testing.io, &tuners);
    defer manager.deinit();

    manager.hubs[0] = .{ .running = true, .generation = 13, .adapter_index = 0, .frontend_index = 0 };
    const client = manager.addClient(&manager.hubs[0], 0) orelse return error.TestUnexpectedResult;
    var batch: [packet_bytes * 64]u8 = @splat(0x47);

    // `join` happens before the detached HTTP worker can read. A busy source
    // must discard that short handoff window rather than filling the ring.
    manager.hubs[0].clients[client.client].setPids(&.{0x0747});
    manager.publish(0, &batch);
    try std.testing.expectEqual(@as(usize, 0), manager.hubs[0].clients[client.client].used);
    try std.testing.expect(!manager.hubs[0].clients[client.client].closing);
    // Reserving the client must keep a normal, non-warm source alive until
    // its HTTP worker has had a chance to activate it.
    try std.testing.expect(manager.hubs[0].hasClients());

    _ = try manager.activate(client, 1, true);
    manager.publish(0, &batch);
    try std.testing.expectEqual(batch.len, manager.hubs[0].clients[client.client].used);

    manager.clearClient(&manager.hubs[0].clients[client.client]);
    manager.hubs[0] = .{};
}

test "a released warm hub drains without admitting new clients" {
    var tuners = tuner.Manager.init(std.testing.io);
    var manager = Manager.init(std.testing.allocator, std.testing.io, &tuners);
    defer manager.deinit();

    manager.hubs[0] = .{
        .running = true,
        .generation = 7,
        .adapter_index = 0,
        .frontend_index = 0,
        .frequency_hz = 482_000_000,
        .bandwidth_hz = 8_000_000,
        .delivery_system = dvb.sys_dvbt,
        .borrowed_pin = true,
        .keep_warm = true,
        .accepting_clients = true,
    };
    manager.stopWarmPinned(0, 0);
    switch (manager.join(482_000_000, 8_000_000, dvb.sys_dvbt, 0x100)) {
        .draining => {},
        else => return error.TestUnexpectedResult,
    }
    manager.hubs[0] = .{};
}

test "a recovered warm hub waits for a PAT from its new tune epoch" {
    var tuners = tuner.Manager.init(std.testing.io);
    var manager = Manager.init(std.testing.allocator, std.testing.io, &tuners);
    defer manager.deinit();
    defer manager.hubs[0] = .{};

    manager.hubs[0] = .{
        .running = true,
        .generation = 8,
        .adapter_index = 0,
        .frontend_index = 0,
        .frequency_hz = 482_000_000,
        .bandwidth_hz = 8_000_000,
        .delivery_system = dvb.sys_dvbt,
        .borrowed_pin = true,
        .keep_warm = true,
        .accepting_clients = true,
        .tune_epoch = 1,
        .rf_ready_for_psi = true,
        .psi_gate_epoch = 1,
        .psi_ready = true,
    };

    manager.fenceWarmPinned(0, 0, 2);
    try std.testing.expect(!manager.hubs[0].accepting_clients);
    try std.testing.expect(!manager.hubs[0].psi_ready);
    switch (manager.join(482_000_000, 8_000_000, dvb.sys_dvbt, 0x100)) {
        .draining => {},
        else => return error.TestUnexpectedResult,
    }

    // A delayed maintenance pass must not roll the reader back to the old
    // epoch and accidentally accept a packet captured before recovery.
    manager.fenceWarmPinned(0, 0, 1);
    try std.testing.expectEqual(@as(u64, 2), manager.hubs[0].tune_epoch);

    var pat: [packet_bytes]u8 = @splat(0xff);
    pat[0] = 0x47;
    pat[1] = 0x00;
    pat[2] = 0x00;
    const recovery_gate = manager.hubs[0].psi_gate_epoch;
    // A PAT read while RF recovery is still in progress must not reopen the
    // MUX, even though its tune epoch is already current.
    manager.observePsi(0, 2, recovery_gate, &pat);
    try std.testing.expect(!manager.hubs[0].accepting_clients);
    try std.testing.expect(!manager.hubs[0].psi_ready);

    // Only the controller's post-recovery warm observation opens the PSI
    // gate. It deliberately clears readiness again while doing so.
    try manager.warmPinned(0, 0, 482_000_000, 8_000_000, dvb.sys_dvbt, 2);
    const ready_gate = manager.hubs[0].psi_gate_epoch;
    try std.testing.expect(ready_gate != recovery_gate);
    try std.testing.expect(!manager.hubs[0].accepting_clients);
    try std.testing.expect(!manager.hubs[0].psi_ready);

    // A queued packet captured in the recovery gate remains invalid after the
    // controller observes RF warm.
    manager.observePsi(0, 2, recovery_gate, &pat);
    try std.testing.expect(!manager.hubs[0].accepting_clients);
    try std.testing.expect(!manager.hubs[0].psi_ready);

    manager.observePsi(0, 2, ready_gate, &pat);
    try std.testing.expect(manager.hubs[0].accepting_clients);
    try std.testing.expect(manager.hubs[0].psi_ready);
}

test "a closing client no longer keeps a hub alive" {
    var hub = Hub{};
    hub.clients[0].active = true;
    hub.clients[0].closing = true;
    try std.testing.expect(!hub.hasClients());
}

fn testPacket(pid: u16, pusi: bool, cc: u4) [packet_bytes]u8 {
    var packet: [packet_bytes]u8 = @splat(0xff);
    packet[0] = 0x47;
    packet[1] = (if (pusi) @as(u8, 0x40) else 0) | @as(u8, @truncate(pid >> 8));
    packet[2] = @truncate(pid);
    packet[3] = 0x10 | @as(u8, cc);
    return packet;
}

fn testPmt(pmt_pid: u16, video_pid: u16, audio_pid: u16) [packet_bytes]u8 {
    var packet = testPacket(pmt_pid, true, 0);
    packet[4] = 0; // pointer field
    var section = [_]u8{
        0x02,                                      0xb0,                 0x17,                                      0x00,                 0x01, 0xc1,                                      0x00,                 0x00,
        0xe0 | @as(u8, @truncate(video_pid >> 8)), @truncate(video_pid), 0xf0,                                      0x00,                 0x1b, 0xe0 | @as(u8, @truncate(video_pid >> 8)), @truncate(video_pid), 0xf0,
        0x00,                                      0x11,                 0xe0 | @as(u8, @truncate(audio_pid >> 8)), @truncate(audio_pid), 0xf0, 0x00,                                      0x00,                 0x00,
        0x00,                                      0x00,
    };
    std.mem.writeInt(u32, section[section.len - 4 ..][0..4], ts.crc32(section[0 .. section.len - 4]), .big);
    @memcpy(packet[5 .. 5 + section.len], &section);
    return packet;
}

/// A video packet that starts a PES carrying an H.264 SPS, with the
/// random_access_indicator set as DVB requires.
fn testKeyFrame(pid: u16, cc: u4) [packet_bytes]u8 {
    var packet = testPacket(pid, true, cc);
    packet[3] = 0x30 | @as(u8, cc); // adaptation + payload
    packet[4] = 1;
    packet[5] = 0x40; // random_access_indicator
    const pes = [_]u8{ 0, 0, 1, 0xe0, 0, 0, 0x80, 0x00, 0x00, 0, 0, 0, 1, 0x67 };
    @memcpy(packet[6 .. 6 + pes.len], &pes);
    return packet;
}

fn testHub(manager: *Manager) !void {
    manager.hubs[0] = .{ .running = true, .generation = 21, .frequency_hz = 530_000_000, .bandwidth_hz = 8_000_000, .delivery_system = dvb.sys_dvbt2 };
    manager.hubs[0].history = try std.testing.allocator.alloc(u8, default_history_bytes);
}

fn testHubDone(manager: *Manager) void {
    for (&manager.hubs[0].clients) |*client| manager.clearClient(client);
    if (manager.hubs[0].history) |history| std.testing.allocator.free(history);
    manager.hubs[0] = .{};
}

test "each client receives only its own service's packets" {
    var tuners = tuner.Manager.init(std.testing.io);
    var manager = Manager.init(std.testing.allocator, std.testing.io, &tuners);
    defer manager.deinit();
    try testHub(&manager);
    defer testHubDone(&manager);

    const first = manager.addClient(&manager.hubs[0], 0) orelse return error.TestUnexpectedResult;
    const second = manager.addClient(&manager.hubs[0], 0) orelse return error.TestUnexpectedResult;
    manager.hubs[0].clients[first.client].setPids(&.{ 0x0000, 0x0100, 0x0101 });
    manager.hubs[0].clients[second.client].setPids(&.{ 0x0000, 0x0200, 0x0201 });
    manager.hubs[0].clients[first.client].receiving = true;
    manager.hubs[0].clients[second.client].receiving = true;

    var batch: [packet_bytes * 5]u8 = undefined;
    const pids = [_]u16{ 0x0000, 0x0101, 0x0201, 0x0300, 0x0101 };
    for (pids, 0..) |pid, index| batch[index * packet_bytes ..][0..packet_bytes].* = testPacket(pid, false, 0);
    manager.publish(0, &batch);

    try std.testing.expectEqual(@as(usize, 3 * packet_bytes), manager.hubs[0].clients[first.client].used);
    try std.testing.expectEqual(@as(usize, 2 * packet_bytes), manager.hubs[0].clients[second.client].used);
    // Everything, routed or not, is kept for a later fast start.
    try std.testing.expectEqual(@as(usize, 5 * packet_bytes), manager.hubs[0].history_used);
}

test "a client joining a running MUX starts at the oldest key frame that fits" {
    var tuners = tuner.Manager.init(std.testing.io);
    var manager = Manager.init(std.testing.allocator, std.testing.io, &tuners);
    defer manager.deinit();
    try testHub(&manager);
    defer testHubDone(&manager);

    // History: PAT, PMT, video from mid-GOP (no parameter sets yet), the
    // older key frame, ordinary video, the newest key frame, then audio,
    // another service, and more video.
    var batch: [packet_bytes * 9]u8 = undefined;
    const packets = [_][packet_bytes]u8{
        testPacket(0x0000, true, 0),
        testPmt(0x0100, 0x0101, 0x0102),
        testPacket(0x0101, false, 15),
        testKeyFrame(0x0101, 0),
        testPacket(0x0101, false, 1),
        testKeyFrame(0x0101, 2),
        testPacket(0x0102, true, 0),
        testPacket(0x0300, false, 0),
        testPacket(0x0101, false, 3),
    };
    for (packets, 0..) |packet, index| batch[index * packet_bytes ..][0..packet_bytes].* = packet;
    manager.publish(0, &batch);

    // What `join` leaves behind; it also registers the PIDs with the source,
    // which this test hub does not have.
    const client = manager.addClient(&manager.hubs[0], 0) orelse return error.TestUnexpectedResult;
    manager.hubs[0].clients[client.client].pmt_pid = 0x0100;
    manager.hubs[0].clients[client.client].setPids(&.{ 0x0000, 0x0100 });
    const started = (try manager.activate(client, 1, true)).?;
    try std.testing.expect(started.from_key_frame);

    var output: [packet_bytes * 16]u8 = undefined;
    const length = try manager.read(client, &output);
    // PAT, PMT, then everything of the service from the older key frame: not
    // the mid-GOP packet before it, not the other service.
    try std.testing.expectEqual(@as(usize, 7 * packet_bytes), length);
    const expected_pids = [_]u16{ 0x0000, 0x0100, 0x0101, 0x0101, 0x0101, 0x0102, 0x0101 };
    for (expected_pids, 0..) |pid, index| try std.testing.expectEqual(pid, ts.packetPid(output[index * packet_bytes ..]));
    try std.testing.expectEqual(@as(u8, 0x30), output[2 * packet_bytes + 3]); // older key frame, CC 0
}

test "a fresh hub holds a client back until it has seen enough of the multiplex" {
    var tuners = tuner.Manager.init(std.testing.io);
    var manager = Manager.init(std.testing.allocator, std.testing.io, &tuners);
    defer manager.deinit();
    try testHub(&manager);
    defer testHubDone(&manager);

    // The PMT lists video 0x101 and audio 0x102, but the audio is off air.
    var batch: [packet_bytes * 3]u8 = undefined;
    const packets = [_][packet_bytes]u8{ testPacket(0x0000, true, 0), testPmt(0x0100, 0x0101, 0x0102), testKeyFrame(0x0101, 0) };
    for (packets, 0..) |packet, index| batch[index * packet_bytes ..][0..packet_bytes].* = packet;
    manager.publish(0, &batch);
    const client = manager.addClient(&manager.hubs[0], 0) orelse return error.TestUnexpectedResult;
    manager.hubs[0].clients[client.client].pmt_pid = 0x0100;
    manager.hubs[0].clients[client.client].setPids(&.{ 0x0000, 0x0100 });

    // Just tuned: not enough history to call any PID silent.
    try std.testing.expect((try manager.activate(client, 1, false)) == null);
    try std.testing.expect(!manager.hubs[0].clients[client.client].receiving);

    manager.hubs[0].history_started_ms = std.Io.Clock.awake.now(std.testing.io).toMilliseconds() - min_history_ms;
    const started = (try manager.activate(client, 1, false)).?;
    try std.testing.expectEqualSlices(u16, &.{0x0102}, started.silent());
    try std.testing.expect(!manager.hubs[0].clients[client.client].pid_set.isSet(0x0102));
    try std.testing.expect(manager.hubs[0].clients[client.client].pid_set.isSet(0x0101));
}

test "a second request for a MUX that is still tuning waits instead of tuning again" {
    var tuners = tuner.Manager.init(std.testing.io);
    var manager = Manager.init(std.testing.allocator, std.testing.io, &tuners);
    defer manager.deinit();
    manager.mutex.lockUncancelable(manager.io);
    _ = manager.reserveSlot(482_000_000, 8_000_000, dvb.sys_dvbt) orelse return error.TestUnexpectedResult;
    manager.mutex.unlock(manager.io);
    switch (manager.join(482_000_000, 8_000_000, dvb.sys_dvbt, 0x100)) {
        .starting => {},
        else => return error.TestUnexpectedResult,
    }
    manager.releaseSlot(&manager.hubs[0]);
    try std.testing.expect(!manager.hubs[0].starting);
}

test "an on-demand hub lingers after its last viewer, until reclaimed" {
    var tuners = tuner.Manager.init(std.testing.io);
    var manager = Manager.init(std.testing.allocator, std.testing.io, &tuners);
    defer manager.deinit();
    manager.hubs[0] = .{ .running = true, .owns_lease = true };
    defer manager.hubs[0] = .{};
    try std.testing.expect(manager.keepRunning(&manager.hubs[0]));
    try std.testing.expect(manager.hubs[0].idle_since_ms != null);
    try std.testing.expect(manager.snapshotFor(0, 0).lingering);
    manager.hubs[0].release_now = true;
    try std.testing.expect(!manager.keepRunning(&manager.hubs[0]));

    // A pinned hub that is no longer warm does not linger: its pin lease is
    // waiting on it.
    manager.hubs[0] = .{ .running = true, .borrowed_pin = true };
    try std.testing.expect(!manager.keepRunning(&manager.hubs[0]));
}

test "the multiplex idle longest is taken back first, and only from a tuner that will do" {
    var tuners = tuner.Manager.init(std.testing.io);
    var adapters: [3]dvb.Adapter = undefined;
    for (&adapters, 0..) |*adapter, index| {
        adapter.* = .{ .index = @intCast(index), .frontend_count = 1 };
        adapter.frontends[0] = .{ .has_demux = true, .has_dvr = true, .delivery_system_count = 1 };
        // Adapter 0 cannot receive HD.
        adapter.frontends[0].delivery_systems[0] = if (index == 0) dvb.sys_dvbt else dvb.sys_dvbt2;
    }
    tuners.reconcile(&adapters);
    var manager = Manager.init(std.testing.allocator, std.testing.io, &tuners);
    defer manager.deinit();
    defer manager.hubs = @splat(.{});
    for (0..3) |index| {
        try std.testing.expect(tuners.acquireStream(@intCast(index), 0));
        manager.hubs[index] = .{ .running = true, .generation = index + 1, .owns_lease = true, .adapter_index = @intCast(index), .idle_since_ms = @intCast(index * 100) };
    }
    // Stand in for the readers, which end a hub and its lease together.
    const Readers = struct {
        fn run(hubs: *Manager, stop: *std.atomic.Value(bool)) void {
            while (!stop.load(.acquire)) {
                hubs.mutex.lockUncancelable(hubs.io);
                for (&hubs.hubs) |*hub| if (hub.running and hub.release_now) {
                    hubs.tuners.release(.{ .adapter_index = hub.adapter_index, .frontend_index = 0, .owner = .stream });
                    hub.* = .{};
                };
                hubs.mutex.unlock(hubs.io);
                std.Io.sleep(hubs.io, std.Io.Duration.fromMilliseconds(1), .awake) catch return;
            }
        }
    };
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, Readers.run, .{ &manager, &stop });
    defer {
        stop.store(true, .release);
        thread.join();
    }
    var tried = tuner.Manager.Tried.initEmpty();
    try std.testing.expect(manager.reclaimLingering(dvb.sys_dvbt2, &tried));
    try std.testing.expect(!tuners.isOwned(1, 0) and tuners.isOwned(2, 0) and tuners.isOwned(0, 0));
    // A frontend that has already failed this request is left alone.
    tried.set(tuner.Manager.triedIndex(.{ .adapter_index = 2, .frontend_index = 0, .owner = .stream }));
    try std.testing.expect(!manager.reclaimLingering(dvb.sys_dvbt2, &tried));
    try std.testing.expect(manager.reclaimLingering(dvb.sys_dvbt2, &.initEmpty()));
    try std.testing.expect(!manager.reclaimLingering(dvb.sys_dvbt2, &.initEmpty()));
    // A scan can use any of them.
    try std.testing.expect(manager.reclaimLingering(null, &.initEmpty()));
    try std.testing.expect(!tuners.isOwned(0, 0));
}

test "a disabled tuner's hub keeps its viewers, takes no more, then ends" {
    var tuners = tuner.Manager.init(std.testing.io);
    var manager = Manager.init(std.testing.allocator, std.testing.io, &tuners);
    defer manager.deinit();
    defer manager.hubs[0] = .{};
    manager.hubs[0] = .{ .running = true, .generation = 1, .frequency_hz = 482_000_000, .bandwidth_hz = 8_000_000, .delivery_system = dvb.sys_dvbt, .borrowed_pin = true, .keep_warm = true };
    const client = manager.addClient(&manager.hubs[0], 0) orelse return error.TestUnexpectedResult;
    manager.setDraining(0, 0, true);
    try std.testing.expect(manager.keepRunning(&manager.hubs[0]));
    switch (manager.join(482_000_000, 8_000_000, dvb.sys_dvbt, 0x100)) {
        .draining => {},
        else => return error.TestUnexpectedResult,
    }
    manager.clearClient(&manager.hubs[0].clients[client.client]);
    try std.testing.expect(!manager.keepRunning(&manager.hubs[0]));
    // Enabled again before it ended.
    manager.setDraining(0, 0, false);
    try std.testing.expect(manager.keepRunning(&manager.hubs[0]));
}
