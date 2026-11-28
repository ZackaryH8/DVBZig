//! Signal-quality readings from a frontend, through DVBv5 statistics with the
//! legacy ioctls as a fallback.

const std = @import("std");
const uapi = @import("uapi.zig");
const frontendPath = @import("frontend.zig").frontendPath;
const frontendHasLock = @import("tune.zig").frontendHasLock;
const setProperty = @import("tune.zig").setProperty;

/// Legacy DVB frontend counters are still provided by the common USB tuner
/// drivers. Values are raw driver units; callers must not invent dB values.
pub const FrontendTelemetry = struct {
    locked: bool,
    signal_strength: ?u16,
    signal_to_noise: ?u16,
    bit_error_rate: ?u32,
    uncorrected_blocks: ?u32,
};

/// A best-effort snapshot from the Linux DVB frontend. Drivers vary widely in
/// the statistics they implement, so every reading except lock is optional.
/// CNR is expressed in thousandths of a dB and BER as errors per billion bits
/// to keep the HTTP API precise without relying on floating-point JSON.
pub const SignalMetrics = struct {
    locked: bool = false,
    strength_percent: ?u8 = null,
    cnr_db_milli: ?i32 = null,
    cnr_percent: ?u8 = null,
    bit_error_rate_ppb: ?u64 = null,
    uncorrected_blocks: ?u64 = null,
};

pub fn readFrontendTelemetry(io: std.Io, adapter_index: u8, frontend_index: u8) !FrontendTelemetry {
    var path_buffer: [80]u8 = undefined;
    const path = try frontendPath(&path_buffer, adapter_index, frontend_index);
    const file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    return .{
        .locked = frontendHasLock(file),
        .signal_strength = readFrontendCounter(u16, file, uapi.fe_read_signal_strength),
        .signal_to_noise = readFrontendCounter(u16, file, uapi.fe_read_snr),
        .bit_error_rate = readFrontendCounter(u32, file, uapi.fe_read_ber),
        .uncorrected_blocks = readFrontendCounter(u32, file, uapi.fe_read_uncorrected_blocks),
    };
}

fn readFrontendCounter(comptime T: type, file: std.Io.File, request: u32) ?T {
    var value: T = 0;
    if (std.posix.errno(std.os.linux.ioctl(file.handle, request, @intFromPtr(&value))) != .SUCCESS) return null;
    return value;
}

pub fn readSignalMetrics(file: std.Io.File) SignalMetrics {
    var signal = SignalMetrics{ .locked = frontendHasLock(file) };
    var properties: [7][uapi.dtv_property_size]u8 = std.mem.zeroes([7][uapi.dtv_property_size]u8);
    const commands = [_]u32{
        uapi.dtv_stat_signal_strength,
        uapi.dtv_stat_cnr,
        uapi.dtv_stat_pre_error_bit_count,
        uapi.dtv_stat_pre_total_bit_count,
        uapi.dtv_stat_post_error_bit_count,
        uapi.dtv_stat_post_total_bit_count,
        uapi.dtv_stat_error_block_count,
    };
    for (commands, 0..) |command, index| setProperty(&properties[index], command, 0);

    var request = uapi.DtvProperties{ .num = properties.len, .props = &properties[0] };
    if (std.posix.errno(std.os.linux.ioctl(file.handle, uapi.fe_get_property, @intFromPtr(&request))) == .SUCCESS) {
        if (statValue(properties[0], uapi.fe_scale_relative)) |value| signal.strength_percent = relativePercent(value);
        if (statValue(properties[1], uapi.fe_scale_decibel)) |value| signal.cnr_db_milli = clampI32(value);
        if (statValue(properties[1], uapi.fe_scale_relative)) |value| signal.cnr_percent = relativePercent(value);
        const post_errors = statValue(properties[4], uapi.fe_scale_counter);
        const post_total = statValue(properties[5], uapi.fe_scale_counter);
        if (post_errors) |errors| {
            if (post_total) |total| signal.bit_error_rate_ppb = errorRatePerBillion(errors, total);
        }
        signal.uncorrected_blocks = statValue(properties[6], uapi.fe_scale_counter);
    }

    // DVBv3 drivers often expose only the legacy relative readings. Use them
    // as a fallback, never as a replacement for DVBv5's calibrated values.
    if (signal.strength_percent == null) signal.strength_percent = legacyRelative(file, uapi.fe_read_signal_strength);
    if (signal.cnr_percent == null and signal.cnr_db_milli == null) signal.cnr_percent = legacyRelative(file, uapi.fe_read_snr);
    if (signal.uncorrected_blocks == null) signal.uncorrected_blocks = legacyCounter(file, uapi.fe_read_uncorrected_blocks);
    return signal;
}

