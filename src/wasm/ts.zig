//! MPEG transport stream demultiplexer for one programme: follows the PAT to
//! the first programme's PMT and picks its video stream, its main audio, its
//! audio description track and its DVB subtitles. Each one's PES payload goes
//! to `Sink`, flagging where each PES packet starts and giving its PTS and
//! DTS; the AD track's fade level (TS 101 154 annex E) is kept in `ad_fade`.

const std = @import("std");

pub const Codec = enum(u32) {
    none = 0,
    mpeg2_video = 1,
    h264 = 2,
    hevc = 3,
    mpeg_audio = 10,
    aac_adts = 11,
    aac_latm = 12,
    ac3 = 13,
    eac3 = 14,
    unknown = 99,
};

pub const Kind = enum { video, audio, ad, subtitle };

pub const Program = struct {
    video: Codec = .none,
    audio: Codec = .none,
    /// Audio description, or .none.
    ad: Codec = .none,
    /// The AD track is a complete mix to play instead of the main audio,
    /// rather than a description for the receiver to mix over it.
    ad_complete_mix: bool = false,
    subtitles: bool = false,
    composition_page: u16 = 0,
    ancillary_page: u16 = 0,
};

pub const Sink = struct {
    ctx: *anyopaque,
    /// `start` marks the first payload bytes of a PES packet; `pts`/`dts`
    /// are only given there.
    payload: *const fn (ctx: *anyopaque, kind: Kind, bytes: []const u8, start: bool, pts: ?f64, dts: ?f64) void,
    program: *const fn (ctx: *anyopaque, program: *const Program) void,
    discontinuity: *const fn (ctx: *anyopaque, kind: Kind) void,
};

const Section = struct {
    buf: [1024]u8 = undefined,
    len: usize = 0,
    want: usize = 0,
    active: bool = false,
};

const Pes = struct {
    pid: u16 = 0x1fff,
    codec: Codec = .none,
    header: [64]u8 = undefined,
    header_len: usize = 0,
    in_header: bool = false,
    started: bool = false,
    continuity: ?u4 = null,
    pending_start: bool = false,
    pending_pts: ?f64 = null,
    pending_dts: ?f64 = null,
};

