//! MPEG-2 video decoder (ISO/IEC 13818-2 Main Profile, 4:2:0), as broadcast on
//! DVB-T SD services: interlaced 576-line pictures coded as frame or field
//! pictures with field/frame/16x8/dual-prime motion compensation.
//!
//! Input is the elementary stream in arbitrary chunks, each optionally
//! carrying the PES PTS of its first byte. Output is whole frames in display
//! order through `Sink`. Decoding starts at the first I picture; B pictures
//! whose references were never seen are dropped, and a slice with a bit error
//! is concealed from the previous reference picture rather than abandoned.

const std = @import("std");
const Reader = @import("bits.zig").Reader;
const t = @import("mpeg2_tables.zig");

pub const Frame = struct {
    y: []u8 = &.{},
    cb: []u8 = &.{},
    cr: []u8 = &.{},
    /// 90 kHz presentation time, or a negative value when unknown.
    pts: f64 = -1,
    progressive_frame: bool = true,
    top_field_first: bool = true,
    repeat_first_field: bool = false,
    picture_type: u8 = 0,
};

pub const Sequence = struct {
    width: u32 = 0,
    height: u32 = 0,
    /// Luma row length and row count of the frame buffers (whole macroblocks).
    stride: u32 = 0,
    rows: u32 = 0,
    aspect_code: u8 = 0,
    frame_rate_code: u8 = 0,
    frame_rate_ext_n: u8 = 0,
    frame_rate_ext_d: u8 = 0,
    progressive_sequence: bool = false,

    /// Display aspect ratio as a fraction.
    pub fn displayAspect(self: *const Sequence) [2]u32 {
        return switch (self.aspect_code) {
            2 => .{ 4, 3 },
            3 => .{ 16, 9 },
            4 => .{ 221, 100 },
            else => .{ self.width, self.height },
        };
    }

    /// One frame period in 90 kHz ticks.
    pub fn frameTicks(self: *const Sequence) f64 {
        const rates = [_]f64{ 25, 24000.0 / 1001.0, 24, 25, 30000.0 / 1001.0, 30, 50, 60000.0 / 1001.0, 60 };
        const code: usize = if (self.frame_rate_code < rates.len) self.frame_rate_code else 0;
        const fps = rates[code] * (@as(f64, @floatFromInt(self.frame_rate_ext_n)) + 1) /
            (@as(f64, @floatFromInt(self.frame_rate_ext_d)) + 1);
        return 90000.0 / fps;
    }
};

pub const Sink = struct {
    ctx: *anyopaque,
    frame: *const fn (ctx: *anyopaque, frame: *const Frame, seq: *const Sequence) void,
};

const picture_i = 1;
const picture_p = 2;
const picture_b = 3;

const top_field = 1;
const bottom_field = 2;
const frame_picture = 3;

const mc_field = 1;
/// Frame prediction in a frame picture; 16x8 prediction in a field picture.
const mc_frame_or_16x8 = 2;
const mc_dual_prime = 3;

const Picture = struct {
    coding_type: u8 = 0,
    f_code: [2][2]u8 = .{ .{ 15, 15 }, .{ 15, 15 } },
    intra_dc_precision: u8 = 0,
    structure: u8 = frame_picture,
    top_field_first: bool = true,
    frame_pred_frame_dct: bool = true,
    concealment_motion_vectors: bool = false,
    q_scale_type: bool = false,
    intra_vlc_format: bool = false,
    alternate_scan: bool = false,
    repeat_first_field: bool = false,
    progressive_frame: bool = true,
    pts: f64 = -1,
};

const Mark = struct { offset: u64, pts: f64 };

const DecodeError = error{Corrupt};

const max_mb_rows = 128;
const max_unit_bytes = 4 * 1024 * 1024;

