//! DVB bitmap subtitles (ETSI EN 300 743), as carried on Freeview: pages of
//! regions, each filled with run-length coded objects and coloured through a
//! CLUT. Each completed display set is rendered to one RGBA bitmap, cropped
//! to the area the page's regions cover, in the subtitle display's own
//! coordinates (720x576 unless a display definition segment says otherwise),
//! and handed to `Sink` with its PTS and time-out.

const std = @import("std");
const Reader = @import("bits.zig").Reader;

pub const Bitmap = struct {
    /// Position and size of `rgba` within the display; width 0 clears.
    x: u32,
    y: u32,
    width: u32,
    height: u32,
    /// Straight (not premultiplied) RGBA, `width * height * 4` bytes.
    rgba: []const u8,
    display_width: u32,
    display_height: u32,
    pts: f64,
    /// Seconds the page stays up unless replaced.
    timeout: u32,
};

pub const Sink = struct {
    ctx: *anyopaque,
    bitmap: *const fn (ctx: *anyopaque, bitmap: *const Bitmap) void,
};

const max_regions = 16;
const max_cluts = 16;
const max_region_objects = 64;

const Clut = struct {
    id: u8 = 0,
    used: bool = false,
    c2: [4][4]u8 = default_c2,
    c4: [16][4]u8 = default_c4,
    c8: [256][4]u8 = default_c8,
};

const ObjectRef = struct { id: u16, x: u16, y: u16 };

const Region = struct {
    id: u8 = 0,
    used: bool = false,
    width: u16 = 0,
    height: u16 = 0,
    /// 1 = 2-bit, 2 = 4-bit, 3 = 8-bit entries.
    depth: u8 = 2,
    clut: u8 = 0,
    pixels: []u8 = &.{},
    objects: [max_region_objects]ObjectRef = undefined,
    object_count: usize = 0,
};

const PageRegion = struct { id: u8, x: u16, y: u16 };

