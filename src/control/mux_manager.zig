const std = @import("std");
const thread_name = @import("../thread_name.zig");

const log = std.log.scoped(.mux);
const logging = @import("../log.zig");
const dvb = @import("../dvb.zig");
const mux_stream = @import("mux_stream.zig");
const tuner = @import("tuner_manager.zig");

/// The control plane's one authoritative owner of tuner/MUX intent.
///
/// `tuner.Manager` remains deliberately small: it atomically owns physical
/// frontend leases and topology. `mux_stream.Manager` remains the data plane:
/// it reads and fans out packets. This type is the only layer allowed to turn
/// a pin, scan, or service request into those lower-level operations. Keeping
/// that decision here prevents HTTP routes from accidentally becoming a second
/// allocator.
pub const Manager = struct {
    pub const JobLease = tuner.Manager.Lease;
    pub const FrontendId = struct {
        adapter_index: u8,
        frontend_index: u8,
    };

    /// `warm` has a deliberately strict meaning: the frontend is RF locked,
    /// a resident MUX reader exists, and that reader has observed PSI. A pin
    /// that merely remembers a desired MUX is instead `warming`, `recovering`,
    /// or `failed`.
    pub const State = enum {
        idle,
        warming,
        warm,
        serving,
        /// An on-demand MUX with no viewers left, kept tuned briefly so a
        /// client reopening it starts instantly. Reclaimed when needed.
        lingering,
        scanning,
        recovering,
        releasing,
        /// Switched off by the operator and no longer in use.
        disabled,
        failed,
        unavailable,
    };

    pub const Pin = struct {
        /// The physical tuner it belongs to; empty ties it to its number.
        tuner_key: []const u8 = "",
        multiplex_id: []const u8,
        multiplex_name: []const u8,
        frequency_hz: u32,
        bandwidth_hz: u32,
        delivery_system: []const u8,
        target: ?dvb.ScanTarget,
    };

    pub const PinResult = struct {
        rf_locked: bool,
    };

    /// A fixed-size projection means routes can take one coherent snapshot
    /// without allocating while background workers change their own state.
    pub const FrontendSnapshot = struct {
        adapter_index: u8,
        frontend_index: u8,
        present: bool,
        scan_eligible: bool,
        /// Another program has the device open, so DVBZig cannot use it.
        in_use_elsewhere: bool,
        mode: dvb.TunerMode,
        systems: dvb.TunerSystems = .all,
        /// The state of a reserved tuner's hold on its stream output.
        hold: dvb.dvr.Hold = .none,
        state: State,
        desired_pin: bool,
        release_requested: bool,
        holding_frontend: bool,
        rf_locked: bool,
        psi_ready: bool,
        client_count: u8,
        multiplex_id: [96]u8 = @splat(0),
        multiplex_id_len: u8 = 0,
        multiplex_name: [96]u8 = @splat(0),
        multiplex_name_len: u8 = 0,
        frequency_hz: u32 = 0,
        bandwidth_hz: u32 = 0,
        delivery_system: [8]u8 = @splat(0),
        delivery_system_len: u8 = 0,
        last_error: [96]u8 = @splat(0),
        last_error_len: u8 = 0,

        pub fn multiplexId(self: *const FrontendSnapshot) []const u8 {
            return self.multiplex_id[0..self.multiplex_id_len];
        }

        pub fn multiplexName(self: *const FrontendSnapshot) []const u8 {
            return self.multiplex_name[0..self.multiplex_name_len];
        }

        pub fn deliverySystem(self: *const FrontendSnapshot) []const u8 {
            return self.delivery_system[0..self.delivery_system_len];
        }

        pub fn errorMessage(self: *const FrontendSnapshot) []const u8 {
            return self.last_error[0..self.last_error_len];
        }
    };

    const Intent = struct {
        tuner_key: dvb.Text = .{},
        desired: bool = false,
        release_requested: bool = false,
        multiplex_id: [96]u8 = @splat(0),
        multiplex_id_len: u8 = 0,
        multiplex_name: [96]u8 = @splat(0),
        multiplex_name_len: u8 = 0,
        frequency_hz: u32 = 0,
        bandwidth_hz: u32 = 0,
        delivery_system: [8]u8 = @splat(0),
        delivery_system_len: u8 = 0,
        target: ?dvb.ScanTarget = null,
        last_error: [96]u8 = @splat(0),
        last_error_len: u8 = 0,
    };

    io: std.Io,
    tuners: *tuner.Manager,
    warm_keepers: dvb.PinnedMuxManager,
    mutex: std.Io.Mutex = .init,
    // Serialises control actions that cross intent state, tuner leases, pin
    // watchdogs, and hub state. The individual managers still own their own
    // locks; this prevents a release from racing a new warm-reader action.
    operation_mutex: std.Io.Mutex = .init,
    intents: [dvb.max_adapters][dvb.max_frontends]Intent = @splat(@splat(.{})),
    /// Pins whose tuner is missing while another has taken its number.
    parked: [32]?Intent = @splat(null),
    revision_counter: u64 = 0,
    /// Extra tuners a guide job holds and would give up, and how many of them
    /// viewers are waiting for.
    yieldable: std.atomic.Value(u32) = .init(0),
    yield_wanted: std.atomic.Value(u32) = .init(0),
    maintenance_running: bool = false,
    maintenance_worker: ?std.Thread = null,
    /// Set once the data plane has a stable address, so job leases can
    /// reclaim a lingering on-demand MUX instead of reporting no tuner.
    hubs: ?*mux_stream.Manager = null,

    pub fn init(io: std.Io, tuners: *tuner.Manager) Manager {
        return .{ .io = io, .tuners = tuners, .warm_keepers = dvb.PinnedMuxManager.init(io) };
    }

    pub fn deinit(self: *Manager) void {
        self.stopMaintenance();
        self.warm_keepers.deinit();
    }

    /// Start the daemon-owned reconciliation loop once both the control plane
    /// and data plane have stable addresses. It makes warm readiness and safe
    /// post-unpin cleanup independent of HTTP/UI polling.
    pub fn startMaintenance(self: *Manager, hubs: *mux_stream.Manager) !void {
        self.mutex.lockUncancelable(self.io);
        if (self.maintenance_running) {
            self.mutex.unlock(self.io);
            return;
        }
        self.maintenance_running = true;
        self.hubs = hubs;
        const worker = std.Thread.spawn(.{}, maintenanceWorker, .{ self, hubs }) catch |err| {
            self.maintenance_running = false;
            self.mutex.unlock(self.io);
            return err;
        };
        self.maintenance_worker = worker;
        self.mutex.unlock(self.io);
    }

    /// This must run before `hubs.deinit`, because the maintenance worker uses
    /// the hub snapshot to decide when a released pin is safe to return.
    pub fn stopMaintenance(self: *Manager) void {
        self.mutex.lockUncancelable(self.io);
        self.maintenance_running = false;
        const worker = self.maintenance_worker;
        self.maintenance_worker = null;
        self.mutex.unlock(self.io);
        if (worker) |thread| thread.join();
    }

    pub fn revision(self: *Manager) u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.revision_counter;
    }

    /// Store a durable warm-MUX intent and start holding that exact frontend.
    /// Updating a different live pin is rejected deliberately: an operator
    /// must stop keeping it warm first, rather than silently disrupting any
    /// viewers currently sharing that MUX.
    pub fn setWarmPin(self: *Manager, id: FrontendId, pin: Pin) !PinResult {
        if (!valid(id) or pin.target == null) return error.InvalidWarmPin;
        if (pin.multiplex_id.len == 0 or pin.multiplex_id.len > 96 or pin.multiplex_name.len > 96 or pin.delivery_system.len > 8) return error.InvalidWarmPin;
        self.operation_mutex.lockUncancelable(self.io);
        defer self.operation_mutex.unlock(self.io);
        if (self.hasDesiredIntent(id) or self.warm_keepers.snapshot(id.adapter_index, id.frontend_index).holding_frontend) {
            return error.FrontendAlreadyPinned;
        }
        const lease = self.tuners.acquirePin(id.adapter_index, id.frontend_index) orelse return error.FrontendBusy;
        errdefer self.tuners.release(lease);

        self.rememberIntent(id, pin, true);
        // Tuning continues on the keeper's own thread; the snapshot reports
        // `warming` until RF lock and PSI are both confirmed.
        self.warm_keepers.pin(id.adapter_index, id.frontend_index, pin.target.?) catch |err| {
            self.forgetIntent(id);
            return err;
        };
        return .{ .rf_locked = false };
    }

    /// Startup restores intent even when a current transmitter plan cannot
    /// reconstruct its full tune properties. An unresolved pin remains visible
    /// as failed rather than being silently deleted from the operator's setup.
    pub fn restoreWarmPin(self: *Manager, id: FrontendId, pin: Pin) void {
        if (!valid(id)) return;
        // Pins are restored in stored order, which may no longer be where the
        // tuners are, so each goes to its tuner rather than its old number.
        if (pin.tuner_key.len > 0) {
            if (self.tuners.locate(pin.tuner_key)) |place| {
                self.restoreAt(.{ .adapter_index = place.adapter_index, .frontend_index = place.frontend_index }, pin);
                return;
            }
            if (self.tuners.snapshot(id.adapter_index, id.frontend_index).present or self.hasDesiredIntent(id)) {
                self.park(pin);
                return;
            }
        }
        self.restoreAt(id, pin);
    }

    /// Hold a pin until its tuner is plugged in.
    fn park(self: *Manager, pin: Pin) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (&self.parked) |*item| if (item.* == null) {
            item.* = intentFor(pin, true);
            return;
        };
    }

    fn restoreAt(self: *Manager, id: FrontendId, pin: Pin) void {
        self.rememberIntent(id, pin, true);
        if (self.tuners.snapshot(id.adapter_index, id.frontend_index).mode == .disabled) return;
        if (pin.target == null) {
            self.setError(id, "MUX is outside the selected transmitter plan");
            return;
        }
        self.startDesiredPin(id) catch |err| {
            self.setError(id, @errorName(err));
        };
    }

    /// Remove the warm reservation without interrupting a serving MUX. The
    /// pin lease stays held until its reader drains; only then does reconcile
    /// close the warm-pin watchdog and return the frontend to the idle pool.
    pub fn clearWarmPin(self: *Manager, hubs: *mux_stream.Manager, id: FrontendId) void {
        if (!valid(id)) return;
        self.operation_mutex.lockUncancelable(self.io);
        defer self.operation_mutex.unlock(self.io);
        self.mutex.lockUncancelable(self.io);
        const intent = &self.intents[id.adapter_index][id.frontend_index];
        intent.desired = false;
        intent.release_requested = true;
        self.revision_counter +|= 1;
        self.mutex.unlock(self.io);
        hubs.stopWarmPinned(id.adapter_index, id.frontend_index);
        // A no-client warm hub exits shortly after its reader notices the
        // keep-warm flag. Retain the pin until that happens so another action
        // cannot retune the frontend in the narrow shutdown window.
        if (!hubs.snapshotFor(id.adapter_index, id.frontend_index).running) {
            self.warm_keepers.release(id.adapter_index, id.frontend_index);
        }
    }

    /// Scan and guide jobs have no special path around warm pins; they can
    /// only claim a genuinely idle frontend through this authority.
    pub fn acquireScan(self: *Manager) ?tuner.Manager.Lease {
        return self.acquireScanExcept(&tuner.Manager.Tried.initEmpty());
    }

    /// The same, for a job that has already been refused by some tuners. See
    /// `tuner.Manager.acquireScanExcept` for the order.
    pub fn acquireScanExcept(self: *Manager, tried: *const tuner.Manager.Tried) ?tuner.Manager.Lease {
        if (self.tuners.acquireScanExcept(tried)) |lease| return lease;
        // A MUX kept tuned only because someone watched it recently must not
        // block a scan or a guide grab.
        const hubs = self.hubs orelse return null;
        for (0..mux_stream.max_hubs) |_| {
            if (!hubs.reclaimLingering(null, tried)) return null;
            if (self.tuners.acquireScanExcept(tried)) |lease| return lease;
        }
        return null;
    }

    /// Claim a tuner that is idle right now, without taking one back from a
    /// lingering MUX. For the extra tuners of a job that already has one.
    pub fn acquireIdle(self: *Manager, tried: *const tuner.Manager.Tried) ?tuner.Manager.Lease {
        return self.tuners.acquireScanExcept(tried);
    }

    /// The job holding an extra tuner polls this and, on true, lets one go.
    pub fn takeYieldRequest(self: *Manager) bool {
        var wanted = self.yield_wanted.load(.monotonic);
        while (wanted > 0) wanted = self.yield_wanted.cmpxchgWeak(wanted, wanted - 1, .monotonic, .monotonic) orelse return true;
        return false;
    }

    /// Call as a job takes (+) or lets go of (-) an extra tuner that a viewer
    /// may have instead.
    pub fn countYieldable(self: *Manager, change: enum { taken, released }) void {
        switch (change) {
            .taken => _ = self.yieldable.fetchAdd(1, .monotonic),
            // Nothing left to ask for once the last is gone.
            .released => if (self.yieldable.fetchSub(1, .monotonic) == 1) self.yield_wanted.store(0, .monotonic),
        }
    }

    fn requestYield(self: *Manager) bool {
        if (self.yieldable.load(.monotonic) <= self.yield_wanted.load(.monotonic)) return false;
        _ = self.yield_wanted.fetchAdd(1, .monotonic);
        return true;
    }

    /// Call when opening a leased frontend failed. A lease rules out every
    /// path in this process, so "busy" means another program has the device.
    pub fn noteOpenFailure(self: *Manager, adapter_index: u8, frontend_index: u8, err: anyerror) void {
        if (err != error.DeviceBusy) return;
        if (self.tuners.noteInUseElsewhere(adapter_index, frontend_index)) {
            log.warn("adapter{d}/frontend{d} is in use by another program on this machine (tvheadend, for example); stop it or keep it off that tuner", .{ adapter_index, frontend_index });
        }
    }

    pub fn release(self: *Manager, lease: tuner.Manager.Lease) void {
        self.tuners.release(lease);
    }

    /// Join an existing MUX before claiming an idle frontend. A warm-pinned
    /// reader is therefore the first path tried for a service on that MUX and
    /// avoids any frontend retune. A pinned frontend without a PSI-ready
    /// resident reader is deliberately not used as a demand-start fallback:
    /// that would bypass the warm/recovery admission fence.
    ///
    /// Requests for a MUX that another request is still tuning wait for that
    /// tune rather than claiming a second frontend for the same frequency.
    /// Tuning itself happens outside the control-plane lock, so a slow DVB-T2
    /// lock never delays a viewer joining an already running MUX.
    pub fn attachService(self: *Manager, hubs: *mux_stream.Manager, target: dvb.ScanTarget, pmt_pid: u16) !mux_stream.ClientHandle {
        self.reconcile(hubs);
        const started_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
        var tried: std.StaticBitSet(dvb.max_adapters * dvb.max_frontends) = .initEmpty();
        var reclaimed: u32 = 0;
        if (!self.tuners.anyCanReceive(target.delivery_system) and !hubs.isServing(target.frequency_hz, target.delivery_system)) {
            log.warn("no enabled tuner can receive {s}, needed for {f}", .{ dvb.deliverySystemName(target.delivery_system), logging.mhz(target.frequency_hz) });
            return error.TuneFailed;
        }
        var yield_deadline_ms: ?i64 = null;
        var last_error: ?anyerror = null;
        while (true) {
            switch (self.claimForService(hubs, target, pmt_pid, &tried)) {
                .joined => |client| {
                    log.debug("joined the multiplex already tuned to {f} on adapter{d}", .{ logging.mhz(target.frequency_hz), client.adapter_index });
                    return client;
                },
                .wait => {
                    if (std.Io.Clock.awake.now(self.io).toMilliseconds() - started_ms > attach_wait_ms) return error.NoAvailableFrontend;
                    std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(20), .awake) catch return error.NoAvailableFrontend;
                },
                .claimed => |id| {
                    tried.set(@as(usize, id.adapter_index) * dvb.max_frontends + id.frontend_index);
                    if (hubs.open(id.adapter_index, id.frontend_index, target, pmt_pid)) |client| {
                        return client;
                    } else |err| {
                        self.tuners.release(.{ .adapter_index = id.adapter_index, .frontend_index = id.frontend_index, .owner = .stream });
                        log.warn("adapter{d}/frontend{d} could not serve {f}: {s}; another free frontend is tried if there is one", .{ id.adapter_index, id.frontend_index, logging.mhz(target.frequency_hz), @errorName(err) });
                        self.noteOpenFailure(id.adapter_index, id.frontend_index, err);
                        last_error = err;
                    }
                },
                .none => {
                    if (reclaimed < mux_stream.max_hubs and hubs.reclaimLingering(target.delivery_system, &tried)) {
                        log.info("every frontend was busy; released a lingering multiplex with no viewers to serve {f}", .{logging.mhz(target.frequency_hz)});
                        reclaimed += 1;
                        continue;
                    }
                    const now_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
                    if (yield_deadline_ms == null and self.requestYield()) {
                        log.info("every frontend was busy; asked the guide refresh for one to serve {f}", .{logging.mhz(target.frequency_hz)});
                        yield_deadline_ms = now_ms + yield_wait_ms;
                    }
                    if (yield_deadline_ms) |deadline| if (now_ms < deadline) {
                        std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(20), .awake) catch return error.NoAvailableFrontend;
                        continue;
                    };
                    if (last_error) |err| {
                        if (err == error.NoSignalLock) return error.TuneFailed;
                    }
                    return error.NoAvailableFrontend;
                },
            }
        }
    }

    const attach_wait_ms = 6000;
    /// A guide job notices within its 100 ms poll, then stores what it has
    /// and closes the frontend.
    const yield_wait_ms = 4000;

    const Claim = union(enum) {
        joined: mux_stream.ClientHandle,
        wait,
        claimed: FrontendId,
        none,
    };

    fn claimForService(self: *Manager, hubs: *mux_stream.Manager, target: dvb.ScanTarget, pmt_pid: u16, tried: *const std.StaticBitSet(dvb.max_adapters * dvb.max_frontends)) Claim {
        // Establish a single ordering point with pin/unpin actions. In
        // particular, once `clearWarmPin` has begun, no request can slip into
        // a formerly warm hub between the intent change and its drain-only
        // barrier. If a service claim gets here first it is, correctly, an
        // existing client for the subsequent drain.
        self.operation_mutex.lockUncancelable(self.io);
        defer self.operation_mutex.unlock(self.io);
        switch (hubs.join(target.frequency_hz, target.bandwidth_hz, target.delivery_system, pmt_pid)) {
            .joined => |client| return .{ .joined = client },
            .starting => return .wait,
            .none => {},
            // A released, recovering, or PSI-not-yet-ready warm hub is
            // intentionally drain-only. A saturated hub also remains one
            // reader; use a truly idle frontend rather than bypassing either
            // gate by opening another reader on the pinned frontend.
            .draining, .saturated => {},
        }
        var candidates: [dvb.max_adapters * dvb.max_frontends]tuner.Manager.StreamFrontend = undefined;
        const candidate_count = self.tuners.streamFrontends(target.delivery_system, &candidates);
        for (candidates[0..candidate_count]) |frontend| {
            if (tried.isSet(@as(usize, frontend.adapter_index) * dvb.max_frontends + frontend.frontend_index)) continue;
            if (!self.tuners.acquireStream(frontend.adapter_index, frontend.frontend_index)) continue;
            return .{ .claimed = .{ .adapter_index = frontend.adapter_index, .frontend_index = frontend.frontend_index } };
        }
        return .none;
    }

    /// Synchronise asynchronous pin workers with logical ownership, revive
    /// retained pins after a reconnect, and retain a resident MUX reader once
    /// the RF watchdog has regained lock.
    pub fn reconcile(self: *Manager, hubs: *mux_stream.Manager) void {
        self.relocateIntents();
        var adapter_index: u8 = 0;
        while (adapter_index < dvb.max_adapters) : (adapter_index += 1) {
            var frontend_index: u8 = 0;
            while (frontend_index < dvb.max_frontends) : (frontend_index += 1) {
                const id = FrontendId{ .adapter_index = adapter_index, .frontend_index = frontend_index };
                const keeper = self.warm_keepers.snapshot(adapter_index, frontend_index);
                const frontend = self.tuners.snapshot(adapter_index, frontend_index);
                if (!keeper.holding_frontend and frontend.owner == .pin) {
                    self.tuners.releasePinIfStopped(adapter_index, frontend_index, false);
                }

                const intent = self.intentCopy(id);
                const disabled = frontend.present and frontend.mode == .disabled;
                hubs.setDraining(adapter_index, frontend_index, disabled);
                // A disabled tuner keeps its pin but not its hardware: once
                // its viewers have gone the watchdog lets go of the frontend.
                // A watchdog left holding an unplugged device would block the
                // pin from starting again when it returns.
                if (keeper.holding_frontend and (!frontend.present or (disabled and !hubs.snapshotFor(adapter_index, frontend_index).running))) {
                    self.warm_keepers.release(adapter_index, frontend_index);
                    continue;
                }
                if (disabled and !intent.release_requested) continue;
                if (intent.desired and !keeper.holding_frontend and frontend.owner == .idle and frontend.present) {
                    self.startDesiredPin(id) catch |err| self.setError(id, @errorName(err));
                    continue;
                }
                if (intent.desired and keeper.state == .warm and keeper.target != null) {
                    self.ensureWarmReader(hubs, id);
                } else if (intent.desired and keeper.holding_frontend) {
                    // Keep the old reader alive for existing viewers, but make
                    // it drain-only and invalidate PSI as soon as RF is no
                    // longer warm. The tune epoch catches a loss/relock that
                    // finishes between two maintenance polls.
                    self.fenceWarmReader(hubs, id, keeper.tune_epoch);
                }
                if (!intent.desired and intent.release_requested) self.finishReleasedPin(hubs, id);
            }
        }
    }

    pub fn snapshot(self: *Manager, hubs: *mux_stream.Manager, destination: []FrontendSnapshot) []const FrontendSnapshot {
        var count: usize = 0;
        var adapter_index: u8 = 0;
        while (adapter_index < dvb.max_adapters) : (adapter_index += 1) {
            var frontend_index: u8 = 0;
            while (frontend_index < dvb.max_frontends) : (frontend_index += 1) {
                const id = FrontendId{ .adapter_index = adapter_index, .frontend_index = frontend_index };
                const frontend = self.tuners.snapshot(adapter_index, frontend_index);
                const intent = self.intentCopy(id);
                if (!frontend.present and !intent.desired and !intent.release_requested) continue;
                if (count == destination.len) return destination[0..count];
                const keeper = self.warm_keepers.snapshot(adapter_index, frontend_index);
                const hub = hubs.snapshotFor(adapter_index, frontend_index);
                destination[count] = makeSnapshot(id, frontend, keeper, hub, intent);
                destination[count].hold = dvb.dvr.holdOf(self.io, adapter_index, frontend_index);
                count += 1;
            }
        }
        return destination[0..count];
    }

    /// Keep each pin with its physical tuner when Linux renumbers them.
    fn relocateIntents(self: *Manager) void {
        self.operation_mutex.lockUncancelable(self.io);
        defer self.operation_mutex.unlock(self.io);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (&self.intents, 0..) |*adapter, adapter_index| for (adapter, 0..) |*intent, frontend_index| {
            if (!intent.desired) continue;
            const id = FrontendId{ .adapter_index = @intCast(adapter_index), .frontend_index = @intCast(frontend_index) };
            if (self.belongs(id, intent.*)) continue;
            const free = for (&self.parked) |*item| {
                if (item.* == null) break item;
            } else continue;
            free.* = intent.*;
            free.*.?.last_error_len = 0;
            intent.* = .{};
            self.warm_keepers.release(id.adapter_index, id.frontend_index);
            self.revision_counter +|= 1;
        };
        for (&self.parked) |*item| {
            const waiting = item.* orelse continue;
            const place = self.tuners.locate(waiting.tuner_key.slice()) orelse continue;
            const intent = &self.intents[place.adapter_index][place.frontend_index];
            if (intent.desired or intent.release_requested) continue;
            intent.* = waiting;
            item.* = null;
            self.revision_counter +|= 1;
            log.info("the pin of {s} is now on adapter{d}/frontend{d}", .{ waiting.tuner_key.slice(), place.adapter_index, place.frontend_index });
        }
    }

    /// Whether a pin is where its tuner is. One whose tuner is missing stays
    /// where it was, shown as unavailable, unless another tuner is there.
    fn belongs(self: *Manager, id: FrontendId, intent: Intent) bool {
        const key = intent.tuner_key.slice();
        if (key.len == 0) return true;
        const frontend = self.tuners.snapshot(id.adapter_index, id.frontend_index);
        if (!frontend.present) return self.tuners.locate(key) == null;
        if (std.mem.eql(u8, frontend.key.slice(), key)) return true;
        var position: [40]u8 = undefined;
        return std.mem.eql(u8, key, dvb.positionKey(&position, id.adapter_index, id.frontend_index));
    }

    /// Forget a pin whose tuner is missing, so its multiplex can be pinned to
    /// another. Returns false when that pin is not parked.
    pub fn forgetParked(self: *Manager, tuner_key: []const u8) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (&self.parked) |*item| if (item.*) |waiting| {
            if (!std.mem.eql(u8, waiting.tuner_key.slice(), tuner_key)) continue;
            item.* = null;
            return true;
        };
        return false;
    }

    fn startDesiredPin(self: *Manager, id: FrontendId) !void {
        self.operation_mutex.lockUncancelable(self.io);
        defer self.operation_mutex.unlock(self.io);
        const intent = self.intentCopy(id);
        if (!intent.desired) return error.WarmPinNoLongerDesired;
        const target = intent.target orelse return error.MuxTargetUnavailable;
        const lease = self.tuners.acquirePin(id.adapter_index, id.frontend_index) orelse return error.FrontendBusy;
        errdefer self.tuners.release(lease);
        try self.warm_keepers.pin(id.adapter_index, id.frontend_index, target);
        self.clearError(id);
    }

    fn ensureWarmReader(self: *Manager, hubs: *mux_stream.Manager, id: FrontendId) void {
        self.operation_mutex.lockUncancelable(self.io);
        defer self.operation_mutex.unlock(self.io);
        const intent = self.intentCopy(id);
        if (!intent.desired) return;
        const target = intent.target orelse return;
        const keeper = self.warm_keepers.snapshot(id.adapter_index, id.frontend_index);
        if (keeper.state != .warm or !keeper.holding_frontend) return;
        if (hubs.warmPinned(id.adapter_index, id.frontend_index, target.frequency_hz, target.bandwidth_hz, target.delivery_system, keeper.tune_epoch)) |_| {
            self.clearError(id);
        } else |err| {
            self.setError(id, @errorName(err));
        }
    }

    fn fenceWarmReader(self: *Manager, hubs: *mux_stream.Manager, id: FrontendId, tune_epoch: u64) void {
        self.operation_mutex.lockUncancelable(self.io);
        defer self.operation_mutex.unlock(self.io);
        const intent = self.intentCopy(id);
        if (!intent.desired) return;
        hubs.fenceWarmPinned(id.adapter_index, id.frontend_index, tune_epoch);
    }

    fn finishReleasedPin(self: *Manager, hubs: *mux_stream.Manager, id: FrontendId) void {
        self.operation_mutex.lockUncancelable(self.io);
        defer self.operation_mutex.unlock(self.io);
        const intent = self.intentCopy(id);
        if (intent.desired or !intent.release_requested) return;
        const hub = hubs.snapshotFor(id.adapter_index, id.frontend_index);
        var keeper = self.warm_keepers.snapshot(id.adapter_index, id.frontend_index);
        if (!hub.running and keeper.holding_frontend) {
            self.warm_keepers.release(id.adapter_index, id.frontend_index);
            keeper = self.warm_keepers.snapshot(id.adapter_index, id.frontend_index);
        }
        // Once the reader has drained and the watchdog has closed, discard
        // transient metadata. Durable persistence was already removed by the
        // route that called clearWarmPin.
        if (!hub.running and !keeper.holding_frontend and self.tuners.snapshot(id.adapter_index, id.frontend_index).owner == .idle) self.forgetIntent(id);
    }

    fn hasDesiredIntent(self: *Manager, id: FrontendId) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.intents[id.adapter_index][id.frontend_index].desired;
    }

    fn rememberIntent(self: *Manager, id: FrontendId, pin: Pin, desired: bool) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.intents[id.adapter_index][id.frontend_index] = intentFor(pin, desired);
        self.revision_counter +|= 1;
    }

    fn intentFor(pin: Pin, desired: bool) Intent {
        var next = Intent{ .desired = desired, .target = pin.target, .frequency_hz = pin.frequency_hz, .bandwidth_hz = pin.bandwidth_hz };
        next.tuner_key.set(pin.tuner_key);
        copyText(&next.multiplex_id, &next.multiplex_id_len, pin.multiplex_id);
        copyText(&next.multiplex_name, &next.multiplex_name_len, pin.multiplex_name);
        copyText(&next.delivery_system, &next.delivery_system_len, pin.delivery_system);
        return next;
    }

    fn forgetIntent(self: *Manager, id: FrontendId) void {
        self.mutex.lockUncancelable(self.io);
        self.intents[id.adapter_index][id.frontend_index] = .{};
        self.revision_counter +|= 1;
        self.mutex.unlock(self.io);
    }

    fn intentCopy(self: *Manager, id: FrontendId) Intent {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.intents[id.adapter_index][id.frontend_index];
    }

    /// The maintenance loop calls this every 250 ms while a problem lasts,
    /// so only a new or changed message is logged.
    fn setError(self: *Manager, id: FrontendId, message: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        const intent = &self.intents[id.adapter_index][id.frontend_index];
        const changed = !std.mem.eql(u8, intent.last_error[0..intent.last_error_len], message);
        copyText(&intent.last_error, &intent.last_error_len, message);
        self.revision_counter +|= 1;
        self.mutex.unlock(self.io);
        if (changed) log.warn("warm pin on adapter{d}/frontend{d}: {s}", .{ id.adapter_index, id.frontend_index, message });
    }

    fn clearError(self: *Manager, id: FrontendId) void {
        self.mutex.lockUncancelable(self.io);
        const had_error = self.intents[id.adapter_index][id.frontend_index].last_error_len > 0;
        self.intents[id.adapter_index][id.frontend_index].last_error_len = 0;
        self.revision_counter +|= 1;
        self.mutex.unlock(self.io);
        if (had_error) log.info("warm pin on adapter{d}/frontend{d} is working again", .{ id.adapter_index, id.frontend_index });
    }

    fn maintenanceWorker(self: *Manager, hubs: *mux_stream.Manager) void {
        thread_name.set("mux-maint", .{});
        while (self.maintenanceRunning()) {
            self.reconcile(hubs);
            std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(250), .awake) catch return;
        }
    }

    fn maintenanceRunning(self: *Manager) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.maintenance_running;
    }
};

