//! MPEG-1 Audio Layer II decoder (ISO/IEC 11172-3), the audio of every DVB-T
//! SD service. Output is interleaved 32-bit float PCM, 1152 samples per
//! channel per frame, through `Sink`.

const std = @import("std");
const Reader = @import("bits.zig").Reader;
const window_half = @import("mpa_window.zig").half;

pub const Sink = struct {
    ctx: *anyopaque,
    /// `pcm` holds `frames * channels` interleaved samples in [-1, 1].
    audio: *const fn (ctx: *anyopaque, pcm: []const f32, frames: u32, channels: u32, rate: u32, pts: f64) void,
};

const bitrates_kbps = [15]u32{ 0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384 };
const sample_rates = [3]u32{ 44100, 48000, 32000 };

/// Quantisation classes (Table 3-B.4): number of steps, and for grouped
/// classes the codeword length for three samples.
const Class = struct { steps: u32, bits: u6, grouped: bool };
const classes = [17]Class{
    .{ .steps = 3, .bits = 5, .grouped = true },
    .{ .steps = 5, .bits = 7, .grouped = true },
    .{ .steps = 7, .bits = 3, .grouped = false },
    .{ .steps = 9, .bits = 10, .grouped = true },
    .{ .steps = 15, .bits = 4, .grouped = false },
    .{ .steps = 31, .bits = 5, .grouped = false },
    .{ .steps = 63, .bits = 6, .grouped = false },
    .{ .steps = 127, .bits = 7, .grouped = false },
    .{ .steps = 255, .bits = 8, .grouped = false },
    .{ .steps = 511, .bits = 9, .grouped = false },
    .{ .steps = 1023, .bits = 10, .grouped = false },
    .{ .steps = 2047, .bits = 11, .grouped = false },
    .{ .steps = 4095, .bits = 12, .grouped = false },
    .{ .steps = 8191, .bits = 13, .grouped = false },
    .{ .steps = 16383, .bits = 14, .grouped = false },
    .{ .steps = 32767, .bits = 15, .grouped = false },
    .{ .steps = 65535, .bits = 16, .grouped = false },
};

/// One row of an allocation table: allocation field width and the class for
/// each non-zero allocation value.
const Row = struct { nbal: u6, class: []const u8 };

const row_a0 = Row{ .nbal = 4, .class = &.{ 0, 2, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 } };
const row_a1 = Row{ .nbal = 4, .class = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 16 } };
const row_a2 = Row{ .nbal = 3, .class = &.{ 0, 1, 2, 3, 4, 5, 16 } };
const row_a3 = Row{ .nbal = 2, .class = &.{ 0, 1, 16 } };
const row_c0 = Row{ .nbal = 4, .class = &.{ 0, 1, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 } };
const row_c1 = Row{ .nbal = 3, .class = &.{ 0, 1, 3, 4, 5, 6, 7 } };

/// Tables 3-B.2a/b (30 subbands; B.2a uses the first 27) and 3-B.2c/d
/// (12 subbands; B.2c uses the first 8).
const table_ab = [_]Row{row_a0} ** 3 ++ [_]Row{row_a1} ** 8 ++ [_]Row{row_a2} ** 12 ++ [_]Row{row_a3} ** 7;
const table_cd = [_]Row{row_c0} ** 2 ++ [_]Row{row_c1} ** 10;

const scalefactors: [64]f32 = blk: {
    @setEvalBranchQuota(100000);
    var s: [64]f32 = undefined;
    for (0..63) |i| s[i] = @floatCast(std.math.pow(f64, 2.0, 1.0 - @as(f64, @floatFromInt(i)) / 3.0));
    s[63] = 0;
    break :blk s;
};

/// Synthesis window D[0...511] (Table 3-B.3).
const window: [512]f32 = blk: {
    var d: [512]f32 = undefined;
    for (0..257) |i| {
        const v: f32 = @as(f32, @floatFromInt(window_half[i])) / 65536.0;
        d[i] = v;
        if (i != 0) d[512 - i] = if (i % 64 != 0) -v else v;
    }
    break :blk d;
};

/// Matrixing coefficients N[i][k] = cos((16 + i)(2k + 1)pi / 64).
const matrix: [64][32]f32 = blk: {
    @setEvalBranchQuota(100000);
    var n: [64][32]f32 = undefined;
    for (0..64) |i| for (0..32) |k| {
        n[i][k] = @floatCast(@cos(@as(f64, @floatFromInt((16 + i) * (2 * k + 1))) * std.math.pi / 64.0));
    };
    break :blk n;
};

const F8 = @Vector(8, f32);

/// `matrix` by column, eight rows to a vector: matrix_columns[k][g] holds
/// N[8g ... 8g + 7][k].
const matrix_columns: [32][8]F8 = blk: {
    @setEvalBranchQuota(100000);
    var m: [32][8]F8 = undefined;
    for (0..32) |k| for (0..8) |g| {
        var lanes: [8]f32 = undefined;
        for (0..8) |lane| lanes[lane] = matrix[g * 8 + lane][k];
        m[k][g] = lanes;
    };
    break :blk m;
};