/// A returned `dtv_property` starts with the 16-byte command header. Linux
/// marks `dtv_fe_stats` and `dtv_stats` as packed: `st.len` is at byte 16 and
/// each following statistic is exactly nine bytes (scale plus an unaligned
/// u64), starting at byte 17.
fn statValue(property: [uapi.dtv_property_size]u8, wanted_scale: u8) ?u64 {
    const count = @min(property[16], 4);
    var index: usize = 0;
    while (index < count) : (index += 1) {
        const offset = 17 + index * 9;
        if (property[offset] != wanted_scale or property[offset] == uapi.fe_scale_not_available) continue;
        var bytes: [8]u8 = undefined;
        @memcpy(&bytes, property[offset + 1 .. offset + 9]);
        return std.mem.readInt(u64, &bytes, .native);
    }
    return null;
}

fn legacyRelative(file: std.Io.File, comptime request: u32) ?u8 {
    var value: u16 = 0;
    if (std.posix.errno(std.os.linux.ioctl(file.handle, request, @intFromPtr(&value))) != .SUCCESS) return null;
    return relativePercent(value);
}

fn legacyCounter(file: std.Io.File, comptime request: u32) ?u64 {
    var value: u32 = 0;
    if (std.posix.errno(std.os.linux.ioctl(file.handle, request, @intFromPtr(&value))) != .SUCCESS) return null;
    return value;
}

fn relativePercent(value: u64) u8 {
    return @intCast(@min((value * 100 + 32_767) / 65_535, 100));
}

fn clampI32(value: u64) i32 {
    const signed: i64 = @bitCast(value);
    return @intCast(std.math.clamp(signed, std.math.minInt(i32), std.math.maxInt(i32)));
}

fn errorRatePerBillion(errors: u64, total: u64) ?u64 {
    if (total == 0) return null;
    const rate = (@as(u128, errors) * 1_000_000_000) / total;
    return @intCast(@min(rate, std.math.maxInt(u64)));
}

test "DVBv5 packed frontend statistics decode relative and counter values" {
    var property: [uapi.dtv_property_size]u8 = @splat(0);
    property[16] = 2;
    property[17] = uapi.fe_scale_relative;
    std.mem.writeInt(u64, property[18..26], 32_768, .native);
    property[26] = uapi.fe_scale_counter;
    std.mem.writeInt(u64, property[27..35], 42, .native);
    try std.testing.expectEqual(@as(?u64, 32_768), statValue(property, uapi.fe_scale_relative));
    try std.testing.expectEqual(@as(?u64, 42), statValue(property, uapi.fe_scale_counter));
    try std.testing.expectEqual(@as(?u64, null), statValue(property, uapi.fe_scale_decibel));
}

test "signal value conversions preserve useful operator units" {
    try std.testing.expectEqual(@as(u8, 0), relativePercent(0));
    try std.testing.expectEqual(@as(u8, 100), relativePercent(65_535));
    try std.testing.expectEqual(@as(?u64, 1_000), errorRatePerBillion(1, 1_000_000));
    try std.testing.expectEqual(@as(?u64, null), errorRatePerBillion(1, 0));
}