fn valid(id: Manager.FrontendId) bool {
    return id.adapter_index < dvb.max_adapters and id.frontend_index < dvb.max_frontends;
}

fn copyText(destination: []u8, length: *u8, source: []const u8) void {
    const count = @min(destination.len, source.len);
    @memcpy(destination[0..count], source[0..count]);
    length.* = @intCast(count);
}

fn makeSnapshot(id: Manager.FrontendId, frontend: tuner.Manager.FrontendSnapshot, keeper: dvb.PinnedMuxManager.Snapshot, hub: mux_stream.HubSnapshot, intent: Manager.Intent) Manager.FrontendSnapshot {
    var result = Manager.FrontendSnapshot{
        .adapter_index = id.adapter_index,
        .frontend_index = id.frontend_index,
        .present = frontend.present,
        .mode = frontend.mode,
        .systems = frontend.systems,
        .scan_eligible = frontend.present and frontend.mode != .disabled and frontend.terrestrial and frontend.has_demux and frontend.has_dvr,
        // Only while DVBZig is not using it itself: a lease that is serving
        // proves the other program let go before a re-check noticed.
        .in_use_elsewhere = frontend.in_use_elsewhere and frontend.owner == .idle and frontend.mode != .disabled,
        .state = .idle,
        .desired_pin = intent.desired,
        .release_requested = intent.release_requested,
        .holding_frontend = keeper.holding_frontend or frontend.owner != .idle,
        .rf_locked = keeper.state == .warm,
        .psi_ready = hub.psi_ready,
        .client_count = hub.client_count,
        .multiplex_id = intent.multiplex_id,
        .multiplex_id_len = intent.multiplex_id_len,
        .multiplex_name = intent.multiplex_name,
        .multiplex_name_len = intent.multiplex_name_len,
        .frequency_hz = intent.frequency_hz,
        .bandwidth_hz = intent.bandwidth_hz,
        .delivery_system = intent.delivery_system,
        .delivery_system_len = intent.delivery_system_len,
        .last_error = intent.last_error,
        .last_error_len = intent.last_error_len,
    };
    if (result.multiplex_id_len == 0 and hub.running) {
        result.frequency_hz = hub.frequency_hz;
        result.bandwidth_hz = hub.bandwidth_hz;
        copyText(&result.delivery_system, &result.delivery_system_len, dvb.deliverySystemName(hub.delivery_system));
    }
    if (!frontend.present) {
        result.state = .unavailable;
    } else if (frontend.mode == .disabled) {
        result.state = if (frontend.owner == .scan)
            .scanning
        else if (hub.client_count > 0)
            .serving
        else if (frontend.owner != .idle)
            .releasing
        else
            .disabled;
    } else if (intent.release_requested) {
        result.state = if (hub.client_count > 0 or frontend.owner == .stream) .serving else .releasing;
    } else if (intent.desired) {
        result.state = switch (keeper.state) {
            .warm => if (hub.running and hub.psi_ready)
                if (hub.client_count > 0) .serving else .warm
            else if (intent.last_error_len > 0)
                .failed
            else
                .warming,
            .recovering => .recovering,
            .releasing => .releasing,
            .tuning => .warming,
            .inactive => if (intent.last_error_len > 0) .failed else .warming,
        };
    } else {
        result.state = switch (frontend.owner) {
            .idle => .idle,
            .scan => .scanning,
            .pin => .warming,
            .stream => if (hub.lingering) .lingering else .serving,
        };
    }
    return result;
}