const Mark = struct { offset: u64, pts: f64 };

pub const Decoder = struct {
    sink: Sink,
    buf: [8192]u8 = undefined,
    len: usize = 0,
    base: u64 = 0,
    marks: [16]Mark = undefined,
    mark_count: usize = 0,
    synced: bool = false,
    next_pts: f64 = -1,

    v: [2][1024]f32 = std.mem.zeroes([2][1024]f32),
    v_offset: [2]usize = .{ 0, 0 },
    pcm: [1152 * 2]f32 = undefined,

    frames_out: u32 = 0,
    errors: u32 = 0,

    pub fn init(sink: Sink) Decoder {
        return .{ .sink = sink };
    }

    pub fn push(self: *Decoder, bytes: []const u8, pts: ?f64) void {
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
        }
    }

    fn consume(self: *Decoder, n: usize) void {
        std.mem.copyForwards(u8, self.buf[0 .. self.len - n], self.buf[n..self.len]);
        self.len -= n;
        self.base += n;
    }

    fn takePts(self: *Decoder, offset: u64) f64 {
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

    fn drain(self: *Decoder) void {
        var start: usize = 0;
        while (true) {
            // Find a header.
            while (start + 4 <= self.len) : (start += 1) {
                if (frameLength(self.buf[start..][0..4]) != null) break;
            }
            if (start + 4 > self.len) break;
            const len = frameLength(self.buf[start..][0..4]).?;
            if (start + len + (if (self.synced) @as(usize, 0) else 4) > self.len) break;
            if (!self.synced) {
                // Out of sync: trust a header only if another follows it.
                if (frameLength(self.buf[start + len ..][0..4]) == null) {
                    start += 1;
                    continue;
                }
                self.synced = true;
            }
            const pts = self.takePts(self.base + start);
            self.decodeFrame(self.buf[start..][0..len], pts);
            start += len;
            if (start + 4 <= self.len and frameLength(self.buf[start..][0..4]) == null) self.synced = false;
        }
        self.consume(@min(start, self.len));
    }

    fn decodeFrame(self: *Decoder, frame: []const u8, pts_in: f64) void {
        var r = Reader.init(frame);
        r.skip(15);
        const crc = r.read(1) == 0;
        const bitrate = bitrates_kbps[r.read(4)];
        const rate = sample_rates[r.read(2)];
        r.skip(2); // padding, private
        const mode = r.read(2);
        const mode_ext = r.read(2);
        r.skip(4); // copyright, original, emphasis
        if (crc) r.skip(16);

        const channels: usize = if (mode == 3) 1 else 2;
        const per_channel = bitrate / @as(u32, @intCast(channels));
        const which: u8 = if ((rate == 48000 and per_channel >= 56) or (per_channel >= 56 and per_channel <= 80))
            0
        else if (rate != 48000 and per_channel >= 96)
            1
        else if (rate != 32000 and per_channel <= 48)
            2
        else
            3;
        const sblimit: usize = ([4]usize{ 27, 30, 8, 12 })[which];
        const rows: []const Row = if (which < 2) &table_ab else &table_cd;
        const bound: usize = if (mode == 1) @min((mode_ext + 1) * 4, sblimit) else sblimit;

        var alloc = std.mem.zeroes([2][32]u8);
        for (0..sblimit) |sb| {
            const nbal = rows[sb].nbal;
            if (sb < bound) {
                for (0..channels) |ch| alloc[ch][sb] = @intCast(r.read(nbal));
            } else {
                const a: u8 = @intCast(r.read(nbal));
                alloc[0][sb] = a;
                alloc[1][sb] = a;
            }
        }
        var scfsi = std.mem.zeroes([2][32]u8);
        for (0..sblimit) |sb| for (0..channels) |ch| {
            if (alloc[ch][sb] != 0) scfsi[ch][sb] = @intCast(r.read(2));
        };
        var scf: [2][32][3]u8 = undefined;
        for (0..sblimit) |sb| for (0..channels) |ch| {
            if (alloc[ch][sb] == 0) continue;
            const s = &scf[ch][sb];
            switch (scfsi[ch][sb]) {
                0 => {
                    s[0] = @intCast(r.read(6));
                    s[1] = @intCast(r.read(6));
                    s[2] = @intCast(r.read(6));
                },
                1 => {
                    s[0] = @intCast(r.read(6));
                    s[1] = s[0];
                    s[2] = @intCast(r.read(6));
                },
                2 => {
                    s[0] = @intCast(r.read(6));
                    s[1] = s[0];
                    s[2] = s[0];
                },
                else => {
                    s[0] = @intCast(r.read(6));
                    s[1] = @intCast(r.read(6));
                    s[2] = s[1];
                },
            }
        };
        if (r.overrun()) {
            self.errors += 1;
            return;
        }

        var samples: [2][3][32]f32 = undefined;
        var shared: [3][32]f32 = undefined;
        for (0..12) |gr| {
            const part = gr >> 2;
            samples = std.mem.zeroes([2][3][32]f32);
            for (0..sblimit) |sb| {
                const joint = sb >= bound;
                for (0..channels) |ch| {
                    const a = alloc[ch][sb];
                    if (a == 0) continue;
                    var fraction: [3]f32 = undefined;
                    if (joint and ch == 1) {
                        // Above the bound both channels share one set of
                        // samples, each scaled by its own scalefactor.
                        for (0..3) |j| fraction[j] = shared[j][sb];
                    } else {
                        const class = classes[rows[sb].class[a - 1]];
                        var codes: [3]u32 = undefined;
                        if (class.grouped) {
                            var c = r.read(class.bits);
                            for (0..3) |j| {
                                codes[j] = c % class.steps;
                                c /= class.steps;
                            }
                        } else {
                            for (0..3) |j| codes[j] = r.read(class.bits);
                        }
                        const n: f32 = @floatFromInt(class.steps);
                        for (0..3) |j| fraction[j] = (2.0 * @as(f32, @floatFromInt(codes[j])) - (n - 1.0)) / n;
                        if (joint) for (0..3) |j| {
                            shared[j][sb] = fraction[j];
                        };
                    }
                    const sf = scalefactors[scf[ch][sb][part]];
                    for (0..3) |j| samples[ch][j][sb] = fraction[j] * sf;
                }
            }
            for (0..3) |j| for (0..channels) |ch| {
                self.synthesise(ch, &samples[ch][j], self.pcm[(gr * 3 + j) * 32 * channels + ch ..], channels);
            };
        }
        if (r.overrun()) self.errors += 1;

        var pts = pts_in;
        if (pts < 0) pts = self.next_pts;
        if (pts >= 0) self.next_pts = @mod(pts + 1152.0 * 90000.0 / @as(f64, @floatFromInt(rate)), 8589934592.0);
        self.frames_out += 1;
        self.sink.audio(self.sink.ctx, self.pcm[0 .. 1152 * channels], 1152, @intCast(channels), rate, pts);
    }

    /// Polyphase synthesis of 32 subband samples into 32 PCM samples.
    ///
    /// Vectorised across outputs, eight at a time: each lane still sums its
    /// terms in the same order as the scalar loops did, so the PCM is
    /// unchanged; the scalar version was a tenth of all SD decode time.
    fn synthesise(self: *Decoder, ch: usize, s: *const [32]f32, out: []f32, step: usize) void {
        const v = &self.v[ch];
        // Always a multiple of 64, so no run of 8 below wraps the ring.
        const off = (self.v_offset[ch] + 1024 - 64) & 1023;
        self.v_offset[ch] = off;
        std.debug.assert(off % 64 == 0);

        // Matrixing: v[off + i] = sum_k N[i][k] * s[k].
        var sums: [8]F8 = @splat(@splat(0));
        for (0..32) |k| {
            const sample: F8 = @splat(s[k]);
            inline for (0..8) |g| sums[g] += matrix_columns[k][g] * sample;
        }
        inline for (0..8) |g| v[off + g * 8 ..][0..8].* = sums[g];

        // Windowing: out[j] = sum_i D[64i + j] v[128i + j] + D[64i + 32 + j] v[128i + 96 + j].
        inline for (0..4) |jg| {
            const j = jg * 8;
            var acc: F8 = @splat(0);
            for (0..8) |i| {
                const near = (off + i * 128 + j) & 1023;
                const far = (off + i * 128 + 96 + j) & 1023;
                acc += @as(F8, window[i * 64 + j ..][0..8].*) * @as(F8, v[near..][0..8].*);
                acc += @as(F8, window[i * 64 + 32 + j ..][0..8].*) * @as(F8, v[far..][0..8].*);
            }
            const clamped: [8]f32 = std.math.clamp(acc, @as(F8, @splat(-1.0)), @as(F8, @splat(1.0)));
            inline for (0..8) |lane| out[(j + lane) * step] = clamped[lane];
        }
    }
};

/// Length of the Layer II frame whose header is `h`, or null if `h` is not a
/// valid MPEG-1 Layer II header.
fn frameLength(h: *const [4]u8) ?usize {
    if (h[0] != 0xff or h[1] & 0xfe != 0xfc) return null; // sync, ID=1, layer II
    const bitrate_index = h[2] >> 4;
    const rate_index = (h[2] >> 2) & 3;
    if (bitrate_index == 0 or bitrate_index == 15 or rate_index == 3) return null;
    const padding: usize = (h[2] >> 1) & 1;
    return 144 * 1000 * bitrates_kbps[bitrate_index] / sample_rates[rate_index] + padding;
}

test "frame length of a 48 kHz 256 kb/s header" {
    try std.testing.expectEqual(@as(?usize, 768), frameLength(&.{ 0xff, 0xfd, 0xc4, 0x00 }));
    try std.testing.expectEqual(@as(?usize, null), frameLength(&.{ 0xff, 0xfb, 0xc4, 0x00 }));
}
