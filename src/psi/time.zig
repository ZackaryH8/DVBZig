//! DVB MJD/BCD timestamps.

const std = @import("std");

pub const TimestampText = struct {
    bytes: [20]u8 = @splat(0),
    len: u8 = 0,

    pub fn slice(self: *const TimestampText) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn set(self: *TimestampText, value: []const u8) void {
        const length = @min(value.len, self.bytes.len);
        @memcpy(self.bytes[0..length], value[0..length]);
        self.len = @intCast(length);
    }
};

pub fn decodeBcd(value: u8) ?u8 {
    const high = value >> 4;
    const low = value & 0x0f;
    if (high > 9 or low > 9) return null;
    return high * 10 + low;
}

pub fn mjdToUnixSeconds(mjd: u16, hour: u8, minute: u8, second: u8) i64 {
    const days_since_unix_epoch = @as(i64, mjd) - 40587;
    return days_since_unix_epoch * 86_400 + @as(i64, hour) * 3600 + @as(i64, minute) * 60 + second;
}

pub fn setTimestamp(target: *TimestampText, unix_seconds: i64) void {
    const days = @divFloor(unix_seconds, 86_400);
    const seconds_of_day: u32 = @intCast(unix_seconds - days * 86_400);
    const date = civilFromDays(days);
    const hour = seconds_of_day / 3600;
    const minute = (seconds_of_day % 3600) / 60;
    const second = seconds_of_day % 60;
    var buffer: [32]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        @as(u32, @intCast(date.year)),
        date.month,
        date.day,
        hour,
        minute,
        second,
    }) catch return;
    target.set(text);
}

const CivilDate = struct {
    year: i64,
    month: u32,
    day: u32,
};

fn civilFromDays(days_since_unix_epoch: i64) CivilDate {
    const z = days_since_unix_epoch + 719_468;
    const era = if (z >= 0) @divFloor(z, 146_097) else @divFloor(z - 146_096, 146_097);
    const doe: u32 = @intCast(z - era * 146_097);
    const yoe: u32 = @intCast(@divFloor(@as(i64, doe) - @divFloor(@as(i64, doe), 1460) + @divFloor(@as(i64, doe), 36524) - @divFloor(@as(i64, doe), 146096), 365));
    var year: i64 = @as(i64, yoe) + era * 400;
    const doy: u32 = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp: u32 = (5 * doy + 2) / 153;
    const day = doy - (153 * mp + 2) / 5 + 1;
    const month: u32 = if (mp < 10) mp + 3 else mp - 9;
    if (month <= 2) year += 1;
    return .{ .year = year, .month = month, .day = day };
}