test "unresolved startup pin remains a visible failed intent" {
    var tuners = tuner.Manager.init(std.testing.io);
    var manager = Manager.init(std.testing.io, &tuners);
    defer manager.deinit();
    manager.restoreWarmPin(.{ .adapter_index = 3, .frontend_index = 0 }, .{
        .multiplex_id = "mux-DVB-T-482000000-8000000",
        .multiplex_name = "C22 BBC A",
        .frequency_hz = 482_000_000,
        .bandwidth_hz = 8_000_000,
        .delivery_system = "DVB-T",
        .target = null,
    });
    var hubs = mux_stream.Manager.init(std.testing.allocator, std.testing.io, &tuners);
    defer hubs.deinit();
    var snapshots: [1]Manager.FrontendSnapshot = undefined;
    const state = manager.snapshot(&hubs, &snapshots);
    try std.testing.expectEqual(@as(usize, 1), state.len);
    try std.testing.expectEqual(Manager.State.unavailable, state[0].state);
    try std.testing.expect(state[0].desired_pin);
    try std.testing.expectEqualStrings("MUX is outside the selected transmitter plan", state[0].errorMessage());
}

test "idle topology is exposed through one control-plane snapshot" {
    var tuners = tuner.Manager.init(std.testing.io);
    var adapters = [_]dvb.Adapter{.{
        .index = 0,
        .frontend_count = 1,
        .has_demux = true,
        .has_dvr = true,
    }};
    adapters[0].frontends[0] = .{ .index = 0, .legacy_type = 2, .has_demux = true, .has_dvr = true };
    tuners.reconcile(&adapters);
    var manager = Manager.init(std.testing.io, &tuners);
    defer manager.deinit();
    var hubs = mux_stream.Manager.init(std.testing.allocator, std.testing.io, &tuners);
    defer hubs.deinit();
    var snapshots: [1]Manager.FrontendSnapshot = undefined;
    const state = manager.snapshot(&hubs, &snapshots);
    try std.testing.expectEqual(@as(usize, 1), state.len);
    try std.testing.expectEqual(Manager.State.idle, state[0].state);
    try std.testing.expect(!state[0].desired_pin);
}

