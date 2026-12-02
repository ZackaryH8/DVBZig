//! Names the calling thread, as `top -H`, `ps -L` and
//! /proc/<pid>/task/*/comm show it. Linux keeps 15 bytes; longer is cut.

const std = @import("std");

pub fn set(comptime format: []const u8, args: anytype) void {
    var buffer: [16]u8 = @splat(0);
    // On overflow bufPrint has still written the first 15 bytes.
    _ = std.fmt.bufPrint(buffer[0..15], format, args) catch {};
    _ = std.os.linux.prctl(@intFromEnum(std.os.linux.PR.SET_NAME), @intFromPtr(&buffer), 0, 0, 0);
}

test "a thread can name itself, and a long name is cut to fit" {
    set("dvbzig-test-{d}-long-name", .{7});
    var path_buffer: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "/proc/self/task/{d}/comm", .{std.os.linux.gettid()});
    var name_buffer: [32]u8 = undefined;
    const file = try std.Io.Dir.openFileAbsolute(std.testing.io, path, .{});
    defer file.close(std.testing.io);
    const length = try file.readPositionalAll(std.testing.io, &name_buffer, 0);
    try std.testing.expectEqualStrings("dvbzig-test-7-l\n", name_buffer[0..length]);
}