pub const Demuxer = struct {
    sink: Sink,
    carry: [188]u8 = undefined,
    carry_len: usize = 0,
    pmt_pid: ?u16 = null,
    pat: Section = .{},
    pmt: Section = .{},
    pmt_version: ?u8 = null,
    video: Pes = .{},
    audio: Pes = .{},
    ad: Pes = .{},
    subtitle: Pes = .{},
    program_info: Program = .{},
    /// The AD track's latest fade byte: how far to lower the main audio
    /// while the description plays (0 = not at all, 0xff = silence).
    ad_fade: u8 = 0,

    packets: u64 = 0,
    continuity_errors: u32 = 0,

    pub fn init(sink: Sink) Demuxer {
        return .{ .sink = sink };
    }

    pub fn push(self: *Demuxer, bytes: []const u8) void {
        var data = bytes;
        if (self.carry_len != 0) {
            const need = 188 - self.carry_len;
            const n = @min(need, data.len);
            @memcpy(self.carry[self.carry_len..][0..n], data[0..n]);
            self.carry_len += n;
            data = data[n..];
            if (self.carry_len < 188) return;
            self.carry_len = 0;
            if (self.carry[0] == 0x47) {
                const whole = self.carry;
                self.packet(&whole);
            }
        }
        var i: usize = 0;
        while (i < data.len) {
            if (data[i] != 0x47) {
                i += 1;
                continue;
            }
            if (i + 188 > data.len) break;
            // Resync check: the next packet should also start with 0x47.
            if (i + 188 < data.len and data[i + 188] != 0x47) {
                i += 1;
                continue;
            }
            self.packet(data[i..][0..188]);
            i += 188;
        }
        if (i < data.len) {
            const rest = data[i..];
            @memcpy(self.carry[0..rest.len], rest);
            self.carry_len = rest.len;
        }
    }

    fn packet(self: *Demuxer, p: *const [188]u8) void {
        self.packets += 1;
        if (p[1] & 0x80 != 0) return; // transport_error_indicator
        const pusi = p[1] & 0x40 != 0;
        const pid: u16 = (@as(u16, p[1] & 0x1f) << 8) | p[2];
        const afc = (p[3] >> 4) & 3;
        const cc: u4 = @intCast(p[3] & 0x0f);
        if (afc & 1 == 0) return; // no payload
        var start: usize = 4;
        if (afc == 3) start += 1 + @as(usize, p[4]);
        if (start >= 188) return;
        const payload = p[start..];

        if (pid == 0) {
            self.section(&self.pat, payload, pusi, true);
        } else if (self.pmt_pid != null and pid == self.pmt_pid.?) {
            self.section(&self.pmt, payload, pusi, false);
        } else if (pid == self.video.pid) {
            self.pes(&self.video, .video, payload, pusi, cc);
        } else if (pid == self.audio.pid) {
            self.pes(&self.audio, .audio, payload, pusi, cc);
        } else if (pid == self.ad.pid) {
            self.pes(&self.ad, .ad, payload, pusi, cc);
        } else if (pid == self.subtitle.pid) {
            self.pes(&self.subtitle, .subtitle, payload, pusi, cc);
        }
    }

    // ---- PSI ------------------------------------------------------------

    fn section(self: *Demuxer, s: *Section, payload: []const u8, pusi: bool, is_pat: bool) void {
        var data = payload;
        if (pusi) {
            const pointer = data[0];
            if (1 + @as(usize, pointer) > data.len) return;
            if (s.active) self.appendSection(s, data[1 .. 1 + pointer], is_pat);
            data = data[1 + pointer ..];
            s.active = true;
            s.len = 0;
            s.want = 0;
        }
        if (s.active) self.appendSection(s, data, is_pat);
    }

    fn appendSection(self: *Demuxer, s: *Section, data: []const u8, is_pat: bool) void {
        const n = @min(data.len, s.buf.len - s.len);
        @memcpy(s.buf[s.len..][0..n], data[0..n]);
        s.len += n;
        if (s.want == 0 and s.len >= 3) {
            if (s.buf[0] == 0xff) {
                s.active = false;
                return;
            }
            s.want = 3 + ((@as(usize, s.buf[1] & 0x0f) << 8) | s.buf[2]);
            if (s.want > s.buf.len or s.want < 12) {
                s.active = false;
                return;
            }
        }
        if (s.want != 0 and s.len >= s.want) {
            s.active = false;
            const sec = s.buf[0..s.want];
            if (crc32(sec) != 0) return;
            if (is_pat) self.parsePat(sec) else self.parsePmt(sec);
        }
    }

    fn parsePat(self: *Demuxer, sec: []const u8) void {
        if (sec[0] != 0x00) return;
        var i: usize = 8;
        while (i + 4 <= sec.len - 4) : (i += 4) {
            const program = (@as(u16, sec[i]) << 8) | sec[i + 1];
            const pid = (@as(u16, sec[i + 2] & 0x1f) << 8) | sec[i + 3];
            if (program == 0) continue;
            if (self.pmt_pid == null or self.pmt_pid.? != pid) {
                self.pmt_pid = pid;
                self.pmt_version = null;
            }
            return;
        }
    }

    fn parsePmt(self: *Demuxer, sec: []const u8) void {
        if (sec[0] != 0x02) return;
        const version = (sec[5] >> 1) & 0x1f;
        if (self.pmt_version != null and self.pmt_version.? == version) return;
        self.pmt_version = version;

        const info_len = (@as(usize, sec[10] & 0x0f) << 8) | sec[11];
        var i: usize = 12 + info_len;
        const end = sec.len - 4;

        const Candidate = struct { pid: u16 = 0x1fff, codec: Codec = .none, score: i32 = -1, complete_mix: bool = false };
        var video = Candidate{};
        var main = Candidate{};
        var described = [_]Candidate{.{}} ** 4;
        var described_count: usize = 0;
        var program = Program{};
        var subtitle_pid: u16 = 0x1fff;

        while (i + 5 <= end) {
            const stream_type = sec[i];
            const pid = (@as(u16, sec[i + 1] & 0x1f) << 8) | sec[i + 2];
            const es_len = (@as(usize, sec[i + 3] & 0x0f) << 8) | sec[i + 4];
            const desc = sec[@min(i + 5, end)..@min(i + 5 + es_len, end)];
            i += 5 + es_len;

            var codec: Codec = switch (stream_type) {
                0x01, 0x02 => .mpeg2_video,
                0x1b => .h264,
                0x24 => .hevc,
                0x03, 0x04 => .mpeg_audio,
                0x0f => .aac_adts,
                0x11 => .aac_latm,
                0x81 => .ac3,
                0x87 => .eac3,
                else => .none,
            };
            var is_described = false;
            var hearing_impaired = false;
            var complete_mix = false;
            var pages: ?[2]u16 = null;
            var d: usize = 0;
            while (d + 2 <= desc.len) {
                const tag = desc[d];
                const len = desc[d + 1];
                const body = desc[d + 2 .. @min(d + 2 + len, desc.len)];
                switch (tag) {
                    0x6a => if (stream_type == 0x06) {
                        codec = .ac3;
                    },
                    0x7a => if (stream_type == 0x06) {
                        codec = .eac3;
                    },
                    0x0a => if (body.len >= 4) {
                        if (body[3] == 3) is_described = true; // visually impaired commentary
                        if (body[3] == 2) hearing_impaired = true;
                    },
                    0x7f => if (body.len >= 2 and body[0] == 0x06) {
                        // supplementary_audio_descriptor
                        if ((body[1] >> 2) & 0x1f == 1) is_described = true;
                        complete_mix = body[1] & 0x80 != 0;
                    },
                    0x59 => if (stream_type == 0x06 and body.len >= 8 and pages == null) {
                        const kind = body[3];
                        if ((kind >= 0x10 and kind <= 0x14) or (kind >= 0x20 and kind <= 0x24)) {
                            pages = .{ (@as(u16, body[4]) << 8) | body[5], (@as(u16, body[6]) << 8) | body[7] };
                        }
                    },
                    else => {},
                }
                d += 2 + len;
            }

            if (pages) |p| {
                if (subtitle_pid == 0x1fff) {
                    subtitle_pid = pid;
                    program.subtitles = true;
                    program.composition_page = p[0];
                    program.ancillary_page = p[1];
                }
                continue;
            }
            switch (codec) {
                .mpeg2_video, .h264, .hevc => if (video.codec == .none) {
                    video = .{ .pid = pid, .codec = codec };
                },
                .mpeg_audio, .aac_adts, .aac_latm, .ac3, .eac3 => {
                    // Prefer a codec the browser player decodes everywhere.
                    const score: i32 = switch (codec) {
                        .mpeg_audio, .aac_latm, .aac_adts => 2,
                        else => 1,
                    };
                    if (is_described) {
                        if (described_count < described.len) {
                            described[described_count] = .{ .pid = pid, .codec = codec, .score = score, .complete_mix = complete_mix };
                            described_count += 1;
                        }
                    } else {
                        const main_score = score + @as(i32, if (hearing_impaired) -4 else 0);
                        if (main_score > main.score) main = .{ .pid = pid, .codec = codec, .score = main_score };
                    }
                },
                else => {},
            }
        }

        // Audio description: the described track in the main track's codec
        // family if there is one, otherwise the best decodable one.
        var ad = Candidate{};
        for (described[0..described_count]) |c| {
            const same = c.codec == main.codec;
            const rank = c.score + @as(i32, if (same) 4 else 0);
            if (rank > ad.score) ad = .{ .pid = c.pid, .codec = c.codec, .score = rank, .complete_mix = c.complete_mix };
        }
        // A programme whose only audio is described still needs sound.
        if (main.codec == .none and ad.codec != .none) {
            main = ad;
            ad = .{};
        }

        program.video = video.codec;
        program.audio = main.codec;
        program.ad = ad.codec;
        program.ad_complete_mix = ad.complete_mix;

        if (video.pid != self.video.pid) self.video = .{ .pid = video.pid };
        if (main.pid != self.audio.pid) self.audio = .{ .pid = main.pid };
        if (ad.pid != self.ad.pid) self.ad = .{ .pid = ad.pid };
        if (subtitle_pid != self.subtitle.pid) self.subtitle = .{ .pid = subtitle_pid };
        self.video.codec = video.codec;
        self.audio.codec = main.codec;
        self.ad.codec = ad.codec;
        self.program_info = program;
        self.sink.program(self.sink.ctx, &self.program_info);
    }

    // ---- PES ------------------------------------------------------------

    fn pes(self: *Demuxer, st: *Pes, kind: Kind, payload: []const u8, pusi: bool, cc: u4) void {
        if (st.continuity) |last| {
            if (cc != last +% 1 and cc != last) {
                self.continuity_errors += 1;
                self.sink.discontinuity(self.sink.ctx, kind);
            } else if (cc == last) return; // duplicate packet
        }
        st.continuity = cc;

        var data = payload;
        if (pusi) {
            st.in_header = true;
            st.header_len = 0;
            st.started = true;
        }
        if (!st.started) return;
        if (st.in_header) {
            const n = @min(data.len, st.header.len - st.header_len);
            @memcpy(st.header[st.header_len..][0..n], data[0..n]);
            const before = st.header_len;
            st.header_len += n;
            if (st.header_len < 9) return;
            const h = st.header[0..st.header_len];
            if (h[0] != 0 or h[1] != 0 or h[2] != 1) {
                st.started = false;
                return;
            }
            const total = 9 + @as(usize, h[8]);
            if (total > st.header.len) {
                st.started = false;
                return;
            }
            if (st.header_len < total) return;
            st.in_header = false;
            st.pending_start = true;
            st.pending_pts = if (h[7] & 0x80 != 0 and total >= 14) readPts(h[9..14]) else null;
            st.pending_dts = if (h[7] & 0xc0 == 0xc0 and total >= 19) readPts(h[14..19]) else st.pending_pts;
            if (kind == .ad) {
                if (adFade(h[0..total])) |fade| self.ad_fade = fade;
            }
            data = data[total - before ..];
        }
        if (data.len == 0) return;
        const start = st.pending_start;
        const pts = st.pending_pts;
        const dts = st.pending_dts;
        st.pending_start = false;
        st.pending_pts = null;
        st.pending_dts = null;
        self.sink.payload(self.sink.ctx, kind, data, start, pts, dts);
    }
};