test "a yield is asked of each extra tuner at most once" {
    var tuners = tuner.Manager.init(std.testing.io);
    var manager = Manager.init(std.testing.io, &tuners);
    defer manager.deinit();
    try std.testing.expect(!manager.requestYield());
    manager.countYieldable(.taken);
    try std.testing.expect(!manager.takeYieldRequest());
    try std.testing.expect(manager.requestYield());
    try std.testing.expect(!manager.requestYield());
    try std.testing.expect(manager.takeYieldRequest());
    try std.testing.expect(!manager.takeYieldRequest());
    // A request nobody took must not outlive the job.
    try std.testing.expect(manager.requestYield());
    manager.countYieldable(.released);
    try std.testing.expect(!manager.takeYieldRequest());
}

fn testAdapters(keys: []const []const u8, storage: []dvb.Adapter) []dvb.Adapter {
    for (keys, storage[0..keys.len], 0..) |key, *adapter, index| {
        adapter.* = .{ .index = @intCast(index), .frontend_count = 1, .has_demux = true, .has_dvr = true };
        adapter.frontends[0] = .{ .legacy_type = 2, .has_demux = true, .has_dvr = true };
        adapter.frontends[0].key.set(key);
    }
    return storage[0..keys.len];
}

test "pins follow their tuners when Linux swaps the numbers" {
    var tuners = tuner.Manager.init(std.testing.io);
    var storage: [2]dvb.Adapter = undefined;
    tuners.reconcile(testAdapters(&.{ "usb:a", "usb:b" }, &storage));
    var manager = Manager.init(std.testing.io, &tuners);
    defer manager.deinit();
    for ([_][]const u8{ "usb:a", "usb:b" }, 0..) |key, index| manager.rememberIntent(.{ .adapter_index = @intCast(index), .frontend_index = 0 }, .{
        .tuner_key = key,
        .multiplex_id = key,
        .multiplex_name = key,
        .frequency_hz = 482_000_000,
        .bandwidth_hz = 8_000_000,
        .delivery_system = "DVB-T",
        .target = null,
    }, true);
    tuners.reconcile(testAdapters(&.{ "usb:b", "usb:a" }, &storage));
    manager.relocateIntents();
    try std.testing.expectEqualStrings("usb:b", manager.intents[0][0].tuner_key.slice());
    try std.testing.expectEqualStrings("usb:a", manager.intents[1][0].tuner_key.slice());

    // Tuner b is gone and a stranger has its number: the pin waits.
    tuners.reconcile(testAdapters(&.{ "usb:c", "usb:a" }, &storage));
    manager.relocateIntents();
    try std.testing.expect(!manager.intents[0][0].desired);
    try std.testing.expect(manager.intents[1][0].desired);
    tuners.reconcile(testAdapters(&.{ "usb:b", "usb:a" }, &storage));
    manager.relocateIntents();
    try std.testing.expectEqualStrings("usb:b", manager.intents[0][0].tuner_key.slice());

    // Both gone: each stays where it was, shown as unavailable.
    tuners.reconcile(&.{});
    manager.relocateIntents();
    try std.testing.expect(manager.intents[0][0].desired and manager.intents[1][0].desired);
}

