//! One tuned multiplex being read and fanned out to its viewers: the reader,
//! a ring of recent packets for fast start, and the PSI readiness gate.

const std = @import("std");
const dvb = @import("../../dvb.zig");
const ts = @import("../../psi.zig").ts;
const Client = @import("Client.zig");
const mux_stream = @import("../mux_stream.zig");
const FastStart = mux_stream.FastStart;
const max_backlog_bytes = mux_stream.max_backlog_bytes;
const max_clients_per_hub = mux_stream.max_clients_per_hub;
const packet_bytes = mux_stream.packet_bytes;

const Hub = @This();

running: bool = false,
stopping: bool = false,
/// The slot is reserved while its source is being opened and tuned.
starting: bool = false,
generation: u64 = 0,
adapter_index: u8 = 0,
frontend_index: u8 = 0,
frequency_hz: u32 = 0,
bandwidth_hz: u32 = 0,
delivery_system: u8 = 0,
// Normal hubs own a stream-frontend lease.  A pinned hub borrows its
// already-tuned frontend and must leave that reservation untouched.
owns_lease: bool = false,
borrowed_pin: bool = false,
// A warm pin keeps its reader alive even with no clients. This drains
// PSI continuously, avoids a new DVR/demux setup on first playback,
// and makes warm state observable independently of viewer count.
keep_warm: bool = false,
// Unpinning makes an existing pinned hub drain-only: its viewers keep
// their stream, but new requests must not prolong release forever.
accepting_clients: bool = true,
// The PinnedMuxManager advances this whenever RF lock is recovered.
// `psi_ready` is only valid for this tune epoch, never a prior lock on
// the same frontend.
tune_epoch: u64 = 0,
// The control plane only opens this gate after it has observed the pin
// regain RF warm state. A PAT captured while the watchdog is still
// recovering must never reopen service admission.
rf_ready_for_psi: bool = false,
// Changes on every close/open of the RF/PSI gate. The source worker
// tags its read with this value so a queued PAT from before recovery
// cannot become valid after the controller reopens the gate.
psi_gate_epoch: u64 = 0,
psi_ready: bool = false,
/// Milliseconds on the awake clock when the hub last became client-less.
idle_since_ms: ?i64 = null,
/// Set to end a lingering hub now rather than at the end of its linger.
release_now: bool = false,
/// Its tuner is disabled: no new viewers, and no lingering or warm reader.
draining: bool = false,
source: ?dvb.MuxSource = null,
history: ?[]u8 = null,
history_start: usize = 0,
history_used: usize = 0,
/// Awake-clock milliseconds when the first batch entered `history`.
history_started_ms: ?i64 = null,
clients: [max_clients_per_hub]Client = @splat(.{}),

pub fn usesPid(self: *const Hub, pid: u16) bool {
    for (self.clients) |client| {
        if (client.active and client.hasPid(pid)) return true;
    }
    return false;
}

pub fn hasClients(self: *const Hub) bool {
    // A slow client is marked closing as soon as its bounded queue fills. It
    // may still be blocked in a socket write, but must not keep an unpinned MUX
    // lease alive indefinitely while that write unwinds.
    for (self.clients) |client| if (client.active and !client.closing) return true;
    return false;
}

pub fn appendHistory(self: *Hub, data: []const u8) void {
    const history = self.history orelse return;
    var input = data;
    // A batch larger than the whole history keeps only its newest part.
    if (input.len > history.len) input = input[input.len - history.len ..];
    const end = (self.history_start + self.history_used) % history.len;
    const first = @min(input.len, history.len - end);
    @memcpy(history[end .. end + first], input[0..first]);
    if (first < input.len) @memcpy(history[0 .. input.len - first], input[first..]);
    const total = self.history_used + input.len;
    if (total > history.len) {
        self.history_start = (self.history_start + (total - history.len)) % history.len;
        self.history_used = history.len;
    } else {
        self.history_used = total;
    }
}

pub fn historyPacket(self: *const Hub, index: usize) []const u8 {
    const history = self.history.?;
    const offset = (self.history_start + index * packet_bytes) % history.len;
    return history[offset .. offset + packet_bytes];
}