/// The AD_fade_byte of an audio description PES header's private data
/// ("DTGAD" descriptor, ETSI TS 101 154 annex E), if present.
fn adFade(header: []const u8) ?u8 {
    if (header.len < 9) return null;
    const flags = header[7];
    var o: usize = 9;
    if (flags & 0x80 != 0) o += 5; // PTS
    if (flags & 0x40 != 0) o += 5; // DTS
    if (flags & 0x20 != 0) o += 6; // ESCR
    if (flags & 0x10 != 0) o += 3; // ES rate
    if (flags & 0x08 != 0) o += 1; // DSM trick mode
    if (flags & 0x04 != 0) o += 1; // additional copy info
    if (flags & 0x02 != 0) o += 2; // previous PES CRC
    if (flags & 0x01 == 0 or o >= header.len) return null;
    const extension = header[o];
    o += 1;
    if (extension & 0x80 == 0 or o + 16 > header.len) return null; // PES_private_data
    const data = header[o..][0..16];
    if (!std.mem.eql(u8, data[1..6], "DTGAD")) return null;
    return data[7];
}

fn readPts(b: []const u8) f64 {
    const v: u64 = (@as(u64, (b[0] >> 1) & 7) << 30) |
        (@as(u64, b[1]) << 22) |
        (@as(u64, b[2] >> 1) << 15) |
        (@as(u64, b[3]) << 7) |
        (@as(u64, b[4]) >> 1);
    return @floatFromInt(v);
}