pub const Decoder = struct {
    allocator: std.mem.Allocator,
    sink: Sink,

    // ---- elementary stream assembly ----
    es: std.ArrayList(u8) = .empty,
    /// Absolute stream offset of es.items[0].
    es_base: u64 = 0,
    scan: usize = 0,
    unit: ?usize = null,
    marks: [32]Mark = undefined,
    mark_count: usize = 0,

    // ---- sequence ----
    seq: Sequence = .{},
    have_extension: bool = false,
    mb_width: u32 = 0,
    mb_height: u32 = 0,
    intra_q: [64]u8 = t.default_intra_matrix,
    non_intra_q: [64]u8 = [_]u8{16} ** 64,
    pool: [3]Frame = .{ .{}, .{}, .{} },
    fwd: ?u8 = null,
    bwd: ?u8 = null,
    cur: u8 = 0,
    broken_link: bool = false,

    // ---- picture ----
    pic: Picture = .{},
    pic_pending: bool = false,
    pic_active: bool = false,
    pic_skip: bool = false,
    second_field: bool = false,
    awaiting_second_field: bool = false,
    first_field_structure: u8 = 0,
    frame_skipped: bool = false,
    rows_seen: [max_mb_rows]bool = [_]bool{false} ** max_mb_rows,
    last_out_pts: f64 = -1,
    last_out_ticks: f64 = 3600,

    // ---- slice / macroblock ----
    qscale: i32 = 2,
    dc_pred: [3]i32 = .{ 0, 0, 0 },
    pmv: [2][2][2]i32 = std.mem.zeroes([2][2][2]i32),
    mvfs: [2][2]u1 = .{ .{ 0, 0 }, .{ 0, 0 } },
    dmvector: [2]i32 = .{ 0, 0 },
    prev_flags: u8 = 0,
    prev_motion_type: u8 = 0,
    block: [64]i32 align(16) = [_]i32{0} ** 64,

    /// Statistics for the host's diagnostics overlay.
    corrupt_slices: u32 = 0,
    frames_out: u32 = 0,

    pub fn init(allocator: std.mem.Allocator, sink: Sink) Decoder {
        return .{ .allocator = allocator, .sink = sink };
    }

    pub fn deinit(self: *Decoder) void {
        self.es.deinit(self.allocator);
        self.freePool();
    }

    fn freePool(self: *Decoder) void {
        for (&self.pool) |*f| {
            if (f.y.len != 0) {
                self.allocator.free(f.y);
                self.allocator.free(f.cb);
                self.allocator.free(f.cr);
            }
            f.* = .{};
        }
    }

    // ==== stream input =================================================

    /// Append elementary-stream bytes. `pts` belongs to the first byte.
    pub fn push(self: *Decoder, bytes: []const u8, pts: ?f64) !void {
        if (pts) |p| {
            if (self.mark_count == self.marks.len) {
                std.mem.copyForwards(Mark, self.marks[0 .. self.marks.len - 1], self.marks[1..]);
                self.mark_count -= 1;
            }
            self.marks[self.mark_count] = .{ .offset = self.es_base + self.es.items.len, .pts = p };
            self.mark_count += 1;
        }
        try self.es.appendSlice(self.allocator, bytes);
        self.scanUnits();
    }

    /// End of stream: finish the last unit and emit any held reference frame.
    pub fn flush(self: *Decoder) void {
        if (self.unit) |u| {
            const buf = self.es.items;
            if (u + 3 < buf.len) self.processUnit(buf[u + 3], buf[u + 4 ..], self.es_base + u);
        }
        self.unit = null;
        self.es.clearRetainingCapacity();
        self.scan = 0;
        self.finishPicture();
        self.emitHeldReference();
    }

    fn scanUnits(self: *Decoder) void {
        const buf = self.es.items;
        var i = self.scan;
        while (i + 3 < buf.len) {
            if (buf[i + 2] > 1) {
                i += 3;
                continue;
            }
            if (buf[i] == 0 and buf[i + 1] == 0 and buf[i + 2] == 1) {
                if (self.unit) |u| self.processUnit(buf[u + 3], buf[u + 4 .. i], self.es_base + u);
                self.unit = i;
                i += 4;
            } else i += 1;
        }
        self.scan = i;

        // Drop consumed bytes now and then, not on every push.
        const keep = self.unit orelse (if (buf.len > 3) buf.len - 3 else 0);
        if (keep >= 64 * 1024 or (self.unit == null and keep > 0)) {
            const rest = buf.len - keep;
            std.mem.copyForwards(u8, self.es.items[0..rest], buf[keep..]);
            self.es.shrinkRetainingCapacity(rest);
            self.es_base += keep;
            self.scan -= keep;
            if (self.unit) |*u| u.* -= keep;
        }
        if (self.es.items.len > max_unit_bytes) {
            // No start code for megabytes: not MPEG video, or badly broken.
            self.es_base += self.es.items.len;
            self.es.clearRetainingCapacity();
            self.unit = null;
            self.scan = 0;
        }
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

    fn processUnit(self: *Decoder, code: u8, data: []const u8, offset: u64) void {
        switch (code) {
            0x00 => {
                self.finishPicture();
                self.pictureHeader(data, self.takePts(offset));
            },
            0x01...0xaf => self.slice(code, data),
            0xb3 => {
                self.finishPicture();
                self.sequenceHeader(data);
            },
            0xb5 => self.extension(data),
            0xb7 => {
                self.finishPicture();
                self.emitHeldReference();
            },
            0xb8 => {
                self.finishPicture();
                var r = Reader.init(data);
                r.skip(25);
                _ = r.flag(); // closed_gop
                if (r.flag()) self.broken_link = true;
            },
            else => {},
        }
    }

    // ==== headers ======================================================

    fn sequenceHeader(self: *Decoder, data: []const u8) void {
        var r = Reader.init(data);
        const w = r.read(12);
        const h = r.read(12);
        const aspect = r.read(4);
        const rate = r.read(4);
        r.skip(18 + 1 + 10 + 1); // bit_rate, marker, vbv_buffer_size, constrained
        if (r.flag()) {
            for (0..64) |i| self.intra_q[t.zigzag[i]] = @intCast(r.read(8));
        } else self.intra_q = t.default_intra_matrix;
        if (r.flag()) {
            for (0..64) |i| self.non_intra_q[t.zigzag[i]] = @intCast(r.read(8));
        } else self.non_intra_q = [_]u8{16} ** 64;
        if (r.overrun() or w == 0 or h == 0) return;
        self.seq.width = w;
        self.seq.height = h;
        self.seq.aspect_code = @intCast(aspect);
        self.seq.frame_rate_code = @intCast(rate);
        // Every MPEG-2 sequence header is followed by a sequence extension;
        // until it arrives the stream is treated as not decodable (MPEG-1).
        self.have_extension = false;
    }

    fn extension(self: *Decoder, data: []const u8) void {
        var r = Reader.init(data);
        switch (r.read(4)) {
            1 => { // sequence extension
                r.skip(8); // profile_and_level
                const progressive = r.flag();
                const chroma = r.read(2);
                const h_ext = r.read(2);
                const v_ext = r.read(2);
                r.skip(12 + 1 + 8); // bit_rate_ext, marker, vbv_ext
                r.skip(1); // low_delay
                self.seq.frame_rate_ext_n = @intCast(r.read(2));
                self.seq.frame_rate_ext_d = @intCast(r.read(5));
                if (chroma != 1) return; // only 4:2:0 is broadcast
                self.seq.progressive_sequence = progressive;
                self.seq.width = (self.seq.width & 0xfff) | (h_ext << 12);
                self.seq.height = (self.seq.height & 0xfff) | (v_ext << 12);
                self.configure() catch return;
                self.have_extension = true;
            },
            3 => { // quant matrix extension
                if (r.flag()) {
                    for (0..64) |i| self.intra_q[t.zigzag[i]] = @intCast(r.read(8));
                }
                if (r.flag()) {
                    for (0..64) |i| self.non_intra_q[t.zigzag[i]] = @intCast(r.read(8));
                }
            },
            8 => { // picture coding extension
                const p = &self.pic;
                p.f_code[0][0] = @intCast(r.read(4));
                p.f_code[0][1] = @intCast(r.read(4));
                p.f_code[1][0] = @intCast(r.read(4));
                p.f_code[1][1] = @intCast(r.read(4));
                p.intra_dc_precision = @intCast(r.read(2));
                p.structure = @intCast(r.read(2));
                p.top_field_first = r.flag();
                p.frame_pred_frame_dct = r.flag();
                p.concealment_motion_vectors = r.flag();
                p.q_scale_type = r.flag();
                p.intra_vlc_format = r.flag();
                p.alternate_scan = r.flag();
                p.repeat_first_field = r.flag();
                _ = r.flag(); // chroma_420_type
                p.progressive_frame = r.flag();
                if (p.structure == 0) p.structure = frame_picture;
            },
            else => {},
        }
    }

    fn configure(self: *Decoder) !void {
        const w = self.seq.width;
        const h = self.seq.height;
        if (w == 0 or h == 0 or w > 1920 or h > 1152) return error.Unsupported;
        const mbw = (w + 15) / 16;
        const mbh = if (self.seq.progressive_sequence) (h + 15) / 16 else 2 * ((h + 31) / 32);
        if (mbh > max_mb_rows) return error.Unsupported;
        if (mbw == self.mb_width and mbh == self.mb_height and self.pool[0].y.len != 0) return;

        self.freePool();
        self.mb_width = mbw;
        self.mb_height = mbh;
        self.seq.stride = mbw * 16;
        self.seq.rows = mbh * 16;
        const luma = self.seq.stride * self.seq.rows;
        for (&self.pool) |*f| {
            f.y = try self.allocator.alloc(u8, luma);
            f.cb = try self.allocator.alloc(u8, luma / 4);
            f.cr = try self.allocator.alloc(u8, luma / 4);
            @memset(f.y, 16);
            @memset(f.cb, 128);
            @memset(f.cr, 128);
        }
        self.fwd = null;
        self.bwd = null;
        self.awaiting_second_field = false;
    }

    fn pictureHeader(self: *Decoder, data: []const u8, pts: f64) void {
        var r = Reader.init(data);
        r.skip(10); // temporal_reference
        const coding_type: u8 = @intCast(r.read(3));
        // A new picture header starts from MPEG-1 defaults; the picture
        // coding extension that follows overrides all of them.
        self.pic = .{ .coding_type = coding_type, .pts = pts };
        self.pic_pending = true;
    }

    // ==== picture management ===========================================

    fn startPicture(self: *Decoder) void {
        self.pic_pending = false;
        self.pic_skip = true;
        if (!self.have_extension or self.pool[0].y.len == 0) return;

        const is_field = self.pic.structure != frame_picture;
        if (is_field and self.awaiting_second_field and self.pic.structure != self.first_field_structure) {
            self.awaiting_second_field = false;
            self.second_field = true;
            self.pic_skip = self.frame_skipped;
            self.beginRows();
            return;
        }
        if (self.awaiting_second_field) {
            // The previous frame never got its second field.
            self.awaiting_second_field = false;
            self.completeFrame();
        }
        self.second_field = false;

        var skip = false;
        switch (self.pic.coding_type) {
            picture_i, picture_p => {
                if (self.pic.coding_type == picture_p and self.bwd == null) {
                    skip = true;
                } else {
                    self.emitHeldReference();
                    const next = self.freeBuffer(self.bwd, null);
                    self.fwd = self.bwd;
                    self.bwd = next;
                    self.cur = next;
                    if (self.broken_link and self.pic.coding_type == picture_i) self.fwd = null;
                    self.broken_link = false;
                }
            },
            picture_b => {
                if (self.fwd == null or self.bwd == null) {
                    skip = true;
                } else {
                    self.cur = self.freeBuffer(self.fwd, self.bwd);
                }
            },
            else => skip = true,
        }

        self.frame_skipped = skip;
        self.pic_skip = skip;
        if (is_field) {
            self.awaiting_second_field = true;
            self.first_field_structure = self.pic.structure;
        }
        if (skip) return;

        const f = &self.pool[self.cur];
        f.pts = self.pic.pts;
        f.picture_type = self.pic.coding_type;
        f.progressive_frame = self.pic.progressive_frame;
        f.top_field_first = if (is_field) self.pic.structure == top_field else self.pic.top_field_first;
        f.repeat_first_field = self.pic.repeat_first_field;
        self.beginRows();
    }

    fn beginRows(self: *Decoder) void {
        self.pic_active = !self.pic_skip;
        @memset(self.rows_seen[0..], false);
    }

    fn freeBuffer(self: *const Decoder, a: ?u8, b: ?u8) u8 {
        _ = self;
        var i: u8 = 0;
        while (i < 3) : (i += 1) {
            if (a != null and a.? == i) continue;
            if (b != null and b.? == i) continue;
            return i;
        }
        unreachable;
    }

    fn finishPicture(self: *Decoder) void {
        self.pic_pending = false;
        if (self.pic_active) {
            self.pic_active = false;
            const rows = self.pictureMbRows();
            for (0..rows) |row| {
                if (!self.rows_seen[row]) self.conceal(@intCast(row), 0, self.mb_width);
            }
            if (self.pic.structure == frame_picture or self.second_field) self.completeFrame();
        } else if (self.pic_skip) {
            self.pic_skip = false;
        }
    }

    fn completeFrame(self: *Decoder) void {
        if (self.frame_skipped) return;
        if (self.pool[self.cur].picture_type == picture_b) self.emit(self.cur);
    }

    fn emitHeldReference(self: *Decoder) void {
        if (self.bwd) |b| {
            if (self.pool[b].picture_type != 0) self.emit(b);
            // A reference is shown once; keep it as a reference only.
            self.pool[b].picture_type = 0x80 | self.pool[b].picture_type;
        }
    }

    fn emit(self: *Decoder, index: u8) void {
        const f = &self.pool[index];
        if (f.picture_type & 0x80 != 0) return;
        var ticks = self.seq.frameTicks();
        if (f.repeat_first_field) {
            ticks *= if (self.seq.progressive_sequence) (if (f.top_field_first) @as(f64, 3) else 2) else 1.5;
        }
        if (f.pts < 0 and self.last_out_pts >= 0) {
            f.pts = @mod(self.last_out_pts + self.last_out_ticks, 8589934592.0);
        }
        self.last_out_pts = f.pts;
        self.last_out_ticks = ticks;
        self.frames_out += 1;
        self.sink.frame(self.sink.ctx, f, &self.seq);
    }

    fn pictureMbRows(self: *const Decoder) u32 {
        return if (self.pic.structure == frame_picture) self.mb_height else self.mb_height / 2;
    }

    // ==== slices =======================================================

    fn slice(self: *Decoder, code: u8, data: []const u8) void {
        if (self.pic_pending) self.startPicture();
        if (!self.pic_active) return;
        const row: u32 = code - 1;
        if (row >= self.pictureMbRows()) return;
        self.rows_seen[row] = true;

        var r = Reader.init(data);
        self.setQscale(r.read(5));
        if (r.peek(1) == 1) r.skip(9); // intra_slice_flag, intra_slice, reserved_bits
        while (r.flag()) r.skip(8); // extra_information_slice
        self.resetDcPredictors();
        self.pmv = std.mem.zeroes([2][2][2]i32);

        const mbw: i32 = @intCast(self.mb_width);
        var mbx: i32 = -1;
        var first = true;
        while (true) {
            const increment = readIncrement(&r) orelse break;
            if (first) {
                mbx = increment - 1;
                first = false;
            } else {
                var k: i32 = 1;
                while (k < increment) : (k += 1) {
                    mbx += 1;
                    if (mbx >= mbw) break;
                    self.skippedMacroblock(@intCast(mbx), row);
                }
                mbx += 1;
            }
            if (mbx < 0 or mbx >= mbw) break;
            self.macroblock(&r, @intCast(mbx), row) catch break;
            if (r.overrun()) break;
            if (r.peek(23) == 0) return;
        }
        // A bit error: hide the rest of the row behind the previous picture.
        self.corrupt_slices += 1;
        const from: u32 = @intCast(@max(mbx, 0));
        self.conceal(row, from, self.mb_width);
    }

    fn readIncrement(r: *Reader) ?i32 {
        var increment: i32 = 0;
        while (true) {
            const v = t.MacroblockAddressIncrement.decode(r) orelse return null;
            if (v == t.mba_escape) {
                increment += 33;
            } else if (v != t.mba_stuffing) {
                return increment + v;
            }
        }
    }

    fn setQscale(self: *Decoder, code: u32) void {
        self.qscale = if (self.pic.q_scale_type) t.non_linear_quantiser_scale[code & 31] else @intCast((code & 31) * 2);
    }

    fn resetDcPredictors(self: *Decoder) void {
        const v: i32 = @as(i32, 1) << @intCast(7 + self.pic.intra_dc_precision);
        self.dc_pred = .{ v, v, v };
    }

    fn currentField(self: *const Decoder) u1 {
        return if (self.pic.structure == bottom_field) 1 else 0;
    }

    fn skippedMacroblock(self: *Decoder, mbx: u32, mby: u32) void {
        self.resetDcPredictors();
        if (self.pic.coding_type == picture_p) {
            self.pmv = std.mem.zeroes([2][2][2]i32);
            if (self.pic.structure == frame_picture) {
                self.predict(t.mb_forward, mc_frame_or_16x8, mbx, mby);
            } else {
                self.mvfs[0][0] = self.currentField();
                self.predict(t.mb_forward, mc_field, mbx, mby);
            }
        } else {
            // B pictures repeat the previous macroblock's directions with the
            // motion vector predictors, as one frame prediction (frame picture)
            // or one 16x16 field prediction (field picture), whatever motion
            // type the previous macroblock used.
            const motion_type: u8 = if (self.pic.structure == frame_picture) mc_frame_or_16x8 else mc_field;
            self.predict(self.prev_flags, motion_type, mbx, mby);
        }
    }

    fn macroblock(self: *Decoder, r: *Reader, mbx: u32, mby: u32) DecodeError!void {
        const flags: u8 = switch (self.pic.coding_type) {
            picture_i => t.MacroblockTypeI.decode(r),
            picture_p => t.MacroblockTypeP.decode(r),
            else => t.MacroblockTypeB.decode(r),
        } orelse return error.Corrupt;

        const frame_pic = self.pic.structure == frame_picture;
        var motion_type: u8 = 0;
        if (flags & (t.mb_forward | t.mb_backward) != 0) {
            motion_type = if (frame_pic and self.pic.frame_pred_frame_dct) mc_frame_or_16x8 else @intCast(r.read(2));
            if (motion_type == 0) return error.Corrupt;
        }
        var dct_field = false;
        if (frame_pic and !self.pic.frame_pred_frame_dct and flags & (t.mb_intra | t.mb_pattern) != 0) {
            dct_field = r.flag();
        }
        if (flags & t.mb_quant != 0) self.setQscale(r.read(5));

        const intra = flags & t.mb_intra != 0;
        if (intra) {
            if (self.pic.concealment_motion_vectors) {
                const mt: u8 = if (frame_pic) mc_frame_or_16x8 else mc_field;
                try self.motionVectors(r, 0, mt);
                r.skip(1); // marker_bit
            } else {
                self.pmv = std.mem.zeroes([2][2][2]i32);
            }
        } else {
            self.resetDcPredictors();
            if (flags & t.mb_forward != 0) try self.motionVectors(r, 0, motion_type);
            if (flags & t.mb_backward != 0) try self.motionVectors(r, 1, motion_type);
        }

        var cbp: u8 = 0;
        if (flags & t.mb_pattern != 0) {
            cbp = t.CodedBlockPattern.decode(r) orelse return error.Corrupt;
        } else if (intra) cbp = 0x3f;

        if (!intra) {
            var pred_flags = flags;
            if (self.pic.coding_type == picture_p and flags & t.mb_forward == 0) {
                // "No MC": zero vector from the same-parity reference field.
                self.pmv = std.mem.zeroes([2][2][2]i32);
                pred_flags |= t.mb_forward;
                if (frame_pic) {
                    motion_type = mc_frame_or_16x8;
                } else {
                    motion_type = mc_field;
                    self.mvfs[0][0] = self.currentField();
                }
            }
            self.predict(pred_flags, motion_type, mbx, mby);
            self.prev_flags = pred_flags;
            self.prev_motion_type = motion_type;
        }

        var i: u3 = 0;
        while (true) : (i += 1) {
            if (cbp & (@as(u8, 32) >> i) != 0) {
                const mask = try self.decodeBlock(r, i, intra);
                self.writeBlock(i, mbx, mby, dct_field, intra, mask);
            }
            if (i == 5) break;
        }
    }

    // ==== motion vectors ===============================================

    fn motionVectors(self: *Decoder, r: *Reader, s: u1, motion_type: u8) DecodeError!void {
        const frame_pic = self.pic.structure == frame_picture;
        var count: u2 = 1;
        var field_format = true;
        var dual_prime = false;
        if (frame_pic) {
            switch (motion_type) {
                mc_field => count = 2,
                mc_frame_or_16x8 => field_format = false,
                else => dual_prime = true,
            }
        } else {
            switch (motion_type) {
                mc_field => {},
                mc_frame_or_16x8 => count = 2,
                else => dual_prime = true,
            }
        }
        const scale = field_format and frame_pic;
        if (count == 1) {
            if (field_format and !dual_prime) self.mvfs[0][s] = @intCast(r.read(1));
            try self.motionVector(r, 0, s, dual_prime, scale);
            self.pmv[1][s] = self.pmv[0][s];
        } else {
            self.mvfs[0][s] = @intCast(r.read(1));
            try self.motionVector(r, 0, s, false, scale);
            self.mvfs[1][s] = @intCast(r.read(1));
            try self.motionVector(r, 1, s, false, scale);
        }
    }

    fn motionVector(self: *Decoder, r: *Reader, index: u1, s: u1, dual_prime: bool, scale: bool) DecodeError!void {
        for (0..2) |dim| {
            const f_code = self.pic.f_code[s][dim];
            if (f_code == 0 or f_code > 9) return error.Corrupt;
            const r_size: u5 = @intCast(f_code - 1);
            const magnitude: i32 = t.MotionCode.decode(r) orelse return error.Corrupt;
            var code = magnitude;
            if (magnitude != 0 and r.flag()) code = -magnitude;
            var residual: i32 = 0;
            if (r_size != 0 and code != 0) residual = @intCast(r.read(@intCast(r_size)));
            if (dual_prime) {
                self.dmvector[dim] = if (!r.flag()) 0 else if (r.flag()) -1 else 1;
            }

            const f: i32 = @as(i32, 1) << r_size;
            var delta: i32 = code;
            if (f != 1 and code != 0) {
                delta = (@as(i32, @intCast(@abs(code))) - 1) * f + residual + 1;
                if (code < 0) delta = -delta;
            }
            var prediction = self.pmv[index][s][dim];
            if (scale and dim == 1) prediction >>= 1;
            var vector = prediction + delta;
            if (vector < -16 * f) vector += 32 * f;
            if (vector > 16 * f - 1) vector -= 32 * f;
            self.pmv[index][s][dim] = if (scale and dim == 1) vector * 2 else vector;
        }
    }

    /// Derived vectors for dual-prime prediction (7.6.3.6).
    fn dualPrimeVectors(self: *const Decoder, mvx: i32, mvy: i32) [2][2]i32 {
        var dmv: [2][2]i32 = undefined;
        const half = struct {
            fn f(v: i32, m: i32) i32 {
                const p = m * v;
                return (p + @as(i32, @intFromBool(p > 0))) >> 1;
            }
        }.f;
        if (self.pic.structure == frame_picture) {
            const tff = self.pic.top_field_first;
            dmv[0][0] = half(mvx, if (tff) 1 else 3) + self.dmvector[0];
            dmv[0][1] = half(mvy, if (tff) 1 else 3) + self.dmvector[1] - 1;
            dmv[1][0] = half(mvx, if (tff) 3 else 1) + self.dmvector[0];
            dmv[1][1] = half(mvy, if (tff) 3 else 1) + self.dmvector[1] + 1;
        } else {
            dmv[0][0] = half(mvx, 1) + self.dmvector[0];
            dmv[0][1] = half(mvy, 1) + self.dmvector[1] + @as(i32, if (self.pic.structure == top_field) -1 else 1);
            dmv[1] = dmv[0];
        }
        return dmv;
    }

    // ==== prediction ===================================================

    fn reference(self: *const Decoder, s: u1) u8 {
        return if (s == 0) self.fwd.? else self.bwd.?;
    }

    /// Field pictures: the second field of a P frame may predict from the
    /// first field of the same frame.
    fn fieldReference(self: *const Decoder, s: u1, select: u1) u8 {
        if (s == 0 and self.pic.coding_type == picture_p and self.second_field and select != self.currentField()) return self.cur;
        return self.reference(s);
    }

    fn predict(self: *Decoder, flags: u8, motion_type: u8, mbx: u32, mby: u32) void {
        const bx: i32 = @intCast(mbx * 16);
        const by: i32 = @intCast(mby * 16);
        const both = flags & t.mb_forward != 0 and flags & t.mb_backward != 0;
        if (self.fwd == null) return;
        if (flags & t.mb_backward != 0 and self.bwd == null) return;

        for (0..2) |si| {
            const s: u1 = @intCast(si);
            const dir: u8 = if (s == 0) t.mb_forward else t.mb_backward;
            if (flags & dir == 0) continue;
            const avg = both and s == 1;
            const v = self.pmv;
            if (self.pic.structure == frame_picture) {
                switch (motion_type) {
                    mc_frame_or_16x8 => self.formPrediction(self.reference(s), 0, 0, false, 16, bx, by, v[0][s][0], v[0][s][1], avg),
                    mc_field => {
                        self.formPrediction(self.reference(s), self.mvfs[0][s], 0, true, 8, bx, by >> 1, v[0][s][0], v[0][s][1] >> 1, avg);
                        self.formPrediction(self.reference(s), self.mvfs[1][s], 1, true, 8, bx, by >> 1, v[1][s][0], v[1][s][1] >> 1, avg);
                    },
                    else => {
                        const ref = self.reference(0);
                        const mvx = v[0][0][0];
                        const mvy = v[0][0][1] >> 1;
                        const dmv = self.dualPrimeVectors(mvx, mvy);
                        self.formPrediction(ref, 0, 0, true, 8, bx, by >> 1, mvx, mvy, false);
                        self.formPrediction(ref, 1, 0, true, 8, bx, by >> 1, dmv[0][0], dmv[0][1], true);
                        self.formPrediction(ref, 1, 1, true, 8, bx, by >> 1, mvx, mvy, false);
                        self.formPrediction(ref, 0, 1, true, 8, bx, by >> 1, dmv[1][0], dmv[1][1], true);
                    },
                }
            } else {
                const cf = self.currentField();
                switch (motion_type) {
                    mc_field => self.formPrediction(self.fieldReference(s, self.mvfs[0][s]), self.mvfs[0][s], cf, true, 16, bx, by, v[0][s][0], v[0][s][1], avg),
                    mc_frame_or_16x8 => {
                        self.formPrediction(self.fieldReference(s, self.mvfs[0][s]), self.mvfs[0][s], cf, true, 8, bx, by, v[0][s][0], v[0][s][1], avg);
                        self.formPrediction(self.fieldReference(s, self.mvfs[1][s]), self.mvfs[1][s], cf, true, 8, bx, by + 8, v[1][s][0], v[1][s][1], avg);
                    },
                    else => {
                        const mvx = v[0][0][0];
                        const mvy = v[0][0][1];
                        const dmv = self.dualPrimeVectors(mvx, mvy);
                        const opposite: u1 = 1 - cf;
                        const other = if (self.second_field) self.cur else self.reference(0);
                        self.formPrediction(self.reference(0), cf, cf, true, 16, bx, by, mvx, mvy, false);
                        self.formPrediction(other, opposite, cf, true, 16, bx, by, dmv[0][0], dmv[0][1], true);
                    },
                }
            }
        }
    }

    /// Predict one luma block of 16 x `h` (and its two chroma blocks) at
    /// (`bx`, `by`) in the addressing of `field_mode`, from `src`'s field
    /// `src_field` into the current frame's field `dst_field`.
    fn formPrediction(self: *Decoder, src_index: u8, src_field: u1, dst_field: u1, field_mode: bool, comptime h: usize, bx: i32, by: i32, dx: i32, dy: i32, avg: bool) void {
        const src = &self.pool[src_index];
        const dst = &self.pool[self.cur];
        const stride: usize = self.seq.stride;
        const rows: usize = self.seq.rows;
        const k: usize = if (field_mode) 2 else 1;
        const sf: usize = if (field_mode) src_field else 0;
        const df: usize = if (field_mode) dst_field else 0;

        const ls = stride * k;
        const lh: i32 = @intCast(rows / k);
        const dst_luma = df * stride + @as(usize, @intCast(by)) * ls + @as(usize, @intCast(bx));
        mc(16, h, dst.y, dst_luma, ls, src.y, sf * stride, ls, @intCast(stride), lh, bx, by, dx, dy, avg);

        const cs = stride / 2;
        const cls = cs * k;
        const ch: i32 = @intCast(rows / 2 / k);
        const cbx = @divTrunc(bx, 2);
        const cby = @divTrunc(by, 2);
        const cdx = @divTrunc(dx, 2);
        const cdy = @divTrunc(dy, 2);
        const dst_chroma = df * cs + @as(usize, @intCast(cby)) * cls + @as(usize, @intCast(cbx));
        mc(8, h / 2, dst.cb, dst_chroma, cls, src.cb, sf * cs, cls, @intCast(cs), ch, cbx, cby, cdx, cdy, avg);
        mc(8, h / 2, dst.cr, dst_chroma, cls, src.cr, sf * cs, cls, @intCast(cs), ch, cbx, cby, cdx, cdy, avg);
    }

    /// Copy co-located macroblocks from the previous reference over damage.
    fn conceal(self: *Decoder, row: u32, from: u32, to: u32) void {
        const src = self.fwd orelse return;
        if (src == self.cur) return;
        const frame_pic = self.pic.structure == frame_picture;
        const cf = self.currentField();
        var x = from;
        while (x < to) : (x += 1) {
            const bx: i32 = @intCast(x * 16);
            const by: i32 = @intCast(row * 16);
            if (frame_pic) {
                self.formPrediction(src, 0, 0, false, 16, bx, by, 0, 0, false);
            } else {
                self.formPrediction(src, cf, cf, true, 16, bx, by, 0, 0, false);
            }
        }
    }

    // ==== blocks =======================================================

    /// Parse and dequantise one block into `self.block`. Returns a bit mask
    /// of the coefficient rows that are non-zero.
    fn decodeBlock(self: *Decoder, r: *Reader, index: u3, intra: bool) DecodeError!u8 {
        const blk = &self.block;
        @memset(blk, 0);
        const scan = if (self.pic.alternate_scan) &t.alternate else &t.zigzag;
        var rows: u8 = 0;
        var sum: i32 = 0;
        var n: usize = 0;
        const q = self.qscale;
        var matrix: *const [64]u8 = &self.non_intra_q;

        if (intra) {
            matrix = &self.intra_q;
            const cc: usize = if (index < 4) 0 else index - 3;
            const size = (if (cc == 0) t.DcSizeLuma.decode(r) else t.DcSizeChroma.decode(r)) orelse return error.Corrupt;
            var diff: i32 = 0;
            if (size != 0) {
                const raw: i32 = @intCast(r.read(@intCast(size)));
                const half = @as(i32, 1) << @intCast(size - 1);
                diff = if (raw >= half) raw else raw + 1 - (@as(i32, 1) << @intCast(size));
            }
            self.dc_pred[cc] += diff;
            const dc = self.dc_pred[cc] << @intCast(3 - self.pic.intra_dc_precision);
            blk[0] = dc;
            sum = dc;
            if (dc != 0) rows = 1;
            n = 1;
        }

        const use_one = intra and self.pic.intra_vlc_format;
        while (true) {
            var run: usize = undefined;
            var level: i32 = undefined;
            if (!intra and n == 0 and r.peek(1) == 1) {
                r.skip(1);
                run = 0;
                level = if (r.flag()) -1 else 1;
            } else {
                const c = (if (use_one) t.DctTableOne.decode(r) else t.DctTableZero.decode(r)) orelse return error.Corrupt;
                if (c.run == t.coeff_eob) break;
                if (c.run == t.coeff_escape) {
                    run = r.read(6);
                    const raw: i32 = @intCast(r.read(12));
                    level = if (raw >= 2048) raw - 4096 else raw;
                    if (level == 0 or level == -2048) return error.Corrupt;
                } else {
                    run = c.run;
                    level = c.level;
                    if (r.flag()) level = -level;
                }
            }
            n += run;
            if (n >= 64) return error.Corrupt;
            const pos = scan[n];
            const k: i32 = if (intra) 0 else (if (level > 0) @as(i32, 1) else -1);
            var value = @divTrunc((2 * level + k) * @as(i32, matrix[pos]) * q, 32);
            value = std.math.clamp(value, -2048, 2047);
            blk[pos] = value;
            sum += value;
            if (value != 0) rows |= @as(u8, 1) << @intCast(pos >> 3);
            n += 1;
            if (r.overrun()) return error.Corrupt;
        }
        // Mismatch control (7.4.4).
        if (sum & 1 == 0) {
            blk[63] ^= 1;
            rows |= 0x80;
        }
        return rows;
    }

    fn writeBlock(self: *Decoder, index: u3, mbx: u32, mby: u32, dct_field: bool, intra: bool, rows: u8) void {
        const f = &self.pool[self.cur];
        const stride: usize = self.seq.stride;
        const frame_pic = self.pic.structure == frame_picture;
        const cf: usize = self.currentField();
        var plane: []u8 = undefined;
        var offset: usize = undefined;
        var step: usize = undefined;
        const i: u32 = index;
        if (i < 4) {
            plane = f.y;
            const x = mbx * 16 + (i & 1) * 8;
            if (frame_pic) {
                if (dct_field) {
                    offset = (mby * 16 + (i >> 1)) * stride + x;
                    step = stride * 2;
                } else {
                    offset = (mby * 16 + (i >> 1) * 8) * stride + x;
                    step = stride;
                }
            } else {
                step = stride * 2;
                offset = cf * stride + (mby * 16 + (i >> 1) * 8) * step + x;
            }
        } else {
            plane = if (index == 4) f.cb else f.cr;
            const cs = stride / 2;
            if (frame_pic) {
                step = cs;
                offset = mby * 8 * cs + mbx * 8;
            } else {
                step = cs * 2;
                offset = cf * cs + mby * 8 * step + mbx * 8;
            }
        }
        var residual: [64]i32 = undefined;
        idct(&self.block, rows, &residual);
        for (0..8) |y| {
            const d = plane[offset + y * step ..][0..8];
            const res: @Vector(8, i32) = residual[y * 8 ..][0..8].*;
            const base: @Vector(8, i32) = if (intra) @splat(0) else @as(@Vector(8, i32), @as(@Vector(8, u8), d.*));
            const sum = std.math.clamp(base + res, @as(@Vector(8, i32), @splat(0)), @as(@Vector(8, i32), @splat(255)));
            const pixels: @Vector(8, u8) = @intCast(sum);
            d.* = pixels;
        }
    }
};

// ==== motion compensation ================================================

fn mc(comptime w: usize, comptime h: usize, dst: []u8, dst_off: usize, dst_stride: usize, src: []const u8, src_base: usize, src_stride: usize, src_w: i32, src_h: i32, x: i32, y: i32, dx: i32, dy: i32, avg: bool) void {
    const hx: i32 = dx & 1;
    const hy: i32 = dy & 1;
    const sx = std.math.clamp(x + (dx >> 1), 0, src_w - @as(i32, w) - hx);
    const sy = std.math.clamp(y + (dy >> 1), 0, src_h - @as(i32, h) - hy);
    const s = src_base + @as(usize, @intCast(sy)) * src_stride + @as(usize, @intCast(sx));
    const kind = @as(u2, @intCast(hx)) | (@as(u2, @intCast(hy)) << 1);
    // One loop per case, chosen once per block rather than per row.
    switch (kind) {
        inline else => |k| if (avg) mcRows(w, h, k, true, dst, dst_off, dst_stride, src, s, src_stride) else mcRows(w, h, k, false, dst, dst_off, dst_stride, src, s, src_stride),
    }
}

/// Kind bit 0: half-pel horizontally; bit 1: vertically. Each row of the
/// vertical cases reuses the row below from the previous iteration.
inline fn mcRows(comptime w: usize, comptime h: usize, comptime kind: u2, comptime avg: bool, dst: []u8, dst_off: usize, dst_stride: usize, src: []const u8, src_off: usize, src_stride: usize) void {
    const B = @Vector(w, u8);
    const W = @Vector(w, u16);
    var s = src_off;
    var d = dst_off;
    var above: if (kind == 3) W else B = switch (kind) {
        2 => loadRow(w, src, s),
        3 => @as(W, loadRow(w, src, s)) + @as(W, loadRow(w, src, s + 1)),
        else => undefined,
    };
    for (0..h) |_| {
        var p: B = switch (kind) {
            0 => loadRow(w, src, s),
            1 => roundedMean(loadRow(w, src, s), loadRow(w, src, s + 1)),
            2 => blk: {
                const below: B = loadRow(w, src, s + src_stride);
                defer above = below;
                break :blk roundedMean(above, below);
            },
            3 => blk: {
                const below = @as(W, loadRow(w, src, s + src_stride)) + @as(W, loadRow(w, src, s + src_stride + 1));
                defer above = below;
                break :blk @truncate((above + below + @as(W, @splat(2))) >> @splat(2));
            },
        };
        if (avg) p = roundedMean(p, loadRow(w, dst, d));
        dst[d..][0..w].* = p;
        s += src_stride;
        d += dst_stride;
    }
}

inline fn loadRow(comptime w: usize, buf: []const u8, at: usize) @Vector(w, u8) {
    return buf[at..][0..w].*;
}

/// (a + b + 1) >> 1 without widening.
inline fn roundedMean(a: anytype, b: @TypeOf(a)) @TypeOf(a) {
    return (a | b) - ((a ^ b) >> @splat(1));
}

test "rounded mean matches the widened formula" {
    for (0..256) |a| for (0..256) |b| {
        const got = roundedMean(@as(@Vector(1, u8), @splat(@intCast(a))), @as(@Vector(1, u8), @splat(@intCast(b))));
        try std.testing.expectEqual(@as(u8, @intCast((a + b + 1) >> 1)), got[0]);
    };
}

// ==== inverse DCT ========================================================

const F8 = @Vector(8, f32);

/// k[u][x] = C(u)/2 * cos((2x+1)u*pi/16), the 1-D basis with its scale.
const idct_basis: [8][8]f32 = blk: {
    @setEvalBranchQuota(10000);
    var k: [8][8]f32 = undefined;
    for (0..8) |u| {
        for (0..8) |x| {
            const c: f64 = if (u == 0) 1.0 / @sqrt(2.0) else 1.0;
            k[u][x] = @floatCast(c / 2.0 * @cos(@as(f64, @floatFromInt((2 * x + 1) * u)) * std.math.pi / 16.0));
        }
    }
    break :blk k;
};

const idct_rows: [8]F8 = blk: {
    var v: [8]F8 = undefined;
    for (0..8) |u| v[u] = idct_basis[u];
    break :blk v;
};

/// Separable floating-point IDCT; rows of zero coefficients are skipped.
fn idct(block: *const [64]i32, rows: u8, out: *[64]i32) void {
    const lo: @Vector(8, i32) = @splat(-256);
    const hi: @Vector(8, i32) = @splat(255);
    if (rows == 1 and isDcOnly(block)) {
        const v: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(block[0])) / 8.0));
        @memset(out, std.math.clamp(v, -256, 255));
        return;
    }
    // Vertical pass: tmp[y] = sum_v k[v][y] * coefficient row v.
    var tmp: [8]F8 = [_]F8{@splat(0)} ** 8;
    for (0..8) |v| {
        if (rows & (@as(u8, 1) << @intCast(v)) == 0) continue;
        const row: F8 = @floatFromInt(@as(@Vector(8, i32), block[v * 8 ..][0..8].*));
        inline for (0..8) |y| tmp[y] += @as(F8, @splat(idct_basis[v][y])) * row;
    }
    // Horizontal pass: out[y][x] = sum_u tmp[y][u] * k[u][x], done on the
    // transpose so every multiplier is a constant splat, as above. Taking
    // tmp[y][u] out of a vector and splatting it cost 64 lane moves a block.
    // Each sum still runs over u in order, so results are unchanged.
    const columns = transpose(tmp);
    var sums: [8]F8 = undefined;
    inline for (0..8) |x| {
        var acc: F8 = @splat(0);
        inline for (0..8) |u| acc += @as(F8, @splat(idct_basis[u][x])) * columns[u];
        sums[x] = acc;
    }
    const result = transpose(sums);
    for (0..8) |y| {
        const rounded: @Vector(8, i32) = @intFromFloat(roundAway(result[y]));
        out[y * 8 ..][0..8].* = std.math.clamp(rounded, lo, hi);
    }
}

