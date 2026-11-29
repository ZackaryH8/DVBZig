//! Variable-length code tables built at compile time from the code strings in
//! the standards, written exactly as printed ("0000 0101 11"; spaces ignored).
//!
//! The lookup splits on the number of leading zeros: every code is
//! `z zeros, a one, then r more bits`, so one small sub-table per `z` holds all
//! codes with that prefix. That keeps 16-bit DCT codes to a few hundred slots
//! instead of a 64 Ki-entry flat table. The builder rejects a table that is not
//! prefix-free, so a mistyped code fails the build rather than the picture.

const std = @import("std");
const Reader = @import("bits.zig").Reader;

pub fn Code(comptime V: type) type {
    return struct { code: []const u8, value: V };
}

fn codeBits(comptime text: []const u8) struct { value: u32, len: u8 } {
    var value: u32 = 0;
    var len: u8 = 0;
    for (text) |c| switch (c) {
        '0', '1' => {
            value = (value << 1) | (c - '0');
            len += 1;
        },
        ' ' => {},
        else => @compileError("bad VLC code character in \"" ++ text ++ "\""),
    };
    return .{ .value = value, .len = len };
}

pub fn Table(comptime V: type, comptime codes: []const Code(V)) type {
    @setEvalBranchQuota(1_000_000);

    const max_len: u8 = blk: {
        var m: u8 = 0;
        for (codes) |c| m = @max(m, codeBits(c.code).len);
        break :blk m;
    };
    if (max_len > 24) @compileError("VLC codes longer than 24 bits are not supported");

    // A code of all zeros ("00" in the DC size tables) matches any word
    // with at least that many leading zeros; it has no sub-table.
    const ZeroCode = struct { len: u8, value: V };
    const zero_code: ?ZeroCode = blk: {
        var found: ?ZeroCode = null;
        for (codes) |c| {
            const b = codeBits(c.code);
            if (b.value == 0) {
                if (found != null) @compileError("two all-zero VLC codes");
                found = .{ .len = b.len, .value = c.value };
            }
        }
        break :blk found;
    };
    const zero_len: u8 = if (zero_code) |z| z.len else 255;

    // Extra bits after the leading "0...01" prefix, per leading-zero count.
    const extra: [max_len]u8 = blk: {
        var k = [_]u8{0} ** max_len;
        for (codes) |c| {
            const b = codeBits(c.code);
            if (b.value == 0) continue;
            const z = b.len - (32 - @clz(b.value));
            if (z >= zero_len) @compileError("VLC table is not prefix-free at code " ++ c.code);
            k[z] = @max(k[z], b.len - z - 1);
        }
        break :blk k;
    };
    const offsets: [max_len]u32 = blk: {
        var o: [max_len]u32 = undefined;
        var total: u32 = 0;
        for (0..max_len) |z| {
            o[z] = total;
            total += @as(u32, 1) << @intCast(extra[z]);
        }
        break :blk o;
    };
    const total: u32 = offsets[max_len - 1] + (@as(u32, 1) << @intCast(extra[max_len - 1]));

    const Slot = struct { len: u8, value: V };
    const slots: [total]Slot = blk: {
        var s: [total]Slot = undefined;
        for (&s) |*slot| slot.* = .{ .len = 0, .value = undefined };
        for (codes) |c| {
            const b = codeBits(c.code);
            if (b.value == 0) continue;
            const z = b.len - (32 - @clz(b.value));
            const rest = b.len - z - 1;
            const suffix = b.value & ((@as(u32, 1) << @intCast(rest)) - 1);
            const spread = extra[z] - rest;
            const first = offsets[z] + (suffix << @intCast(spread));
            const count = @as(u32, 1) << @intCast(spread);
            for (first..first + count) |i| {
                if (s[i].len != 0) @compileError("VLC table is not prefix-free at code " ++ c.code);
                s[i] = .{ .len = b.len, .value = c.value };
            }
        }
        break :blk s;
    };

    return struct {
        pub const bits = max_len;

        /// Decode one code, or null for a bit pattern the table does not define.
        pub inline fn decode(r: *Reader) ?V {
            const word = r.peek(@intCast(max_len));
            const lz = @clz(word) - (32 - @as(u32, max_len));
            if (zero_code) |zc| {
                if (lz >= zc.len) {
                    r.skip(zc.len);
                    return zc.value;
                }
            }
            if (lz >= max_len) return null;
            const z: usize = lz;
            const shift: u5 = @intCast(max_len - z - 1 - extra[z]);
            const mask = (@as(u32, 1) << @intCast(extra[z])) - 1;
            const slot = slots[offsets[z] + ((word >> shift) & mask)];
            if (slot.len == 0) return null;
            r.skip(slot.len);
            return slot.value;
        }
    };
}

test "table decodes codes of different prefixes" {
    const T = Table(u8, &.{
        .{ .code = "1", .value = 1 },
        .{ .code = "011", .value = 2 },
        .{ .code = "010", .value = 3 },
        .{ .code = "0000 0001 000", .value = 34 },
    });
    var r = Reader.init(&.{ 0b1011_0100, 0b0000_0010, 0b0000_0000 });
    try std.testing.expectEqual(@as(?u8, 1), T.decode(&r));
    try std.testing.expectEqual(@as(?u8, 2), T.decode(&r));
    try std.testing.expectEqual(@as(?u8, 3), T.decode(&r));
    try std.testing.expectEqual(@as(?u8, 34), T.decode(&r));
    try std.testing.expectEqual(@as(?u8, null), T.decode(&r));

    const Z = Table(u8, &.{
        .{ .code = "00", .value = 7 },
        .{ .code = "01", .value = 8 },
        .{ .code = "1", .value = 9 },
    });
    var z = Reader.init(&.{0b0001_1000});
    try std.testing.expectEqual(@as(?u8, 7), Z.decode(&z));
    try std.testing.expectEqual(@as(?u8, 8), Z.decode(&z));
    try std.testing.expectEqual(@as(?u8, 9), Z.decode(&z));
}