test "a disabled tuner keeps its pin but reports disabled" {
    var tuners = tuner.Manager.init(std.testing.io);
    var storage: [1]dvb.Adapter = undefined;
    const adapters = testAdapters(&.{"usb:a"}, &storage);
    adapters[0].frontends[0].mode = .disabled;
    tuners.reconcile(adapters);
    var manager = Manager.init(std.testing.io, &tuners);
    defer manager.deinit();
    var hubs = mux_stream.Manager.init(std.testing.allocator, std.testing.io, &tuners);
    defer hubs.deinit();
    manager.rememberIntent(.{ .adapter_index = 0, .frontend_index = 0 }, .{
        .tuner_key = "usb:a",
        .multiplex_id = "mux",
        .multiplex_name = "mux",
        .frequency_hz = 482_000_000,
        .bandwidth_hz = 8_000_000,
        .delivery_system = "DVB-T",
        .target = null,
    }, true);
    manager.reconcile(&hubs);
    var snapshots: [1]Manager.FrontendSnapshot = undefined;
    const state = manager.snapshot(&hubs, &snapshots);
    try std.testing.expectEqual(Manager.State.disabled, state[0].state);
    try std.testing.expect(state[0].desired_pin);
    try std.testing.expectEqualStrings("", state[0].errorMessage());
}

