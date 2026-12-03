//! H.264 access units for the browser's hardware decoder (WebCodecs). Nothing
//! is decoded here: PES payloads are gathered into access units (one per PES
//! packet, as DVB requires), and each unit is tagged with what the browser
//! needs to configure its decoder and to know where it may start: the
//! sequence parameter set's profile, level, picture size and scan type, and
//! whether the unit is a random access point. The picture timing SEI's
//! pic_struct says per picture whether to show it as fields: UK HD
//! broadcasters keep an interlace-capable SPS but code film and other
//! progressive material as frames with pic_struct 0.

const std = @import("std");
const Reader = @import("bits.zig").Reader;

pub const Sps = struct {
    profile: u8 = 0,
    constraints: u8 = 0,
    level: u8 = 0,
    width: u32 = 0,
    height: u32 = 0,
    /// Field-coded (interlaced) sequence.
    interlaced: bool = false,
    sar_num: u32 = 1,
    sar_den: u32 = 1,
    /// Picture timing SEIs carry pic_struct.
    pic_struct_present: bool = false,
    /// Picture timing SEIs start with cpb_removal_delay and dpb_output_delay.
    hrd_delays: bool = false,
    cpb_removal_delay_bits: u6 = 24,
    dpb_output_delay_bits: u6 = 24,
};

/// How a picture is to be shown.
pub const Scan = enum(u32) {
    progressive = 0,
    top_first = 1,
    bottom_first = 2,

    /// From the SPS alone, or refined by the picture's pic_struct (Table D-1).
    pub fn of(sps: *const Sps, pic_struct: ?u4) Scan {
        if (!sps.interlaced) return .progressive;
        return switch (pic_struct orelse return .top_first) {
            1, 3, 5 => .top_first,
            2, 4, 6 => .bottom_first,
            else => .progressive, // 0 frame, 7 frame doubling, 8 frame tripling
        };
    }
};

pub const Unit = struct {
    /// Annex B byte stream (start codes kept).
    data: []const u8,
    pts: f64,
    dts: f64,
    key: bool,
    sps: *const Sps,
    scan: Scan,
};

pub const Sink = struct {
    ctx: *anyopaque,
    unit: *const fn (ctx: *anyopaque, unit: *const Unit) void,
};

const max_unit_bytes = 4 * 1024 * 1024;

pub const Assembler = struct {
    allocator: std.mem.Allocator,
    sink: Sink,
    buf: std.ArrayList(u8) = .empty,
    pts: f64 = -1,
    dts: f64 = -1,
    active: bool = false,
    sps: ?Sps = null,

    units_out: u32 = 0,
    keys_out: u32 = 0,

    pub fn init(allocator: std.mem.Allocator, sink: Sink) Assembler {
        return .{ .allocator = allocator, .sink = sink };
    }

    pub fn deinit(self: *Assembler) void {
        self.buf.deinit(self.allocator);
    }

    pub fn push(self: *Assembler, bytes: []const u8, start: bool, pts: ?f64, dts: ?f64) void {
        if (start) {
            self.flush();
            self.active = true;
            self.pts = pts orelse -1;
            self.dts = dts orelse self.pts;
        }
        if (!self.active) return;
        if (self.buf.items.len + bytes.len > max_unit_bytes) {
            self.buf.clearRetainingCapacity();
            self.active = false;
            return;
        }
        self.buf.appendSlice(self.allocator, bytes) catch {
            self.buf.clearRetainingCapacity();
            self.active = false;
        };
    }

    /// Emit the access unit gathered so far.
    pub fn flush(self: *Assembler) void {
        defer {
            self.buf.clearRetainingCapacity();
            self.active = false;
        }
        if (!self.active or self.buf.items.len == 0) return;
        const data = self.buf.items;

        var idr = false;
        var recovery = false;
        var has_sps = false;
        var intra_slice = false;
        var first_slice = true;
        var pic_struct: ?u4 = null;
        var it = NalIterator{ .data = data };
        while (it.next()) |nal| {
            if (nal.len == 0) continue;
            switch (nal[0] & 0x1f) {
                7 => if (parseSps(nal)) |sps| {
                    self.sps = sps;
                    has_sps = true;
                },
                5 => idr = true,
                6 => {
                    if (nal.len > 1 and nal[1] == 6) recovery = true; // first SEI message is a recovery point
                    if (self.sps) |*sps| {
                        if (sps.pic_struct_present) pic_struct = picStruct(nal, sps) orelse pic_struct;
                    }
                },
                1 => if (first_slice) {
                    first_slice = false;
                    var r = Reader.init(unescape(nal[1..@min(nal.len, 16)], &slice_scratch));
                    _ = ue(&r); // first_mb_in_slice
                    const slice_type = ue(&r);
                    intra_slice = slice_type % 5 == 2;
                },
                else => {},
            }
        }
        const sps = &(self.sps orelse return);
        const key = idr or recovery or (has_sps and intra_slice);
        self.units_out += 1;
        if (key) self.keys_out += 1;
        self.sink.unit(self.sink.ctx, &.{ .data = data, .pts = self.pts, .dts = self.dts, .key = key, .sps = sps, .scan = Scan.of(sps, pic_struct) });
    }
};

