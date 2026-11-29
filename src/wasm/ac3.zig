//! AC-3 and E-AC-3 (Dolby Digital / Dolby Digital Plus) framing for the
//! browser's own decoder (WebCodecs), where it has one: PES payloads are cut
//! into sync frames (ETSI TS 102 366) and each is described with its sample
//! rate and channel count. Nothing is decoded here.

const std = @import("std");

pub const Frame = struct {
    data: []const u8,
    pts: f64,
    /// E-AC-3 rather than AC-3.
    enhanced: bool,
    sample_rate: u32,
    channels: u32,
};

pub const Sink = struct {
    ctx: *anyopaque,
    frame: *const fn (ctx: *anyopaque, frame: *const Frame) void,
};

const Mark = struct { offset: u64, pts: f64 };

const rates = [3]u32{ 48000, 44100, 32000 };
const bitrates_kbps = [19]u32{ 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384, 448, 512, 576, 640 };
/// Full-bandwidth channels for each audio coding mode.
const acmod_channels = [8]u32{ 2, 1, 2, 3, 3, 4, 4, 5 };

const Header = struct { length: usize, enhanced: bool, sample_rate: u32, channels: u32, samples: u32 };

fn parseHeader(b: []const u8) ?Header {
    if (b.len < 8 or b[0] != 0x0b or b[1] != 0x77) return null;
    const bsid = b[5] >> 3;
    if (bsid <= 10) {
        const fscod = b[4] >> 6;
        const frmsizecod = b[4] & 0x3f;
        if (fscod == 3 or frmsizecod >= 38) return null;
        const kbps = bitrates_kbps[frmsizecod >> 1];
        const words: usize = switch (fscod) {
            0 => kbps * 2,
            1 => kbps * 1000 * 1536 / 44100 / 16 + (frmsizecod & 1),
            else => kbps * 3,
        };
        const acmod = b[6] >> 5;
        // lfeon follows a variable number of mix-level bits.
        var bit: u32 = 3;
        if (acmod & 1 != 0 and acmod != 1) bit += 2; // cmixlev
        if (acmod & 4 != 0) bit += 2; // surmixlev
        if (acmod == 2) bit += 2; // dsurmod
        const lfe_bit = 8 * 6 + bit;
        const lfeon = (b[lfe_bit / 8] >> @intCast(7 - lfe_bit % 8)) & 1;
        return .{ .length = words * 2, .enhanced = false, .sample_rate = rates[fscod], .channels = acmod_channels[acmod] + lfeon, .samples = 1536 };
    }
    if (bsid >= 11 and bsid <= 16) {
        const words = ((@as(usize, b[2]) & 0x07) << 8 | b[3]) + 1;
        const fscod = b[4] >> 6;
        var rate: u32 = undefined;
        var blocks: u32 = 6;
        if (fscod == 3) {
            const fscod2 = (b[4] >> 4) & 3;
            if (fscod2 == 3) return null;
            rate = rates[fscod2] / 2;
        } else {
            rate = rates[fscod];
            blocks = ([4]u32{ 1, 2, 3, 6 })[(b[4] >> 4) & 3];
        }
        const acmod = (b[4] >> 1) & 7;
        const lfeon = b[4] & 1;
        return .{ .length = words * 2, .enhanced = true, .sample_rate = rate, .channels = acmod_channels[acmod] + lfeon, .samples = blocks * 256 };
    }
    return null;
}

pub const Parser = struct {
    sink: Sink,
    buf: [16384]u8 = undefined,
    len: usize = 0,
    base: u64 = 0,
    marks: [16]Mark = undefined,
    mark_count: usize = 0,
    next_pts: f64 = -1,
    frames_out: u32 = 0,

    pub fn init(sink: Sink) Parser {
        return .{ .sink = sink };
    }

    pub fn discontinuity(self: *Parser) void {
        self.base += self.len;
        self.len = 0;
    }

    pub fn push(self: *Parser, bytes: []const u8, pts: ?f64) void {
        if (pts) |p| {
            if (self.mark_count == self.marks.len) {
                std.mem.copyForwards(Mark, self.marks[0 .. self.marks.len - 1], self.marks[1..]);
                self.mark_count -= 1;
            }
            self.marks[self.mark_count] = .{ .offset = self.base + self.len, .pts = p };
            self.mark_count += 1;
        }
        var rest = bytes;
        while (rest.len != 0) {
            const n = @min(rest.len, self.buf.len - self.len);
            @memcpy(self.buf[self.len..][0..n], rest[0..n]);
            self.len += n;
            rest = rest[n..];
            self.drain();
            if (self.len == self.buf.len) {
                self.base += self.len;
                self.len = 0;
            }
        }
    }

    fn takePts(self: *Parser, offset: u64) f64 {
        var found: f64 = -1;
        var used: usize = 0;
        for (self.marks[0..self.mark_count]) |m| {
            if (m.offset > offset) break;
            found = m.pts;
            used += 1;
        }
        if (used != 0) {
            std.mem.copyForwards(Mark, self.marks[0 .. self.mark_count - used], self.marks[used..self.mark_count]);
            self.mark_count -= used;
        }
        return found;
    }

    fn drain(self: *Parser) void {
        var start: usize = 0;
        while (start + 8 <= self.len) {
            const header = parseHeader(self.buf[start..self.len]) orelse {
                start += 1;
                continue;
            };
            if (header.length < 8) {
                start += 1;
                continue;
            }
            if (start + header.length > self.len) break;
            var pts = self.takePts(self.base + start);
            if (pts < 0) pts = self.next_pts;
            if (pts >= 0) {
                self.next_pts = @mod(pts + @as(f64, @floatFromInt(header.samples)) * 90000.0 / @as(f64, @floatFromInt(header.sample_rate)), 8589934592.0);
                self.frames_out += 1;
                self.sink.frame(self.sink.ctx, &.{
                    .data = self.buf[start..][0..header.length],
                    .pts = pts,
                    .enhanced = header.enhanced,
                    .sample_rate = header.sample_rate,
                    .channels = header.channels,
                });
            }
            start += header.length;
        }
        std.mem.copyForwards(u8, self.buf[0 .. self.len - start], self.buf[start..self.len]);
        self.len -= start;
        self.base += start;
    }
};

test "AC-3 and E-AC-3 headers" {
    // AC-3, 48 kHz, 448 kb/s (frmsizecod 30), bsid 8, 3/2 + LFE.
    const ac3 = [_]u8{ 0x0b, 0x77, 0, 0, 0x1e, 0x40, 0xf9, 0x40, 0 };
    const a = parseHeader(&ac3) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1792), a.length);
    try std.testing.expectEqual(@as(u32, 6), a.channels);
    try std.testing.expect(!a.enhanced);
    // E-AC-3, 48 kHz, 6 blocks, 2/0, frame of 768 bytes.
    const eac3 = [_]u8{ 0x0b, 0x77, 0x01, 0x7f, 0x34, 0x80, 0, 0, 0 };
    const e = parseHeader(&eac3) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 768), e.length);
    try std.testing.expectEqual(@as(u32, 2), e.channels);
    try std.testing.expect(e.enhanced);
}