pub const Decoder = struct {
    allocator: std.mem.Allocator,
    sink: Sink,
    composition_page: u16 = 0,
    ancillary_page: u16 = 0,

    buf: std.ArrayList(u8) = .empty,
    pts: f64 = -1,

    regions: [max_regions]Region = [_]Region{.{}} ** max_regions,
    cluts: [max_cluts]Clut = undefined,
    clut_count: usize = 0,
    page: [max_regions]PageRegion = undefined,
    page_count: usize = 0,
    page_timeout: u32 = 10,
    display_width: u32 = 720,
    display_height: u32 = 576,
    out: std.ArrayList(u8) = .empty,

    displays_out: u32 = 0,

    pub fn init(allocator: std.mem.Allocator, sink: Sink) Decoder {
        return .{ .allocator = allocator, .sink = sink };
    }

    pub fn deinit(self: *Decoder) void {
        self.buf.deinit(self.allocator);
        self.out.deinit(self.allocator);
        for (&self.regions) |*r| if (r.pixels.len != 0) self.allocator.free(r.pixels);
    }

    pub fn setPages(self: *Decoder, composition: u16, ancillary: u16) void {
        self.composition_page = composition;
        self.ancillary_page = ancillary;
    }

    /// PES payload bytes; `start` marks a new PES packet.
    pub fn push(self: *Decoder, bytes: []const u8, start: bool, pts: ?f64) void {
        if (start) {
            self.buf.clearRetainingCapacity();
            if (pts) |p| self.pts = p;
        }
        if (self.buf.items.len + bytes.len > 256 * 1024) {
            self.buf.clearRetainingCapacity();
            return;
        }
        self.buf.appendSlice(self.allocator, bytes) catch return;
        self.parse();
    }

    /// Process the PES packet once it is complete (its segments run up to
    /// the 0xff end marker).
    fn parse(self: *Decoder) void {
        const data = self.buf.items;
        if (data.len < 3) return;
        if (data[0] != 0x20 or data[1] != 0x00) {
            self.buf.clearRetainingCapacity();
            return;
        }
        var i: usize = 2;
        // Check completeness first.
        while (true) {
            if (i >= data.len) return;
            if (data[i] == 0xff) break;
            if (data[i] != 0x0f) {
                self.buf.clearRetainingCapacity();
                return;
            }
            if (i + 6 > data.len) return;
            const len = (@as(usize, data[i + 4]) << 8) | data[i + 5];
            if (i + 6 + len > data.len) return;
            i += 6 + len;
        }
        i = 2;
        while (i < data.len and data[i] == 0x0f) {
            const kind = data[i + 1];
            const page = (@as(u16, data[i + 2]) << 8) | data[i + 3];
            const len = (@as(usize, data[i + 4]) << 8) | data[i + 5];
            const body = data[i + 6 .. i + 6 + len];
            i += 6 + len;
            if (page != self.composition_page and page != self.ancillary_page) continue;
            switch (kind) {
                0x10 => self.pageComposition(body),
                0x11 => self.regionComposition(body),
                0x12 => self.clutDefinition(body),
                0x13 => self.objectData(body),
                0x14 => self.displayDefinition(body),
                0x80 => self.render(),
                else => {},
            }
        }
        self.buf.clearRetainingCapacity();
    }

    fn pageComposition(self: *Decoder, body: []const u8) void {
        if (body.len < 2) return;
        self.page_timeout = body[0];
        const state = (body[1] >> 2) & 3;
        if (state == 1 or state == 2) {
            // Acquisition point or mode change: a new epoch, everything resets.
            for (&self.regions) |*r| r.used = false;
            self.clut_count = 0;
        }
        self.page_count = 0;
        var i: usize = 2;
        while (i + 6 <= body.len and self.page_count < max_regions) : (i += 6) {
            self.page[self.page_count] = .{
                .id = body[i],
                .x = (@as(u16, body[i + 2]) << 8) | body[i + 3],
                .y = (@as(u16, body[i + 4]) << 8) | body[i + 5],
            };
            self.page_count += 1;
        }
    }

    fn findRegion(self: *Decoder, id: u8) ?*Region {
        for (&self.regions) |*r| if (r.used and r.id == id) return r;
        return null;
    }

    fn regionComposition(self: *Decoder, body: []const u8) void {
        if (body.len < 10) return;
        const id = body[0];
        const fill = body[1] & 0x08 != 0;
        const width = (@as(u16, body[2]) << 8) | body[3];
        const height = (@as(u16, body[4]) << 8) | body[5];
        const depth = (body[6] >> 2) & 7;
        const clut = body[7];
        const code8 = body[8];
        const code4 = body[9] >> 4;
        const code2 = (body[9] >> 2) & 3;
        if (width == 0 or height == 0 or @as(u32, width) * height > 1920 * 1080 or depth < 1 or depth > 3) return;

        const region = self.findRegion(id) orelse blk: {
            for (&self.regions) |*r| if (!r.used) {
                r.* = .{ .id = id, .used = true, .pixels = r.pixels };
                break :blk r;
            };
            return;
        };
        const size = @as(usize, width) * height;
        if (region.pixels.len != size) {
            if (region.pixels.len != 0) self.allocator.free(region.pixels);
            region.pixels = self.allocator.alloc(u8, size) catch {
                region.pixels = &.{};
                region.used = false;
                return;
            };
            @memset(region.pixels, 0);
        }
        region.width = width;
        region.height = height;
        region.depth = depth;
        region.clut = clut;
        if (fill) @memset(region.pixels, switch (depth) {
            1 => code2,
            2 => code4,
            else => code8,
        });
        region.object_count = 0;
        var i: usize = 10;
        while (i + 6 <= body.len and region.object_count < max_region_objects) {
            const object_id = (@as(u16, body[i]) << 8) | body[i + 1];
            const object_type = body[i + 2] >> 6;
            const x = ((@as(u16, body[i + 2]) & 0x0f) << 8) | body[i + 3];
            const y = ((@as(u16, body[i + 4]) & 0x0f) << 8) | body[i + 5];
            region.objects[region.object_count] = .{ .id = object_id, .x = x, .y = y };
            region.object_count += 1;
            i += if (object_type == 1 or object_type == 2) 8 else 6;
        }
    }

    fn findClut(self: *Decoder, id: u8) ?*Clut {
        for (self.cluts[0..self.clut_count]) |*c| if (c.id == id) return c;
        return null;
    }

    fn clutDefinition(self: *Decoder, body: []const u8) void {
        if (body.len < 2) return;
        const id = body[0];
        const clut = self.findClut(id) orelse blk: {
            if (self.clut_count == max_cluts) return;
            self.cluts[self.clut_count] = .{ .id = id, .used = true };
            self.clut_count += 1;
            break :blk &self.cluts[self.clut_count - 1];
        };
        var i: usize = 2;
        while (i + 2 <= body.len) {
            const entry = body[i];
            const flags = body[i + 1];
            var y: u8 = undefined;
            var cr: u8 = undefined;
            var cb: u8 = undefined;
            var t: u8 = undefined;
            if (flags & 1 != 0) {
                if (i + 6 > body.len) return;
                y = body[i + 2];
                cr = body[i + 3];
                cb = body[i + 4];
                t = body[i + 5];
                i += 6;
            } else {
                if (i + 4 > body.len) return;
                const v = (@as(u16, body[i + 2]) << 8) | body[i + 3];
                y = @intCast((v >> 10) << 2);
                cr = @intCast(((v >> 6) & 0xf) << 4);
                cb = @intCast(((v >> 2) & 0xf) << 4);
                t = @intCast((v & 3) << 6);
                i += 4;
            }
            const rgba = yuvToRgba(y, cr, cb, t);
            if (flags & 0x80 != 0 and entry < 4) clut.c2[entry] = rgba;
            if (flags & 0x40 != 0 and entry < 16) clut.c4[entry] = rgba;
            if (flags & 0x20 != 0) clut.c8[entry] = rgba;
        }
    }

    fn displayDefinition(self: *Decoder, body: []const u8) void {
        if (body.len < 5) return;
        self.display_width = ((@as(u32, body[1]) << 8) | body[2]) + 1;
        self.display_height = ((@as(u32, body[3]) << 8) | body[4]) + 1;
    }

    fn objectData(self: *Decoder, body: []const u8) void {
        if (body.len < 3) return;
        const id = (@as(u16, body[0]) << 8) | body[1];
        const coding = (body[2] >> 2) & 3;
        const non_modifying = body[2] & 0x02 != 0;
        if (coding != 0 or body.len < 7) return; // character objects are not broadcast
        const top_len = (@as(usize, body[3]) << 8) | body[4];
        const bottom_len = (@as(usize, body[5]) << 8) | body[6];
        if (7 + top_len + bottom_len > body.len) return;
        const top = body[7..][0..top_len];
        const bottom = if (bottom_len == 0) top else body[7 + top_len ..][0..bottom_len];
        for (&self.regions) |*region| {
            if (!region.used) continue;
            for (region.objects[0..region.object_count]) |ref| {
                if (ref.id != id) continue;
                drawField(region, ref.x, ref.y, top, non_modifying);
                drawField(region, ref.x, ref.y + 1, bottom, non_modifying);
            }
        }
    }

    fn render(self: *Decoder) void {
        // The bounding box of every shown region.
        var x0: u32 = std.math.maxInt(u32);
        var y0: u32 = std.math.maxInt(u32);
        var x1: u32 = 0;
        var y1: u32 = 0;
        for (self.page[0..self.page_count]) |p| {
            const region = self.findRegion(p.id) orelse continue;
            x0 = @min(x0, p.x);
            y0 = @min(y0, p.y);
            x1 = @max(x1, @as(u32, p.x) + region.width);
            y1 = @max(y1, @as(u32, p.y) + region.height);
        }
        self.displays_out += 1;
        if (x1 <= x0 or y1 <= y0) {
            self.emitEmpty();
            return;
        }
        const width = x1 - x0;
        const height = y1 - y0;
        self.out.resize(self.allocator, @as(usize, width) * height * 4) catch return;
        const out = self.out.items;
        @memset(out, 0);
        var visible = false;
        for (self.page[0..self.page_count]) |p| {
            const region = self.findRegion(p.id) orelse continue;
            const clut = self.findClut(region.clut) orelse &default_clut;
            for (0..region.height) |ry| {
                const oy = p.y - y0 + ry;
                for (0..region.width) |rx| {
                    const index = region.pixels[ry * region.width + rx];
                    const color = switch (region.depth) {
                        1 => clut.c2[index & 3],
                        2 => clut.c4[index & 15],
                        else => clut.c8[index],
                    };
                    if (color[3] == 0) continue;
                    visible = true;
                    const o = (oy * width + (p.x - x0 + rx)) * 4;
                    out[o..][0..4].* = color;
                }
            }
        }
        if (!visible) {
            self.emitEmpty();
            return;
        }
        self.sink.bitmap(self.sink.ctx, &.{
            .x = x0,
            .y = y0,
            .width = width,
            .height = height,
            .rgba = out,
            .display_width = self.display_width,
            .display_height = self.display_height,
            .pts = self.pts,
            .timeout = self.page_timeout,
        });
    }

    fn emitEmpty(self: *Decoder) void {
        self.sink.bitmap(self.sink.ctx, &.{
            .x = 0,
            .y = 0,
            .width = 0,
            .height = 0,
            .rgba = &.{},
            .display_width = self.display_width,
            .display_height = self.display_height,
            .pts = self.pts,
            .timeout = 0,
        });
    }
};