/// CRC-32/MPEG-2 over a whole section including its CRC: zero when intact.
fn crc32(data: []const u8) u32 {
    var crc: u32 = 0xffffffff;
    for (data) |byte| {
        crc ^= @as(u32, byte) << 24;
        for (0..8) |_| crc = if (crc & 0x80000000 != 0) (crc << 1) ^ 0x04c11db7 else crc << 1;
    }
    return crc;
}

test "AD fade byte from PES private data" {
    // PES header with PTS and PES_extension carrying the DTGAD descriptor.
    var h = [_]u8{ 0, 0, 1, 0xc0, 0, 0, 0x81, 0x81, 22, 0x21, 0, 1, 0, 1, 0x80 } ++ [_]u8{ 0xf8, 'D', 'T', 'G', 'A', 'D', '1', 0x40, 0x00 } ++ [_]u8{0xff} ** 7;
    try std.testing.expectEqual(@as(?u8, 0x40), adFade(&h));
    h[16] = 'X';
    try std.testing.expectEqual(@as(?u8, null), adFade(&h));
}

test "pts field decodes" {
    // PTS 0x1_2345_6789 split across the five-byte field.
    const v: u64 = 0x123456789;
    const b = [5]u8{
        @intCast(0x21 | ((v >> 29) & 0x0e)),
        @intCast((v >> 22) & 0xff),
        @intCast(((v >> 14) & 0xfe) | 1),
        @intCast((v >> 7) & 0xff),
        @intCast(((v << 1) & 0xfe) | 1),
    };
    try std.testing.expectEqual(@as(f64, @floatFromInt(v)), readPts(&b));
}
