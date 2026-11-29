//! AAC audio framing for the browser's decoder (WebCodecs): unwraps LATM/LOAS
//! (ISO/IEC 14496-3 1.7, used for HE-AAC on DVB-T2 HD services) and ADTS
//! into raw AAC frames plus the AudioSpecificConfig that describes them.
//! Nothing is decoded here; HE-AAC's SBR and parametric stereo are the
//! browser decoder's job.

const std = @import("std");
const Reader = @import("bits.zig").Reader;

pub const Config = struct {
    /// AudioSpecificConfig, as WebCodecs' `description`.
    asc: [32]u8 = undefined,
    asc_len: u8 = 0,
    /// Object type for the codec string: 2 (LC), 5 (HE-AAC) or 29 (HE-AAC v2).
    object_type: u8 = 2,
    /// Output sample rate (the SBR rate for HE-AAC).
    sample_rate: u32 = 48000,
    /// Core coder sample rate, which sets the frame duration.
    core_rate: u32 = 48000,
    channels: u8 = 2,

    pub fn bytes(self: *const Config) []const u8 {
        return self.asc[0..self.asc_len];
    }
};

pub const Sink = struct {
    ctx: *anyopaque,
    frame: *const fn (ctx: *anyopaque, config: *const Config, frame: []const u8, pts: f64) void,
};

pub const Framing = enum { latm, adts };

const rates = [_]u32{ 96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350 };

const Mark = struct { offset: u64, pts: f64 };

pub const Parser = struct {
    framing: Framing,
    sink: Sink,
    buf: [16384]u8 = undefined,
    len: usize = 0,
    base: u64 = 0,
    marks: [16]Mark = undefined,
    mark_count: usize = 0,
    config: ?Config = null,
    latm: ?StreamMux = null,
    next_pts: f64 = -1,
    payload: [8192]u8 = undefined,

    frames_out: u32 = 0,
    errors: u32 = 0,

    pub fn init(framing: Framing, sink: Sink) Parser {
        return .{ .framing = framing, .sink = sink };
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
                // Nothing parseable in a full buffer: start again.
                self.base += self.len;
                self.len = 0;
            }
        }
    }

    /// The stream was interrupted: forget partial data.
    pub fn discontinuity(self: *Parser) void {
        self.base += self.len;
        self.len = 0;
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
        while (start + 9 <= self.len) {
            const b = self.buf[start..self.len];
            const length: ?usize = switch (self.framing) {
                .latm => if (b[0] == 0x56 and b[1] & 0xe0 == 0xe0) 3 + ((@as(usize, b[1] & 0x1f) << 8) | b[2]) else null,
                .adts => if (b[0] == 0xff and b[1] & 0xf6 == 0xf0) ((@as(usize, b[3] & 0x03) << 11) | (@as(usize, b[4]) << 3) | (b[5] >> 5)) else null,
            };
            const len = length orelse {
                start += 1;
                continue;
            };
            if (len < 7) {
                start += 1;
                continue;
            }
            if (start + len > self.len) break;
            const pts = self.takePts(self.base + start);
            const ok = switch (self.framing) {
                .latm => self.latmFrame(b[3..len], pts),
                .adts => self.adtsFrame(b[0..len], pts),
            };
            if (!ok) self.errors += 1;
            start += len;
        }
        std.mem.copyForwards(u8, self.buf[0 .. self.len - start], self.buf[start..self.len]);
        self.len -= start;
        self.base += start;
    }

    fn emit(self: *Parser, data: []const u8, pts_in: f64) void {
        const config = &(self.config orelse return);
        var pts = pts_in;
        if (pts < 0) pts = self.next_pts;
        if (pts < 0) return;
        self.next_pts = @mod(pts + 1024.0 * 90000.0 / @as(f64, @floatFromInt(config.core_rate)), 8589934592.0);
        self.frames_out += 1;
        self.sink.frame(self.sink.ctx, config, data, pts);
    }

    // ---- ADTS -------------------------------------------------------------

    fn adtsFrame(self: *Parser, frame: []const u8, pts: f64) bool {
        var r = Reader.init(frame);
        r.skip(15);
        const crc = r.read(1) == 0;
        const profile = r.read(2);
        const rate_index = r.read(4);
        r.skip(1);
        const channels = r.read(3);
        r.skip(4 + 13 + 11);
        const blocks = r.read(2);
        if (rate_index >= rates.len or channels == 0 or blocks != 0) return false;
        var config = Config{
            .object_type = @intCast(profile + 1),
            .sample_rate = rates[rate_index],
            .core_rate = rates[rate_index],
            .channels = @intCast(channels),
            .asc_len = 2,
        };
        // AudioSpecificConfig: object type (5), frequency index (4),
        // channel configuration (4), three zero GASpecificConfig flags.
        const asc: u16 = (@as(u16, @intCast(profile + 1)) << 11) | (@as(u16, @intCast(rate_index)) << 7) | (@as(u16, @intCast(channels)) << 3);
        config.asc[0] = @intCast(asc >> 8);
        config.asc[1] = @intCast(asc & 0xff);
        self.config = config;
        const header: usize = if (crc) 9 else 7;
        if (frame.len <= header) return false;
        self.emit(frame[header..], pts);
        return true;
    }

    // ---- LATM -------------------------------------------------------------

    /// One AudioMuxElement(muxConfigPresent = 1).
    fn latmFrame(self: *Parser, element: []const u8, pts: f64) bool {
        var r = Reader.init(element);
        const same_mux = r.flag();
        const mux = if (same_mux) (self.latm orelse return false) else (parseStreamMuxConfig(&r) orelse return false);
        if (!same_mux) {
            self.latm = mux;
            self.config = mux.config;
        }
        if (mux.version_a != 0) return false;
        var sub: u32 = 0;
        while (sub <= mux.sub_frames) : (sub += 1) {
            // PayloadLengthInfo for frameLengthType 0.
            var length: usize = 0;
            while (true) {
                const v = r.read(8);
                length += v;
                if (v != 255) break;
            }
            if (r.overrun() or length > self.payload.len) return false;
            for (0..length) |i| self.payload[i] = @intCast(r.read(8));
            if (r.overrun()) return false;
            self.emit(self.payload[0..length], if (sub == 0) pts else -1);
        }
        return true;
    }
};

