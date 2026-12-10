//! Tuning parameters and the DVBv5 property sequence that applies them.

const std = @import("std");
const uapi = @import("uapi.zig");
const ScanObserver = @import("scanner.zig").ScanObserver;

pub const ScanTarget = struct {
    label: []const u8,
    transmitter_site: []const u8 = "",
    frequency_hz: u32,
    bandwidth_hz: u32 = 8_000_000,
    delivery_system: u8,
    code_rate_hp: u32,
    code_rate_lp: u32 = uapi.fec_none,
    modulation: u32,
    transmission_mode: u32,
    guard_interval: u32,
    hierarchy: u32 = uapi.hierarchy_none,
    inversion: u32 = uapi.inversion_auto,
    stream_id: ?u32 = null,
};

/// A setup may combine two transmitter or relay sites, each contributing at
/// most six national multiplexes, plus muxes the operator added by hand. The
/// plan is fixed-size so it can pass between the HTTP worker and the scanner
/// without heap ownership.
pub const max_scan_targets = 32;

pub const ScanPlan = struct {
    values: [max_scan_targets]ScanTarget = undefined,
    len: u8 = 0,

    pub fn slice(self: *const ScanPlan) []const ScanTarget {
        return self.values[0..self.len];
    }

    pub fn appendUnique(self: *ScanPlan, target: ScanTarget) !void {
        for (self.slice()) |existing| {
            if (existing.frequency_hz == target.frequency_hz and existing.delivery_system == target.delivery_system) return;
        }
        if (self.len == self.values.len) return error.TooManyScanTargets;
        self.values[self.len] = target;
        self.len += 1;
    }
};

pub fn tuneAndWaitForLock(io: std.Io, file: std.Io.File, target: ScanTarget, observer: ScanObserver) !bool {
    var clear: [1][uapi.dtv_property_size]u8 = std.mem.zeroes([1][uapi.dtv_property_size]u8);
    setProperty(&clear[0], uapi.dtv_clear, 0);
    _ = setProperties(file, clear[0..]);

    var detailed: [12][uapi.dtv_property_size]u8 = std.mem.zeroes([12][uapi.dtv_property_size]u8);
    setProperty(&detailed[0], uapi.dtv_delivery_system, target.delivery_system);
    setProperty(&detailed[1], uapi.dtv_frequency, target.frequency_hz);
    setProperty(&detailed[2], uapi.dtv_bandwidth_hz, target.bandwidth_hz);
    setProperty(&detailed[3], uapi.dtv_code_rate_hp, target.code_rate_hp);
    setProperty(&detailed[4], uapi.dtv_code_rate_lp, target.code_rate_lp);
    setProperty(&detailed[5], uapi.dtv_modulation, target.modulation);
    setProperty(&detailed[6], uapi.dtv_transmission_mode, target.transmission_mode);
    setProperty(&detailed[7], uapi.dtv_guard_interval, target.guard_interval);
    setProperty(&detailed[8], uapi.dtv_hierarchy, target.hierarchy);
    setProperty(&detailed[9], uapi.dtv_inversion, target.inversion);
    var property_count: usize = 10;
    if (target.stream_id) |stream_id| {
        setProperty(&detailed[property_count], uapi.dtv_stream_id, stream_id);
        property_count += 1;
    }
    setProperty(&detailed[property_count], uapi.dtv_tune, 0);
    property_count += 1;
    if (!setProperties(file, detailed[0..property_count])) {
        var basic: [4][uapi.dtv_property_size]u8 = std.mem.zeroes([4][uapi.dtv_property_size]u8);
        setProperty(&basic[0], uapi.dtv_delivery_system, target.delivery_system);
        setProperty(&basic[1], uapi.dtv_frequency, target.frequency_hz);
        setProperty(&basic[2], uapi.dtv_bandwidth_hz, target.bandwidth_hz);
        setProperty(&basic[3], uapi.dtv_tune, 0);
        if (!setProperties(file, basic[0..])) return false;
    }

    // Lock is polled every 25 ms so a stream starts as soon as the demod
    // locks rather than at the next 100 ms boundary. DVB-T2 demodulators need
    // noticeably longer than DVB-T to acquire L1 signalling and a PLP, so they
    // get a longer budget. The kernel reports no status while a requested
    // retune is still pending, so an early poll cannot see the previous lock.
    const budget_ms: u32 = if (target.delivery_system == uapi.sys_dvbt2) 3000 else 1500;
    const poll_ms: u32 = 25;
    var waited_ms: u32 = 0;
    while (waited_ms < budget_ms) : (waited_ms += poll_ms) {
        if (!observer.on_progress(observer.context, .{
            .checked = 0,
            .total = 0,
            .frequency_hz = target.frequency_hz,
            .locked = false,
        })) return error.ScanCancelled;
        if (frontendHasLock(file)) return true;
        try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(poll_ms), .awake);
    }
    return frontendHasLock(file);
}

pub fn frontendHasLock(file: std.Io.File) bool {
    var status: u32 = 0;
    return std.posix.errno(std.os.linux.ioctl(file.handle, uapi.fe_read_status, @intFromPtr(&status))) == .SUCCESS and status & uapi.fe_has_lock != 0;
}

fn setProperties(file: std.Io.File, properties: [][uapi.dtv_property_size]u8) bool {
    if (properties.len == 0) return true;
    var request = uapi.DtvProperties{ .num = @intCast(properties.len), .props = &properties[0] };
    return std.posix.errno(std.os.linux.ioctl(file.handle, uapi.fe_set_property, @intFromPtr(&request))) == .SUCCESS;
}

pub fn setProperty(property: *[uapi.dtv_property_size]u8, command: u32, value: u32) void {
    std.mem.writeInt(u32, property[0..4], command, .native);
    std.mem.writeInt(u32, property[16..20], value, .native);
}

test "scan plans combine unique multiplexes from two selected sites" {
    const first = ScanTarget{ .label = "C22 BBC A", .frequency_hz = 482_000_000, .delivery_system = uapi.sys_dvbt, .code_rate_hp = 2, .modulation = 3, .transmission_mode = 1, .guard_interval = 0 };
    const second = ScanTarget{ .label = "C28 BBC B", .frequency_hz = 530_000_000, .delivery_system = uapi.sys_dvbt2, .code_rate_hp = 2, .modulation = 5, .transmission_mode = 6, .guard_interval = 5 };
    var plan = ScanPlan{};
    try plan.appendUnique(first);
    try plan.appendUnique(first);
    try plan.appendUnique(second);
    try std.testing.expectEqual(@as(usize, 2), plan.slice().len);
    try std.testing.expectEqual(@as(u32, 530_000_000), plan.slice()[1].frequency_hz);
}
