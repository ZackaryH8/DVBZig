//! Big-endian bit reader shared by the video and audio decoders.
//!
//! Reads past the end of the slice return zero bits instead of failing, so a
//! decoder can peek a full VLC word near the end of a unit; callers check
//! `overrun()` once a syntax element is complete.

const std = @import("std");

pub const Reader = struct {
    data: []const u8,
    /// Position in bits from the start of `data`.
    pos: usize = 0,

    pub fn init(data: []const u8) Reader {
        return .{ .data = data };
    }

    inline fn window(self: *const Reader) u32 {
        const byte = self.pos >> 3;
        var word: u64 = undefined;
        if (byte + 8 <= self.data.len) {
            word = std.mem.readInt(u64, self.data[byte..][0..8], .big);
        } else {
            word = 0;
            var i: usize = 0;
            while (i < 8) : (i += 1) {
                word <<= 8;
                if (byte + i < self.data.len) word |= self.data[byte + i];
            }
        }
        const shift: u6 = @intCast(self.pos & 7);
        return @truncate((word << shift) >> 32);
    }

    /// The next `n` bits (1...32) without consuming them.
    pub inline fn peek(self: *const Reader, n: u6) u32 {
        std.debug.assert(n >= 1 and n <= 32);
        const shift: u5 = @intCast(32 - @as(u32, n));
        return self.window() >> shift;
    }

    pub inline fn skip(self: *Reader, n: usize) void {
        self.pos += n;
    }

    pub inline fn read(self: *Reader, n: u6) u32 {
        const value = self.peek(n);
        self.pos += n;
        return value;
    }

    pub inline fn flag(self: *Reader) bool {
        return self.read(1) != 0;
    }

    pub fn alignToByte(self: *Reader) void {
        self.pos = (self.pos + 7) & ~@as(usize, 7);
    }

    pub fn bitsLeft(self: *const Reader) isize {
        return @as(isize, @intCast(self.data.len * 8)) - @as(isize, @intCast(self.pos));
    }

    pub fn overrun(self: *const Reader) bool {
        return self.pos > self.data.len * 8;
    }
};

test "reader peeks across bytes and pads with zeros" {
    var r = Reader.init(&.{ 0b1010_1100, 0b0101_0011, 0xff });
    try std.testing.expectEqual(@as(u32, 0b101), r.read(3));
    try std.testing.expectEqual(@as(u32, 0b0_1100_0101), r.read(9));
    try std.testing.expectEqual(@as(u32, 0b0011), r.read(4));
    try std.testing.expectEqual(@as(u32, 0xff00), r.peek(16));
    r.skip(16);
    try std.testing.expect(r.overrun());
}