/// 8x8 transpose in three rounds of two-vector shuffles.
inline fn transpose(m: [8]F8) [8]F8 {
    var pairs: [8]F8 = undefined;
    inline for (.{ 0, 2, 4, 6 }) |i| {
        pairs[i] = @shuffle(f32, m[i], m[i + 1], [8]i32{ 0, -1, 2, -3, 4, -5, 6, -7 });
        pairs[i + 1] = @shuffle(f32, m[i], m[i + 1], [8]i32{ 1, -2, 3, -4, 5, -6, 7, -8 });
    }
    var u: [8]F8 = undefined;
    inline for (.{ 0, 1, 4, 5 }) |i| {
        u[i] = @shuffle(f32, pairs[i], pairs[i + 2], [8]i32{ 0, 1, -1, -2, 4, 5, -5, -6 });
        u[i + 2] = @shuffle(f32, pairs[i], pairs[i + 2], [8]i32{ 2, 3, -3, -4, 6, 7, -7, -8 });
    }
    var r: [8]F8 = undefined;
    inline for (0..4) |i| {
        r[i] = @shuffle(f32, u[i], u[i + 4], [8]i32{ 0, 1, 2, 3, -1, -2, -3, -4 });
        r[i + 4] = @shuffle(f32, u[i], u[i + 4], [8]i32{ 4, 5, 6, 7, -5, -6, -7, -8 });
    }
    return r;
}