test "restoring pins whose tuners swapped numbers keeps both" {
    var tuners = tuner.Manager.init(std.testing.io);
    var storage: [3]dvb.Adapter = undefined;
    const adapters = testAdapters(&.{ "usb:b", "usb:a", "usb:new" }, &storage);
    for (adapters) |*adapter| adapter.frontends[0].mode = .disabled; // open no hardware here
    tuners.reconcile(adapters);
    var manager = Manager.init(std.testing.io, &tuners);
    defer manager.deinit();
    for ([_][]const u8{ "usb:a", "usb:b", "usb:gone" }, 0..) |key, index| manager.restoreWarmPin(.{ .adapter_index = @intCast(index), .frontend_index = 0 }, .{
        .tuner_key = key,
        .multiplex_id = key,
        .multiplex_name = key,
        .frequency_hz = 482_000_000,
        .bandwidth_hz = 8_000_000,
        .delivery_system = "DVB-T",
        .target = null,
    });
    try std.testing.expectEqualStrings("usb:b", manager.intents[0][0].tuner_key.slice());
    try std.testing.expectEqualStrings("usb:a", manager.intents[1][0].tuner_key.slice());
    try std.testing.expect(!manager.intents[2][0].desired);
    try std.testing.expect(manager.forgetParked("usb:gone"));
    try std.testing.expect(!manager.forgetParked("usb:gone"));
}