var slice_scratch: [16]u8 = undefined;
var sps_scratch: [512]u8 = undefined;
var sei_scratch: [256]u8 = undefined;

/// pic_struct from an SEI NAL's picture timing message (D.1.3), if it has one.
fn picStruct(nal: []const u8, sps: *const Sps) ?u4 {
    const rbsp = unescape(nal[1..], &sei_scratch);
    var at: usize = 0;
    while (at + 2 <= rbsp.len and rbsp[at] != 0x80) { // 0x80: rbsp trailing bits
        var payload_type: usize = 0;
        while (at < rbsp.len and rbsp[at] == 0xff) : (at += 1) payload_type += 255;
        if (at >= rbsp.len) return null;
        payload_type += rbsp[at];
        at += 1;
        var size: usize = 0;
        while (at < rbsp.len and rbsp[at] == 0xff) : (at += 1) size += 255;
        if (at >= rbsp.len) return null;
        size += rbsp[at];
        at += 1;
        if (at + size > rbsp.len) return null;
        if (payload_type == 1) {
            var r = Reader.init(rbsp[at .. at + size]);
            if (sps.hrd_delays) {
                r.skip(sps.cpb_removal_delay_bits);
                r.skip(sps.dpb_output_delay_bits);
            }
            const value = r.read(4);
            if (r.overrun()) return null;
            return @intCast(value);
        }
        at += size;
    }
    return null;
}

/// hrd_parameters() (E.1.2); returns the cpb_removal_delay and dpb_output_delay lengths.
fn skipHrd(r: *Reader) [2]u6 {
    const cpb_count = ue(r) + 1;
    _ = r.read(8); // bit_rate_scale, cpb_size_scale
    for (0..@min(cpb_count, 32)) |_| {
        _ = ue(r); // bit_rate_value_minus1
        _ = ue(r); // cpb_size_value_minus1
        _ = r.read(1); // cbr_flag
    }
    _ = r.read(5); // initial_cpb_removal_delay_length_minus1
    const cpb: u6 = @intCast(r.read(5) + 1);
    const dpb: u6 = @intCast(r.read(5) + 1);
    _ = r.read(5); // time_offset_length
    return .{ cpb, dpb };
}

const NalIterator = struct {
    data: []const u8,
    pos: usize = 0,

    /// The next NAL unit's bytes (header included, start code excluded).
    fn next(self: *NalIterator) ?[]const u8 {
        const begin = findStart(self.data, self.pos) orelse return null;
        const end = findStart(self.data, begin) orelse self.data.len;
        var stop = if (end == self.data.len) end else end - 3;
        self.pos = stop;
        // A four-byte start code leaves a trailing zero on the previous NAL.
        while (stop > begin and self.data[stop - 1] == 0) stop -= 1;
        return self.data[begin..stop];
    }

    /// Index just after the next 00 00 01 at or after `from`.
    fn findStart(data: []const u8, from: usize) ?usize {
        var i = from;
        while (i + 3 <= data.len) : (i += 1) {
            if (data[i] == 0 and data[i + 1] == 0 and data[i + 2] == 1) return i + 3;
        }
        return null;
    }
};

/// Drop emulation-prevention bytes (00 00 03 -> 00 00) into `out`.
fn unescape(nal: []const u8, out: []u8) []const u8 {
    var n: usize = 0;
    var zeros: usize = 0;
    for (nal) |b| {
        if (n == out.len) break;
        if (zeros >= 2 and b == 3) {
            zeros = 0;
            continue;
        }
        zeros = if (b == 0) zeros + 1 else 0;
        out[n] = b;
        n += 1;
    }
    return out[0..n];
}

fn ue(r: *Reader) u32 {
    var zeros: u6 = 0;
    while (r.read(1) == 0) {
        zeros += 1;
        if (zeros > 31 or r.overrun()) return 0;
    }
    if (zeros == 0) return 0;
    return (@as(u32, 1) << @intCast(zeros)) - 1 + r.read(zeros);
}