/// Decode one field's pixel-data sub-blocks into every other line of the
/// region, starting at (`x`, `y`).
fn drawField(region: *Region, x: u16, y: u16, data: []const u8, non_modifying: bool) void {
    var map24 = [4]u8{ 0, 7, 8, 15 };
    var map28 = [4]u8{ 0, 0x77, 0x88, 0xff };
    var map48: [16]u8 = undefined;
    for (&map48, 0..) |*m, i| m.* = @intCast(i * 0x11);

    var r = Reader.init(data);
    var px: usize = x;
    var py: usize = y;
    while (r.bitsLeft() >= 8) {
        const data_type = r.read(8);
        switch (data_type) {
            0x10, 0x11, 0x12 => {
                const bits: u6 = switch (data_type) {
                    0x10 => 2,
                    0x11 => 4,
                    else => 8,
                };
                pixelString(&r, bits, region, &px, py, non_modifying, &map24, &map28, &map48);
                r.alignToByte();
            },
            0x20 => {
                for (&map24) |*m| m.* = @intCast(r.read(4));
            },
            0x21 => {
                for (&map28) |*m| m.* = @intCast(r.read(8));
            },
            0x22 => {
                for (&map48) |*m| m.* = @intCast(r.read(8));
            },
            0xf0 => {
                px = x;
                py += 2;
            },
            else => return,
        }
        if (r.overrun()) return;
    }
}

