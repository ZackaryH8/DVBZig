//! Keeps manually reserved frontends locked to a known scan-plan multiplex.
//! The frontend descriptor deliberately remains open for the lifetime of the
//! reservation: Linux DVB drivers otherwise remain free to be retuned by the
//! next caller without a local owner noticing.

const std = @import("std");
const thread_name = @import("../thread_name.zig");
const log = std.log.scoped(.dvb);
const pin_log = std.log.scoped(.mux);
const logging = @import("../log.zig");
const deliverySystemName = @import("diagnostics.zig").deliverySystemName;
const frontendPath = @import("frontend.zig").frontendPath;
const max_adapters = @import("frontend.zig").max_adapters;
const max_frontends = @import("frontend.zig").max_frontends;
const ScanProgress = @import("scanner.zig").ScanProgress;
const ScanTarget = @import("tune.zig").ScanTarget;
const frontendHasLock = @import("tune.zig").frontendHasLock;
const tuneAndWaitForLock = @import("tune.zig").tuneAndWaitForLock;

const PinnedMuxManager = @This();

io: std.Io,
mutex: std.Io.Mutex = .init,
next_tune_epoch: u64 = 1,
// Frontend identity is always adapter + frontend.  The old one-dimensional
// array quietly treated `adapterN/frontend0` as the only possible DVB
// topology and failed altogether for adapter indexes above max_frontends.
slots: [max_adapters][max_frontends]Slot = @splat(@splat(.{})),

/// The RF lock alone is not enough to call a MUX warm.  The control-plane
/// manager combines this low-level state with a resident MUX reader and
/// PSI readiness before reporting a service as instant-ready.
pub const State = enum { inactive, tuning, warm, recovering, releasing };

pub const Snapshot = struct {
    state: State = .inactive,
    target: ?ScanTarget = null,
    holding_frontend: bool = false,
    /// Changes whenever this frontend starts a fresh tune attempt.  The
    /// control plane uses it to make PSI readiness apply to this exact RF
    /// lock, rather than to a previous lock on the same frontend.
    tune_epoch: u64 = 0,
};

const Slot = struct {
    running: bool = false,
    target: ?ScanTarget = null,
    file: ?std.Io.File = null,
    state: State = .inactive,
    tune_epoch: u64 = 0,
};

pub fn init(io: std.Io) PinnedMuxManager {
    return .{ .io = io };
}

/// Open and retain the frontend, then tune it on the watchdog thread.
///
/// The slot is filled -- so `holding_frontend` is true -- before any tuning
/// starts. Tuning used to happen here, before the slot was recorded, and
/// for that second or so the control plane's maintenance loop saw a pin
/// lease with no frontend behind it and returned the frontend to the idle
/// pool while the pin went on to keep it. Tuning off the caller's thread
/// also keeps an operator's request from waiting on a DVB-T2 lock.
pub fn pin(self: *PinnedMuxManager, adapter_index: u8, frontend_index: u8, target: ScanTarget) !void {
    if (adapter_index >= max_adapters or frontend_index >= max_frontends) return error.InvalidTuner;

    // A released watchdog owns its frontend until it notices the stop
    // request and closes the descriptor.  Do not overwrite that slot: the
    // departing worker would then close the newly opened frontend.
    self.mutex.lockUncancelable(self.io);
    const slot = &self.slots[adapter_index][frontend_index];
    const occupied = slot.file != null;
    const running = slot.running;
    self.mutex.unlock(self.io);
    if (occupied) return if (running) error.TunerAlreadyPinned else error.TunerReleaseInProgress;

    var path_buffer: [80]u8 = undefined;
    const path = try frontendPath(&path_buffer, adapter_index, frontend_index);
    const file = try std.Io.Dir.openFileAbsolute(self.io, path, .{ .mode = .read_write });

    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.slots[adapter_index][frontend_index].file != null) {
        file.close(self.io);
        return error.TunerAlreadyPinned;
    }
    self.slots[adapter_index][frontend_index] = .{
        .running = true,
        .target = target,
        .file = file,
        .state = .tuning,
        .tune_epoch = self.takeTuneEpoch(),
    };
    const worker = std.Thread.spawn(.{}, pinWorker, .{ self, adapter_index, frontend_index }) catch |err| {
        self.slots[adapter_index][frontend_index] = .{};
        file.close(self.io);
        return err;
    };
    // The worker cleans its own descriptor and slot.  Keeping a joinable
    // thread here previously made HTTP release requests wait for a driver
    // ioctl or the watchdog sleep, starving the one HTTP worker.
    worker.detach();
}

pub fn release(self: *PinnedMuxManager, adapter_index: u8, frontend_index: u8) void {
    if (adapter_index >= max_adapters or frontend_index >= max_frontends) return;
    self.mutex.lockUncancelable(self.io);
    const slot = &self.slots[adapter_index][frontend_index];
    if (slot.file != null) slot.state = .releasing;
    slot.running = false;
    self.mutex.unlock(self.io);
}

pub fn deinit(self: *PinnedMuxManager) void {
    var adapter_index: u8 = 0;
    while (adapter_index < max_adapters) : (adapter_index += 1) {
        var frontend_index: u8 = 0;
        while (frontend_index < max_frontends) : (frontend_index += 1) {
            self.release(adapter_index, frontend_index);
        }
    }

    // Detached workers still refer to this manager while they close their
    // frontend.  Shutdown may wait for them; request handling must not.
    while (self.hasActiveWorkers()) {
        std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(10), .awake) catch return;
    }
}