fn se(r: *Reader) i32 {
    const v = ue(r);
    const magnitude: i32 = @intCast((v + 1) / 2);
    return if (v & 1 == 1) magnitude else -magnitude;
}

/// Table E-1 sample aspect ratios.
const sar_table = [_][2]u16{
    .{ 1, 1 },   .{ 1, 1 },   .{ 12, 11 }, .{ 10, 11 }, .{ 16, 11 },  .{ 40, 33 }, .{ 24, 11 }, .{ 20, 11 }, .{ 32, 11 },
    .{ 80, 33 }, .{ 18, 11 }, .{ 15, 11 }, .{ 64, 33 }, .{ 160, 99 }, .{ 4, 3 },   .{ 3, 2 },   .{ 2, 1 },
};

pub fn parseSps(nal: []const u8) ?Sps {
    if (nal.len < 4) return null;
    const rbsp = unescape(nal[1..], &sps_scratch);
    var r = Reader.init(rbsp);
    var sps = Sps{};
    sps.profile = @intCast(r.read(8));
    sps.constraints = @intCast(r.read(8));
    sps.level = @intCast(r.read(8));
    _ = ue(&r); // seq_parameter_set_id
    var chroma_format: u32 = 1;
    switch (sps.profile) {
        100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135 => {
            chroma_format = ue(&r);
            if (chroma_format == 3) _ = r.read(1);
            _ = ue(&r); // bit_depth_luma_minus8
            _ = ue(&r); // bit_depth_chroma_minus8
            _ = r.read(1); // qpprime_y_zero_transform_bypass_flag
            if (r.flag()) {
                const lists: usize = if (chroma_format != 3) 8 else 12;
                for (0..lists) |i| {
                    if (!r.flag()) continue;
                    const size: usize = if (i < 6) 16 else 64;
                    var last: i32 = 8;
                    var next: i32 = 8;
                    for (0..size) |_| {
                        if (next != 0) next = @mod(last + se(&r) + 256, 256);
                        if (next != 0) last = next;
                    }
                }
            }
        },
        else => {},
    }
    _ = ue(&r); // log2_max_frame_num_minus4
    switch (ue(&r)) { // pic_order_cnt_type
        0 => _ = ue(&r),
        1 => {
            _ = r.read(1);
            _ = se(&r);
            _ = se(&r);
            const cycle = ue(&r);
            if (cycle > 255) return null;
            for (0..cycle) |_| _ = se(&r);
        },
        else => {},
    }
    _ = ue(&r); // max_num_ref_frames
    _ = r.read(1); // gaps_in_frame_num_value_allowed_flag
    const width_mbs = ue(&r) + 1;
    const height_units = ue(&r) + 1;
    const frame_mbs_only = r.flag();
    if (!frame_mbs_only) _ = r.read(1); // mb_adaptive_frame_field_flag
    _ = r.read(1); // direct_8x8_inference_flag
    var crop = [4]u32{ 0, 0, 0, 0 };
    if (r.flag()) {
        for (&crop) |*c| c.* = ue(&r);
    }
    if (r.overrun()) return null;
    if (r.flag()) vui: { // vui_parameters_present
        if (r.flag()) { // aspect_ratio_info_present
            const idc = r.read(8);
            if (idc == 255) {
                sps.sar_num = r.read(16);
                sps.sar_den = r.read(16);
            } else if (idc < sar_table.len) {
                sps.sar_num = sar_table[idc][0];
                sps.sar_den = sar_table[idc][1];
            }
            if (r.overrun()) return null;
        }
        if (r.flag()) _ = r.read(1); // overscan_info_present, overscan_appropriate
        if (r.flag()) { // video_signal_type_present
            _ = r.read(4); // video_format, video_full_range
            if (r.flag()) _ = r.read(24); // colour description
        }
        if (r.flag()) { // chroma_loc_info_present
            _ = ue(&r);
            _ = ue(&r);
        }
        if (r.flag()) { // timing_info_present
            _ = r.read(32);
            _ = r.read(32);
            _ = r.read(1);
        }
        const nal_hrd = r.flag();
        if (nal_hrd) {
            const lengths = skipHrd(&r);
            sps.cpb_removal_delay_bits = lengths[0];
            sps.dpb_output_delay_bits = lengths[1];
        }
        const vcl_hrd = r.flag();
        if (vcl_hrd) {
            const lengths = skipHrd(&r);
            sps.cpb_removal_delay_bits = lengths[0];
            sps.dpb_output_delay_bits = lengths[1];
        }
        if (nal_hrd or vcl_hrd) _ = r.read(1); // low_delay_hrd_flag
        if (r.overrun()) {
            // A VUI cut short still gave the aspect ratio; just no pic_struct.
            sps.hrd_delays = false;
            break :vui;
        }
        sps.hrd_delays = nal_hrd or vcl_hrd;
        sps.pic_struct_present = r.flag();
    }
    const frame_factor: u32 = if (frame_mbs_only) 1 else 2;
    const crop_x: u32 = if (chroma_format == 0 or chroma_format == 3) 1 else 2;
    const crop_y: u32 = (if (chroma_format == 1) @as(u32, 2) else 1) * frame_factor;
    sps.width = width_mbs * 16 -| crop_x * (crop[0] + crop[1]);
    sps.height = height_units * 16 * frame_factor -| crop_y * (crop[2] + crop[3]);
    sps.interlaced = !frame_mbs_only;
    if (sps.sar_num == 0 or sps.sar_den == 0) {
        sps.sar_num = 1;
        sps.sar_den = 1;
    }
    return sps;
}