const StreamMux = struct {
    version_a: u1,
    sub_frames: u32,
    config: Config,
};

fn latmValue(r: *Reader) u32 {
    const bytes = r.read(2);
    var value: u32 = 0;
    var i: u32 = 0;
    while (i <= bytes) : (i += 1) value = (value << 8) | r.read(8);
    return value;
}

fn parseStreamMuxConfig(r: *Reader) ?StreamMux {
    const version = r.read(1);
    const version_a: u1 = if (version == 1) @intCast(r.read(1)) else 0;
    if (version_a != 0) return null;
    if (version == 1) _ = latmValue(r); // taraBufferFullness
    const same_time_framing = r.flag();
    const sub_frames = r.read(6);
    const programs = r.read(4);
    const layers = r.read(3);
    // DVB carries one programme with one layer.
    if (programs != 0 or layers != 0 or !same_time_framing) return null;

    var config: Config = undefined;
    if (version == 0) {
        config = parseAsc(r) orelse return null;
    } else {
        const length = latmValue(r);
        const before = r.pos;
        config = parseAsc(r) orelse return null;
        const used = r.pos - before;
        if (length < used) return null;
        r.skip(length - used);
    }
    const frame_length_type = r.read(3);
    if (frame_length_type != 0) return null;
    r.skip(8); // latmBufferFullness
    if (r.flag()) { // otherDataPresent: not used by broadcasters
        if (version == 1) {
            _ = latmValue(r);
        } else {
            while (true) {
                const escape = r.flag();
                r.skip(8);
                if (!escape) break;
            }
        }
    }
    if (r.flag()) r.skip(8); // crcCheckSum
    if (r.overrun()) return null;
    return .{ .version_a = version_a, .sub_frames = sub_frames, .config = config };
}

fn objectType(r: *Reader) u32 {
    const t = r.read(5);
    return if (t == 31) 32 + r.read(6) else t;
}

fn rate(r: *Reader) ?u32 {
    const index = r.read(4);
    if (index == 15) return r.read(24);
    return if (index < rates.len) rates[index] else null;
}