test "transpose" {
    var m: [8]F8 = undefined;
    for (0..8) |y| {
        var row: [8]f32 = undefined;
        for (0..8) |x| row[x] = @floatFromInt(y * 8 + x);
        m[y] = row;
    }
    const flipped = transpose(m);
    for (0..8) |y| {
        const out: [8]f32 = flipped[y];
        for (0..8) |x| try std.testing.expectEqual(@as(f32, @floatFromInt(x * 8 + y)), out[x]);
    }
}

/// `@round` (half away from zero) on a vector, from SIMD trunc, compare and
/// select. WebAssembly has no such rounding instruction (`nearest` rounds
/// half to even), so a vector `@round` became one compiler-rt `roundf` call
/// per lane: 16% of all decode time. Results are bit-identical.
inline fn roundAway(v: F8) F8 {
    const whole = @trunc(v);
    const step = @select(f32, v < @as(F8, @splat(0)), @as(F8, @splat(-1)), @as(F8, @splat(1)));
    return @select(f32, @abs(v - whole) >= @as(F8, @splat(0.5)), whole + step, whole);
}

fn isDcOnly(block: *const [64]i32) bool {
    for (block[1..8]) |c| if (c != 0) return false;
    return true;
}

test "idct of a lone DC coefficient is flat" {
    var block = [_]i32{0} ** 64;
    block[0] = 1024;
    var out: [64]i32 = undefined;
    idct(&block, 1, &out);
    for (out) |v| try std.testing.expectEqual(@as(i32, 128), v);
    block[1] = 40;
    idct(&block, 1, &out);
    try std.testing.expect(out[0] > out[7]);
}