/// Fill a joining client's queue from the hub's history: the latest PAT, the
/// latest complete PMT of its service, then every packet of the service from
/// the oldest video key frame whose backlog still fits the client's queue.
/// That gives a player (and Plex's probe) as many immediately decodable
/// frames as the queue allows, and no slices without their SPS/PPS.
///
/// With `detect_silent`, audio PIDs that have no packet anywhere in the
/// history are reported so the client's PMT can leave them out. Called with
/// the manager lock held.
pub fn primeFromHistory(self: *Hub, client: *Client, service_id: u16, detect_silent: bool) FastStart {
    if (self.history == null or self.history_used < packet_bytes or client.used != 0) return .{};
    const count = self.history_used / packet_bytes;
    const pmt_pid = client.pmt_pid;

    // Forward pass: the latest PAT packet and the packets of the latest
    // complete PMT section.
    var collector = dvb.PmtCollector{ .program_number = service_id };
    var last_pat: ?usize = null;
    var pending: [8]usize = undefined;
    var pending_len: usize = 0;
    var pmt_packets: [8]usize = undefined;
    var pmt_len: usize = 0;
    var present: std.StaticBitSet(8192) = .initEmpty();
    var index: usize = 0;
    while (index < count) : (index += 1) {
        const packet = self.historyPacket(index);
        if (packet[0] != 0x47) continue;
        const pid = ts.packetPid(packet);
        present.set(pid);
        if (pid == 0x0000 and packet[1] & 0x40 != 0) {
            last_pat = index;
        } else if (pid == pmt_pid) {
            if (pending_len < pending.len) {
                pending[pending_len] = index;
                pending_len += 1;
            }
            const before = collector.sections_seen;
            collector.feed(packet);
            if (collector.sections_seen != before) {
                @memcpy(pmt_packets[0..pending_len], pending[0..pending_len]);
                pmt_len = pending_len;
                pending_len = 0;
            }
            // A section starts in this packet, perhaps right after the end
            // of the last one, so the packet belongs to the new one too.
            if (packet[1] & 0x40 != 0) {
                pending_len = 0;
                if (collector.assembling()) {
                    pending[0] = index;
                    pending_len = 1;
                }
            }
        }
    }
    const pat = last_pat orelse return .{};
    if (!collector.ready or pmt_len == 0) return .{};

    var result: FastStart = .{};
    // The client now knows its whole service; route those PIDs from here
    // on, except audio that is not being broadcast.
    for (collector.pids[0..collector.pid_count]) |pid| {
        if (detect_silent and !present.isSet(pid) and collector.isAudioPid(pid) and result.silent_count < result.silent_pids.len) {
            result.silent_pids[result.silent_count] = pid;
            result.silent_count += 1;
            continue;
        }
        client.setPids(&.{pid});
    }

    // Find the earliest point in history that fits the client's backlog.
    // This retains audio configuration packets that may precede the
    // latest video keyframe.
    var bytes: usize = 0;
    var from: ?usize = null;

    index = count;
    while (index > 0) {
        index -= 1;

        const packet = self.historyPacket(index);
        if (packet[0] != 0x47) continue;

        const pid = ts.packetPid(packet);
        if (!client.pid_set.isSet(pid) or pid == 0x0000 or pid == pmt_pid) continue;

        if (bytes + packet_bytes + (1 + pmt_len) * packet_bytes > max_backlog_bytes) {
            break;
        }

        bytes += packet_bytes;
        from = index;
    }

    var start = from orelse return result;
    // Begin at the first key frame inside that window, so the stream opens
    // decodable. Without one, keep the window: a player resynchronises.
    if (collector.video_pid) |video_pid| {
        index = start;
        while (index < count) : (index += 1) {
            const packet = self.historyPacket(index);
            if (ts.packetPid(packet) == video_pid and dvb.isRandomAccessPoint(packet, collector.video_codec)) {
                start = index;
                result.from_key_frame = true;
                break;
            }
        }
    }

    // PAT and PMT first, so the player can map the stream before any media.
    client.queuePacket(self.historyPacket(pat));
    for (pmt_packets[0..pmt_len]) |packet_index| client.queuePacket(self.historyPacket(packet_index));
    index = start;
    while (index < count) : (index += 1) {
        const packet = self.historyPacket(index);
        const pid = ts.packetPid(packet);
        if (pid == 0x0000 or pid == pmt_pid) continue;
        if (client.pid_set.isSet(pid)) client.queuePacket(packet);
    }
    result.backlog_bytes = client.used;
    return result;
}

pub fn fencePsi(self: *Hub) void {
    if (self.rf_ready_for_psi or self.psi_ready or self.accepting_clients) {
        self.rf_ready_for_psi = false;
        self.psi_ready = false;
        self.accepting_clients = false;
        self.advancePsiGate();
    }
}

pub fn enablePsiGate(self: *Hub) void {
    if (self.rf_ready_for_psi) return;
    self.rf_ready_for_psi = true;
    // A new RF-ready observation always requires a new PAT, including when a
    // recovery fence had already cleared the visible readiness state.
    self.psi_ready = false;
    self.accepting_clients = false;
    self.advancePsiGate();
}

pub fn advancePsiGate(self: *Hub) void {
    self.psi_gate_epoch +|= 1;
    if (self.psi_gate_epoch == 0) self.psi_gate_epoch = 1;
}
