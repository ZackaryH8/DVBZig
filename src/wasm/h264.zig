//! H.264 access units for the browser's hardware decoder (WebCodecs). Nothing
//! is decoded here: PES payloads are gathered into access units (one per PES
//! packet, as DVB requires), and each unit is tagged with what the browser
//! needs to configure its decoder and to know where it may start: the
//! sequence parameter set's profile, level, picture size and scan type, and
//! whether the unit is a random access point.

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
};

pub const Unit = struct {
    /// Annex B byte stream (start codes kept).
    data: []const u8,
    pts: f64,
    dts: f64,
    key: bool,
    sps: *const Sps,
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
        var it = NalIterator{ .data = data };
        while (it.next()) |nal| {
            if (nal.len == 0) continue;
            switch (nal[0] & 0x1f) {
                7 => if (parseSps(nal)) |sps| {
                    self.sps = sps;
                    has_sps = true;
                },
                5 => idr = true,
                6 => if (nal.len > 1 and nal[1] == 6) {
                    recovery = true; // first SEI message is a recovery point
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
        self.sink.unit(self.sink.ctx, &.{ .data = data, .pts = self.pts, .dts = self.dts, .key = key, .sps = sps });
    }
};

var slice_scratch: [16]u8 = undefined;
var sps_scratch: [512]u8 = undefined;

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
    if (r.flag() and r.flag()) { // vui_parameters_present, aspect_ratio_info_present
        const idc = r.read(8);
        if (idc == 255) {
            sps.sar_num = r.read(16);
            sps.sar_den = r.read(16);
        } else if (idc < sar_table.len) {
            sps.sar_num = sar_table[idc][0];
            sps.sar_den = sar_table[idc][1];
        }
    }
    if (r.overrun()) return null;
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