test "SPS of an x264 1080i High profile stream" {
    const nal = [_]u8{ 0x67, 0x64, 0x00, 0x28, 0xac, 0xd9, 0x40, 0x78, 0x04, 0x4f, 0xde, 0x02, 0x20, 0x00, 0x00, 0x03, 0x00, 0x20, 0x00, 0x00, 0x06, 0x43, 0xe2, 0xc5, 0xb2, 0xc0 };
    const sps = parseSps(&nal) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 100), sps.profile);
    try std.testing.expectEqual(@as(u8, 40), sps.level);
    try std.testing.expectEqual(@as(u32, 1920), sps.width);
    try std.testing.expectEqual(@as(u32, 1080), sps.height);
    try std.testing.expect(sps.interlaced);
    try std.testing.expectEqual(@as(u32, 1), sps.sar_num);
}

test "scan type from pic_struct" {
    const interlaced = Sps{ .interlaced = true };
    const progressive = Sps{};
    try std.testing.expectEqual(Scan.top_first, Scan.of(&interlaced, null));
    try std.testing.expectEqual(Scan.top_first, Scan.of(&interlaced, 3));
    try std.testing.expectEqual(Scan.bottom_first, Scan.of(&interlaced, 4));
    try std.testing.expectEqual(Scan.progressive, Scan.of(&interlaced, 0));
    try std.testing.expectEqual(Scan.progressive, Scan.of(&progressive, 3));
}

test "pic_struct after HRD delays in a picture timing SEI" {
    const sps = Sps{ .interlaced = true, .pic_struct_present = true, .hrd_delays = true, .cpb_removal_delay_bits = 8, .dpb_output_delay_bits = 8 };
    // SEI NAL: payload type 1, size 3: cpb 0x12, dpb 0x34, pic_struct 3 then padding.
    const nal = [_]u8{ 0x06, 0x01, 0x03, 0x12, 0x34, 0x30, 0x80 };
    try std.testing.expectEqual(@as(?u4, 3), picStruct(&nal, &sps));
    // A buffering period message first is skipped.
    const two = [_]u8{ 0x06, 0x00, 0x02, 0xaa, 0xbb, 0x01, 0x01, 0x00, 0x80 };
    const plain = Sps{ .interlaced = true, .pic_struct_present = true };
    try std.testing.expectEqual(@as(?u4, 0), picStruct(&two, &plain));
}

test "access units are split per PES and keyed on IDR" {
    const Capture = struct {
        var units: u32 = 0;
        var keys: u32 = 0;
        fn unit(_: *anyopaque, u: *const Unit) void {
            units += 1;
            if (u.key) keys += 1;
        }
    };
    var dummy: u8 = 0;
    var a = Assembler.init(std.testing.allocator, .{ .ctx = &dummy, .unit = Capture.unit });
    defer a.deinit();
    const sps = [_]u8{ 0, 0, 0, 1, 0x67, 0x64, 0x00, 0x28, 0xac, 0xd9, 0x40, 0x78, 0x04, 0x4f, 0xde, 0x02, 0x20, 0x00, 0x00, 0x03, 0x00, 0x20, 0x00, 0x00, 0x06, 0x43, 0xe2, 0xc5, 0xb2, 0xc0 };
    const idr = [_]u8{ 0, 0, 1, 0x65, 0x88, 0x84 };
    const p_slice = [_]u8{ 0, 0, 1, 0x41, 0x9a, 0x02 };
    a.push(&sps, true, 1000, 1000);
    a.push(&idr, false, null, null);
    a.push(&p_slice, true, 4600, 1000);
    a.flush();
    try std.testing.expectEqual(@as(u32, 2), Capture.units);
    try std.testing.expectEqual(@as(u32, 1), Capture.keys);
}