/// One pixel code string (EN 300 743 7.2.5.2), coded in `bits`-bit codes and
/// stored at the region's own depth through the map tables.
fn pixelString(r: *Reader, bits: u6, region: *Region, px: *usize, py: usize, non_modifying: bool, map24: *const [4]u8, map28: *const [4]u8, map48: *const [16]u8) void {
    const put = struct {
        fn f(reg: *Region, x: *usize, y: usize, count: usize, code: u32, b: u6, skip_one: bool, m24: *const [4]u8, m28: *const [4]u8, m48: *const [16]u8) void {
            const value: u8 = switch (reg.depth) {
                1 => if (b == 2) @intCast(code) else @intCast(code & 3),
                2 => switch (b) {
                    2 => m24[code & 3],
                    4 => @intCast(code),
                    else => @intCast(code & 15),
                },
                else => switch (b) {
                    2 => m28[code & 3],
                    4 => m48[code & 15],
                    else => @intCast(code),
                },
            };
            const write = !(skip_one and code == 1);
            var n = count;
            while (n > 0) : (n -= 1) {
                if (write and x.* < reg.width and y < reg.height) reg.pixels[y * reg.width + x.*] = value;
                x.* += 1;
            }
        }
    }.f;

    while (!r.overrun()) {
        switch (bits) {
            2 => {
                const code = r.read(2);
                if (code != 0) {
                    put(region, px, py, 1, code, 2, non_modifying, map24, map28, map48);
                    continue;
                }
                if (r.flag()) {
                    const run = r.read(3) + 3;
                    put(region, px, py, run, r.read(2), 2, non_modifying, map24, map28, map48);
                } else if (r.flag()) {
                    put(region, px, py, 1, 0, 2, non_modifying, map24, map28, map48);
                } else switch (r.read(2)) {
                    0 => return,
                    1 => put(region, px, py, 2, 0, 2, non_modifying, map24, map28, map48),
                    2 => {
                        const run = r.read(4) + 12;
                        put(region, px, py, run, r.read(2), 2, non_modifying, map24, map28, map48);
                    },
                    else => {
                        const run = r.read(8) + 29;
                        put(region, px, py, run, r.read(2), 2, non_modifying, map24, map28, map48);
                    },
                }
            },
            4 => {
                const code = r.read(4);
                if (code != 0) {
                    put(region, px, py, 1, code, 4, non_modifying, map24, map28, map48);
                    continue;
                }
                if (!r.flag()) {
                    const run = r.read(3);
                    if (run == 0) return;
                    put(region, px, py, run + 2, 0, 4, non_modifying, map24, map28, map48);
                } else if (!r.flag()) {
                    const run = r.read(2) + 4;
                    put(region, px, py, run, r.read(4), 4, non_modifying, map24, map28, map48);
                } else switch (r.read(2)) {
                    0 => put(region, px, py, 1, 0, 4, non_modifying, map24, map28, map48),
                    1 => put(region, px, py, 2, 0, 4, non_modifying, map24, map28, map48),
                    2 => {
                        const run = r.read(4) + 9;
                        put(region, px, py, run, r.read(4), 4, non_modifying, map24, map28, map48);
                    },
                    else => {
                        const run = r.read(8) + 25;
                        put(region, px, py, run, r.read(4), 4, non_modifying, map24, map28, map48);
                    },
                }
            },
            else => {
                const code = r.read(8);
                if (code != 0) {
                    put(region, px, py, 1, code, 8, non_modifying, map24, map28, map48);
                    continue;
                }
                if (!r.flag()) {
                    const run = r.read(7);
                    if (run == 0) return;
                    put(region, px, py, run, 0, 8, non_modifying, map24, map28, map48);
                } else {
                    const run = r.read(7);
                    put(region, px, py, run, r.read(8), 8, non_modifying, map24, map28, map48);
                }
            },
        }
    }
}