/// Parse an AudioSpecificConfig and keep a byte-aligned copy of its bits.
pub fn parseAsc(r: *Reader) ?Config {
    const start = r.pos;
    var config = Config{};
    var object = objectType(r);
    config.core_rate = rate(r) orelse return null;
    config.sample_rate = config.core_rate;
    const channel_config = r.read(4);
    config.channels = @intCast(channel_config);
    config.object_type = 2;
    if (object == 5 or object == 29) {
        config.object_type = @intCast(object);
        config.sample_rate = rate(r) orelse return null;
        object = objectType(r);
        if (object == 22) _ = r.read(4);
    }
    if (object != 2) return null; // only AAC-LC cores are broadcast
    // GASpecificConfig
    _ = r.read(1); // frameLengthFlag (960-sample frames: not broadcast)
    if (r.flag()) r.skip(14); // dependsOnCoreCoder: coreCoderDelay
    const extension = r.flag();
    if (channel_config == 0) return null; // program_config_element: not broadcast
    if (extension) _ = r.read(1); // extensionFlag3
    if (r.overrun()) return null;

    if (config.object_type == 29) config.channels = 2;
    const bits = r.pos - start;
    if (bits > config.asc.len * 8) return null;
    var copy = Reader{ .data = r.data, .pos = start };
    var i: usize = 0;
    var left = bits;
    @memset(&config.asc, 0);
    while (left > 0) : (i += 1) {
        const n: u6 = @intCast(@min(left, 8));
        config.asc[i] = @intCast(copy.read(n) << @intCast(8 - @as(u32, n)));
        left -= n;
    }
    config.asc_len = @intCast(i);
    return config;
}

test "HE-AAC AudioSpecificConfig with explicit SBR" {
    // object 5, 24 kHz core (index 6), stereo, SBR to 48 kHz (index 3), core AAC-LC.
    var w = BitWriter{};
    w.put(5, 5);
    w.put(6, 4);
    w.put(2, 4);
    w.put(3, 4);
    w.put(2, 5);
    w.put(0, 3);
    var r = Reader.init(w.bytes());
    const config = parseAsc(&r) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 5), config.object_type);
    try std.testing.expectEqual(@as(u32, 24000), config.core_rate);
    try std.testing.expectEqual(@as(u32, 48000), config.sample_rate);
    try std.testing.expectEqual(@as(u8, 2), config.channels);
    try std.testing.expectEqual(@as(u8, 4), config.asc_len);
    try std.testing.expectEqualSlices(u8, w.bytes()[0..4], config.bytes());
}

test "LATM element with an unaligned AudioSpecificConfig" {
    var w = BitWriter{};
    w.put(0, 1); // useSameStreamMux = 0
    w.put(0, 1); // audioMuxVersion
    w.put(1, 1); // allStreamsSameTimeFraming
    w.put(0, 6); // numSubFrames
    w.put(0, 4); // numProgram
    w.put(0, 3); // numLayer
    w.put(2, 5); // AAC-LC
    w.put(3, 4); // 48 kHz
    w.put(2, 4); // stereo
    w.put(0, 3); // GASpecificConfig
    w.put(0, 3); // frameLengthType
    w.put(0xff, 8); // latmBufferFullness
    w.put(0, 1); // otherDataPresent
    w.put(0, 1); // crcCheckPresent
    w.put(3, 8); // payload length
    w.put(0xab, 8);
    w.put(0xcd, 8);
    w.put(0xef, 8);
    const Capture = struct {
        var got: [8]u8 = undefined;
        var len: usize = 0;
        fn frame(_: *anyopaque, _: *const Config, data: []const u8, _: f64) void {
            @memcpy(got[0..data.len], data);
            len = data.len;
        }
    };
    var dummy: u8 = 0;
    var p = Parser.init(.latm, .{ .ctx = &dummy, .frame = Capture.frame });
    try std.testing.expect(p.latmFrame(w.bytes(), 1000));
    try std.testing.expectEqualSlices(u8, &.{ 0xab, 0xcd, 0xef }, Capture.got[0..Capture.len]);
    try std.testing.expectEqual(@as(u32, 48000), p.config.?.sample_rate);
    try std.testing.expectEqualSlices(u8, &.{ 0x11, 0x90 }, p.config.?.bytes());
}

const BitWriter = struct {
    buf: [64]u8 = [_]u8{0} ** 64,
    bit: usize = 0,

    fn put(self: *BitWriter, value: u32, n: u5) void {
        var i: u5 = n;
        while (i > 0) {
            i -= 1;
            if ((value >> i) & 1 == 1) self.buf[self.bit / 8] |= @as(u8, 0x80) >> @intCast(self.bit % 8);
            self.bit += 1;
        }
    }

    fn bytes(self: *BitWriter) []const u8 {
        return self.buf[0 .. (self.bit + 7) / 8 + 1];
    }
};