pub fn snapshot(self: *PinnedMuxManager, adapter_index: u8, frontend_index: u8) Snapshot {
    if (adapter_index >= max_adapters or frontend_index >= max_frontends) return .{};
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const slot = self.slots[adapter_index][frontend_index];
    return .{ .state = slot.state, .target = slot.target, .holding_frontend = slot.file != null, .tune_epoch = slot.tune_epoch };
}

pub fn isHoldingTarget(self: *PinnedMuxManager, adapter_index: u8, frontend_index: u8, frequency_hz: u32, delivery_system: u8) bool {
    const item = self.snapshot(adapter_index, frontend_index);
    const target = item.target orelse return false;
    // A recovering pin still owns its frontend, but it must not be used as
    // a ready source. The controller may choose another genuinely idle
    // frontend while this one restores the exact requested MUX.
    return item.holding_frontend and item.state == .warm and target.frequency_hz == frequency_hz and target.delivery_system == delivery_system;
}

fn pinWorker(self: *PinnedMuxManager, adapter_index: u8, frontend_index: u8) void {
    thread_name.set("pin a{d}/f{d}", .{ adapter_index, frontend_index });
    defer {
        self.mutex.lockUncancelable(self.io);
        const slot = &self.slots[adapter_index][frontend_index];
        const released = slot.target;
        if (slot.file) |file| file.close(self.io);
        slot.* = .{};
        self.mutex.unlock(self.io);
        if (released) |item| pin_log.info("adapter{d}/frontend{d} released its warm pin on {f}", .{ adapter_index, frontend_index, logging.mhz(item.frequency_hz) });
    }
    var first = true;
    // Only changes are logged; the watchdog polls every second.
    var warm = false;
    var lost_at_ms: i64 = 0;
    while (true) {
        self.mutex.lockUncancelable(self.io);
        const slot = &self.slots[adapter_index][frontend_index];
        const running = slot.running;
        const file = slot.file orelse {
            self.mutex.unlock(self.io);
            return;
        };
        const target = slot.target orelse {
            self.mutex.unlock(self.io);
            return;
        };
        self.mutex.unlock(self.io);
        if (!running) return;

        if (first) {
            first = false;
            const locked = tuneAndWaitForLock(self.io, file, target, .{ .context = null, .on_progress = keepPinTuning }) catch false;
            self.setState(adapter_index, frontend_index, if (locked) .warm else .recovering);
            warm = locked;
            if (locked) {
                pin_log.info("adapter{d}/frontend{d} is holding {f} ({s}) warm", .{ adapter_index, frontend_index, logging.mhz(target.frequency_hz), deliverySystemName(target.delivery_system) });
            } else {
                lost_at_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
                pin_log.warn("adapter{d}/frontend{d} could not lock its warm pin on {f}; it keeps retrying", .{ adapter_index, frontend_index, logging.mhz(target.frequency_hz) });
            }
        } else if (!frontendHasLock(file)) {
            if (warm) {
                warm = false;
                lost_at_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
                pin_log.warn("adapter{d}/frontend{d} lost RF lock on {f}; retuning (anyone watching this multiplex may see a break)", .{ adapter_index, frontend_index, logging.mhz(target.frequency_hz) });
            }
            // Fence any resident reader before retuning.  It must observe
            // fresh PSI after this attempt, even if the loss/relock occurs
            // faster than the controller's maintenance interval.
            if (!self.beginRecovery(adapter_index, frontend_index)) return;
            const restored = tuneAndWaitForLock(self.io, file, target, .{ .context = null, .on_progress = keepPinTuning }) catch false;
            self.setState(adapter_index, frontend_index, if (restored) .warm else .recovering);
            if (restored) {
                warm = true;
                pin_log.info("adapter{d}/frontend{d} regained lock on {f} after {f}", .{ adapter_index, frontend_index, logging.mhz(target.frequency_hz), logging.duration(std.Io.Clock.awake.now(self.io).toMilliseconds() - lost_at_ms) });
            }
        } else {
            self.setState(adapter_index, frontend_index, .warm);
            if (!warm) {
                warm = true;
                pin_log.info("adapter{d}/frontend{d} regained lock on {f} after {f}", .{ adapter_index, frontend_index, logging.mhz(target.frequency_hz), logging.duration(std.Io.Clock.awake.now(self.io).toMilliseconds() - lost_at_ms) });
            }
        }
        std.Io.sleep(self.io, std.Io.Duration.fromSeconds(1), .awake) catch return;
    }
}

fn setState(self: *PinnedMuxManager, adapter_index: u8, frontend_index: u8, state: State) void {
    self.mutex.lockUncancelable(self.io);
    const slot = &self.slots[adapter_index][frontend_index];
    if (slot.running and slot.file != null) slot.state = state;
    self.mutex.unlock(self.io);
}

/// Marks a fresh recovery/tune epoch only while the watchdog still owns
/// this exact slot.  Returning false lets a concurrent release stop a
/// recovery before it issues another retune.
fn beginRecovery(self: *PinnedMuxManager, adapter_index: u8, frontend_index: u8) bool {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const slot = &self.slots[adapter_index][frontend_index];
    if (!slot.running or slot.file == null) return false;
    slot.state = .recovering;
    slot.tune_epoch = self.takeTuneEpoch();
    return true;
}

fn takeTuneEpoch(self: *PinnedMuxManager) u64 {
    const epoch = self.next_tune_epoch;
    self.next_tune_epoch +|= 1;
    if (self.next_tune_epoch == 0) self.next_tune_epoch = 1;
    return epoch;
}

fn hasActiveWorkers(self: *PinnedMuxManager) bool {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    for (self.slots) |adapter| for (adapter) |slot| if (slot.file != null) return true;
    return false;
}

pub fn keepPinTuning(_: ?*anyopaque, _: ScanProgress) bool {
    return true;
}