/// ITU-R BT.601 limited-range Y'CrCb plus transparency to straight RGBA.
fn yuvToRgba(y: u8, cr: u8, cb: u8, t: u8) [4]u8 {
    if (y == 0) return .{ 0, 0, 0, 0 }; // Y = 0 means fully transparent
    const l = 1.164 * (@as(f32, @floatFromInt(y)) - 16);
    const v = @as(f32, @floatFromInt(cr)) - 128;
    const u = @as(f32, @floatFromInt(cb)) - 128;
    const clamp = struct {
        fn f(x: f32) u8 {
            return @intFromFloat(std.math.clamp(@round(x), 0, 255));
        }
    }.f;
    return .{ clamp(l + 1.596 * v), clamp(l - 0.392 * u - 0.813 * v), clamp(l + 2.017 * u), 255 - t };
}

/// The CLUTs a region uses when the broadcast defines none (EN 300 743 10).
const default_clut = Clut{};

const default_c2 = [4][4]u8{ .{ 0, 0, 0, 0 }, .{ 255, 255, 255, 255 }, .{ 0, 0, 0, 255 }, .{ 127, 127, 127, 255 } };

const default_c4: [16][4]u8 = blk: {
    var c: [16][4]u8 = undefined;
    c[0] = .{ 0, 0, 0, 0 };
    for (1..16) |i| {
        const full: u8 = if (i < 8) 255 else 127;
        c[i] = .{ if (i & 1 != 0) full else 0, if (i & 2 != 0) full else 0, if (i & 4 != 0) full else 0, 255 };
    }
    break :blk c;
};

const default_c8: [256][4]u8 = blk: {
    @setEvalBranchQuota(20000);
    var c: [256][4]u8 = undefined;
    c[0] = .{ 0, 0, 0, 0 };
    const pick = struct {
        fn f(v: usize, bit_a: usize, bit_b: usize, a: u8, b: u8) u8 {
            return (if (v & bit_a != 0) a else 0) + (if (v & bit_b != 0) b else 0);
        }
    }.f;
    for (1..256) |i| {
        if (i < 8) {
            c[i] = .{ if (i & 1 != 0) 255 else 0, if (i & 2 != 0) 255 else 0, if (i & 4 != 0) 255 else 0, 63 };
            continue;
        }
        c[i] = switch (i & 0x88) {
            0x00 => .{ pick(i, 1, 0x10, 85, 170), pick(i, 2, 0x20, 85, 170), pick(i, 4, 0x40, 85, 170), 255 },
            0x08 => .{ pick(i, 1, 0x10, 85, 170), pick(i, 2, 0x20, 85, 170), pick(i, 4, 0x40, 85, 170), 127 },
            0x80 => .{ 127 + pick(i, 1, 0x10, 43, 85), 127 + pick(i, 2, 0x20, 43, 85), 127 + pick(i, 4, 0x40, 43, 85), 255 },
            else => .{ pick(i, 1, 0x10, 43, 85), pick(i, 2, 0x20, 43, 85), pick(i, 4, 0x40, 43, 85), 255 },
        };
    }
    break :blk c;
};

test "4-bit pixel strings and runs" {
    var pixels = [_]u8{0} ** 32;
    var region = Region{ .used = true, .width = 32, .height = 1, .depth = 2, .pixels = &pixels };
    // 4-bit string: code 5 (0101), a run of 6 of colour 3 (0000 1 0 10 0011),
    // then end of string (0000 0 000).
    const data = [_]u8{ 0x11, 0x50, 0xa3, 0x00, 0x00 };
    drawField(&region, 0, 0, &data, false);
    try std.testing.expectEqual(@as(u8, 5), pixels[0]);
    for (pixels[1..7]) |p| try std.testing.expectEqual(@as(u8, 3), p);
    try std.testing.expectEqual(@as(u8, 0), pixels[7]);
}
