//! What one multiplex has said about the programme schedule, tracked closely
//! enough to tell which parts of it have been received whole.
//!
//! EIT schedule tables divide each service's schedule into three-hour
//! segments counted from midnight UTC today (ETSI TS 101 211, 4.1.4): table
//! 0x50 and 0x60 hold the first four days, 0x51 and 0x61 the next four, and
//! so on, 32 segments to a table and up to eight sections to a segment. A
//! receiver replaces a segment as a unit. Only a segment whose every section
//! has arrived, at one version, says what is *not* on; anything less can add
//! to the stored guide but is no evidence that a programme was dropped.
//!
//! Use one per multiplex: another transport's copy of the same table may be
//! at a different version.

const std = @import("std");
const Crid = @import("eit.zig").Crid;
const parseDefaultAuthority = @import("eit.zig").parseDefaultAuthority;
const decodeBcd = @import("time.zig").decodeBcd;
const mjdToUnixSeconds = @import("time.zig").mjdToUnixSeconds;
const readU16 = @import("ts.zig").readU16;

const EitSchedule = @This();

pub const segment_seconds: i64 = 3 * 3600;
const segments_per_table = 32;
const sections_per_segment = 8;

pub const ServiceKey = struct { original_network_id: u16, transport_stream_id: u16, service_id: u16 };

/// One showing, identified as the guide store identifies it.
pub const Showing = struct { event_id: u16, start: i64 };

pub const Authority = struct { service: ServiceKey, authority: Crid };

/// A segment received whole: `showings` is everything the service broadcasts
/// that starts in the three hours from `start`.
pub const Segment = struct { service: ServiceKey, start: i64, showings: []const Showing };

const SegmentKey = struct { service: ServiceKey, table_id: u8, index: u8 };

const SegmentState = struct {
    version: u8,
    last_section: u8,
    /// One bit per section of the segment.
    received: u8 = 0,
    /// Sections that arrived once the service's authority was known, so their
    /// relative CRIDs could be resolved.
    resolved: u8 = 0,
    usable: bool = true,
    showings: std.ArrayList(Showing) = .empty,

    fn complete(self: SegmentState, index: u8) bool {
        const count = @as(u16, self.last_section) -| @as(u16, index) * sections_per_segment + 1;
        if (count > sections_per_segment) return false;
        const needed: u8 = @intCast((@as(u16, 1) << @intCast(count)) - 1);
        return self.received & needed == needed;
    }
};

allocator: std.mem.Allocator,
segments: std.AutoHashMapUnmanaged(SegmentKey, SegmentState) = .empty,
authorities: std.AutoHashMapUnmanaged(ServiceKey, Crid) = .empty,
/// Present/following can run ahead of the schedule tables when a programme is
/// moved at the last minute, so its showings are never treated as dropped.
current: std.AutoHashMapUnmanaged(struct { service: ServiceKey, showing: Showing }, void) = .empty,
/// Midnight UTC that segment 0 starts at, from the first event seen.
base: ?i64 = null,
/// Some event contradicted `base`, as happens if midnight passes mid-read.
/// Empty segments have no events to place them by, so none can be trusted.
base_disputed: bool = false,
/// Sections seen for the first time, of any schedule.
new_sections: u32 = 0,
/// The same, of this multiplex's own services only (tables 0x50-0x5f).
own_sections: u32 = 0,

pub fn init(allocator: std.mem.Allocator) EitSchedule {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *EitSchedule) void {
    var states = self.segments.valueIterator();
    while (states.next()) |state| state.showings.deinit(self.allocator);
    self.segments.deinit(self.allocator);
    self.authorities.deinit(self.allocator);
    self.current.deinit(self.allocator);
}

/// Take in a CRC-checked EIT section. False means it repeats one already
/// taken in, so its events need not be stored again.
pub fn record(self: *EitSchedule, section: []const u8) bool {
    if (section.len < 18 or section[5] & 0x01 == 0) return true;
    const service = ServiceKey{
        .original_network_id = readU16(section[10..12]),
        .transport_stream_id = readU16(section[8..10]),
        .service_id = readU16(section[3..5]),
    };
    const table_id = section[0];
    if (table_id < 0x50) {
        self.recordCurrent(service, section);
        return true;
    }
    const index = section[6] / sections_per_segment;
    const bit = @as(u8, 1) << @intCast(section[6] % sections_per_segment);
    const version = (section[5] >> 1) & 0x1f;
    const last_section = section[12];
    const entry = self.segments.getOrPut(self.allocator, .{ .service = service, .table_id = table_id, .index = index }) catch return true;
    const state = entry.value_ptr;
    if (!entry.found_existing) {
        state.* = .{ .version = version, .last_section = last_section };
    } else if (state.version != version or state.last_section != last_section) {
        // A new edition: what was gathered of the old one no longer counts.
        state.showings.deinit(self.allocator);
        state.* = .{ .version = version, .last_section = last_section };
    }
    const resolvable = self.authorities.contains(service);
    if (state.received & bit != 0) {
        if (!resolvable or state.resolved & bit != 0) return !resolvable;
        state.resolved |= bit;
        return true;
    }
    state.received |= bit;
    if (resolvable) state.resolved |= bit;
    self.new_sections +%= 1;
    if (table_id < 0x60) self.own_sections +%= 1;

    const offset_seconds = (@as(i64, table_id & 0x0f) * segments_per_table + index) * segment_seconds;
    var showings = ShowingIterator{ .section = section };
    while (showings.next()) |showing| {
        const window = @divFloor(showing.start, segment_seconds) * segment_seconds;
        const base = window - offset_seconds;
        if (self.base == null) self.base = base;
        if (base != self.base.? or @mod(base, 86_400) != 0) {
            self.base_disputed = true;
            state.usable = false;
        }
        state.showings.append(self.allocator, showing) catch {
            state.usable = false;
        };
    }
    if (showings.malformed) state.usable = false;
    return true;
}

fn recordCurrent(self: *EitSchedule, service: ServiceKey, section: []const u8) void {
    var showings = ShowingIterator{ .section = section };
    while (showings.next()) |showing| self.current.put(self.allocator, .{ .service = service, .showing = showing }, {}) catch {};
}

/// Take in the CRID authorities of a CRC-checked SDT section, "actual" or
/// "other". SDT other matters: every multiplex carries the schedules of the
/// whole network, and their CRIDs are relative to these.
pub fn recordAuthorities(self: *EitSchedule, section: []const u8) void {
    if (section.len < 15 or section[5] & 0x01 == 0) return;
    const end = section.len - 4;
    var offset: usize = 11;
    while (offset + 5 <= end) {
        const service = ServiceKey{
            .original_network_id = readU16(section[8..10]),
            .transport_stream_id = readU16(section[3..5]),
            .service_id = readU16(section[offset..][0..2]),
        };
        const length = (@as(usize, section[offset + 3] & 0x0f) << 8) | section[offset + 4];
        offset += 5;
        if (offset + length > end) return;
        var cursor = offset;
        offset += length;
        while (cursor + 2 <= offset) {
            const tag = section[cursor];
            const size: usize = section[cursor + 1];
            cursor += 2;
            if (cursor + size > offset) break;
            if (tag == 0x73) {
                var authority: Crid = .{};
                parseDefaultAuthority(&authority, section[cursor..][0..size]);
                if (authority.len > 0) self.authorities.put(self.allocator, service, authority) catch {};
            }
            cursor += size;
        }
    }
}

/// Every segment received whole. The slices belong to `arena`.
pub fn completeSegments(self: *const EitSchedule, arena: std.mem.Allocator) ![]const Segment {
    const base = self.base orelse return &.{};
    var result: std.ArrayList(Segment) = .empty;
    var segments = self.segments.iterator();
    while (segments.next()) |entry| {
        const key = entry.key_ptr.*;
        const state = entry.value_ptr;
        if (!state.usable or !state.complete(key.index)) continue;
        if (state.showings.items.len == 0 and self.base_disputed) continue;
        const start = base + (@as(i64, key.table_id & 0x0f) * segments_per_table + key.index) * segment_seconds;
        var showings: std.ArrayList(Showing) = .empty;
        try showings.appendSlice(arena, state.showings.items);
        var current = self.current.keyIterator();
        while (current.next()) |item| {
            if (!std.meta.eql(item.service, key.service)) continue;
            if (item.showing.start >= start and item.showing.start < start + segment_seconds) try showings.append(arena, item.showing);
        }
        try result.append(arena, .{ .service = key.service, .start = start, .showings = showings.items });
    }
    return result.items;
}

/// Every segment seen of this multiplex's own services has arrived whole.
pub fn ownComplete(self: *const EitSchedule) bool {
    var segments = self.segments.iterator();
    while (segments.next()) |entry| {
        if (entry.key_ptr.table_id < 0x60 and !entry.value_ptr.complete(entry.key_ptr.index)) return false;
    }
    return self.own_sections > 0;
}

pub fn listAuthorities(self: *const EitSchedule, arena: std.mem.Allocator) ![]const Authority {
    const result = try arena.alloc(Authority, self.authorities.count());
    var index: usize = 0;
    var entries = self.authorities.iterator();
    while (entries.next()) |entry| : (index += 1) result[index] = .{ .service = entry.key_ptr.*, .authority = entry.value_ptr.* };
    return result;
}

const ShowingIterator = struct {
    section: []const u8,
    offset: usize = 14,
    malformed: bool = false,

    fn next(self: *ShowingIterator) ?Showing {
        const end = self.section.len - 4;
        next_event: while (self.offset != end) {
            if (self.offset + 12 > end) break;
            const event = self.section[self.offset..][0..12];
            const length = (@as(usize, event[10] & 0x0f) << 8) | event[11];
            if (self.offset + 12 + length > end) break;
            self.offset += 12 + length;
            // An event without a usable time (EN 300 468 allows an undefined
            // start) cannot be placed, but the events after it can.
            for (event[4..10]) |byte| if (decodeBcd(byte) == null) {
                self.malformed = true;
                continue :next_event;
            };
            return .{
                .event_id = readU16(event[0..2]),
                .start = mjdToUnixSeconds(readU16(event[2..4]), decodeBcd(event[4]).?, decodeBcd(event[5]).?, decodeBcd(event[6]).?),
            };
        } else return null;
        self.malformed = true;
        self.offset = end;
        return null;
    }
};

// ---- tests ----

const test_mjd: u16 = 61374; // 2026-11-30
const test_base: i64 = (61374 - 40587) * 86_400;

/// Table 0x50 for one service: `hours` are the start hours of its events,
/// which take event ids from 1.
fn testSection(buffer: *[256]u8, version: u8, number: u8, last: u8, hours: []const u8) []const u8 {
    const header = [_]u8{ 0x50, 0xf0, 0, 0x10, 0xbf, 0xc1 | (version << 1), number, 248, 0x10, 0x4f, 0x23, 0x3a, last, 0x50 };
    @memcpy(buffer[0..14], &header);
    var length: usize = 14;
    for (hours, 1..) |hour, id| {
        const bcd = (hour / 10) << 4 | hour % 10;
        const event = [_]u8{ 0, @intCast(id), test_mjd >> 8, test_mjd & 0xff, bcd, 0, 0, 1, 0, 0, 0, 0 };
        @memcpy(buffer[length..][0..12], &event);
        length += 12;
    }
    @memset(buffer[length..][0..4], 0);
    return buffer[0 .. length + 4];
}

test "only a segment with every section is complete" {
    var buffer: [256]u8 = undefined;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var schedule = EitSchedule.init(std.testing.allocator);
    defer schedule.deinit();

    // Segment 2 (06:00-09:00) has two sections, 16 and 17.
    try std.testing.expect(schedule.record(testSection(&buffer, 1, 16, 17, &.{ 6, 7 })));
    try std.testing.expectEqual(@as(usize, 0), (try schedule.completeSegments(arena.allocator())).len);
    try std.testing.expect(!schedule.ownComplete());
    try std.testing.expect(schedule.record(testSection(&buffer, 1, 17, 17, &.{8})));
    try std.testing.expect(schedule.ownComplete());
    const found = try schedule.completeSegments(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqual(test_base + 6 * 3600, found[0].start);
    try std.testing.expectEqual(@as(usize, 3), found[0].showings.len);
    try std.testing.expectEqual(@as(u16, 0x10bf), found[0].service.service_id);
    try std.testing.expectEqual(@as(u32, 2), schedule.new_sections);
}

test "a new version starts the segment again" {
    var buffer: [256]u8 = undefined;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var schedule = EitSchedule.init(std.testing.allocator);
    defer schedule.deinit();
    _ = schedule.record(testSection(&buffer, 1, 16, 17, &.{6}));
    // Section 17 of the next edition must not complete the old section 16.
    _ = schedule.record(testSection(&buffer, 2, 17, 17, &.{8}));
    try std.testing.expectEqual(@as(usize, 0), (try schedule.completeSegments(arena.allocator())).len);
    _ = schedule.record(testSection(&buffer, 2, 16, 17, &.{7}));
    const found = try schedule.completeSegments(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqual(@as(usize, 2), found[0].showings.len);
}

test "an empty segment is complete once something places it in time" {
    var buffer: [256]u8 = undefined;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var schedule = EitSchedule.init(std.testing.allocator);
    defer schedule.deinit();
    _ = schedule.record(testSection(&buffer, 1, 24, 24, &.{}));
    try std.testing.expectEqual(@as(usize, 0), (try schedule.completeSegments(arena.allocator())).len);
    _ = schedule.record(testSection(&buffer, 1, 16, 16, &.{6}));
    try std.testing.expectEqual(@as(usize, 2), (try schedule.completeSegments(arena.allocator())).len);

    // An event outside its segment's three hours: that segment is not
    // trusted, and neither is any empty one.
    _ = schedule.record(testSection(&buffer, 1, 32, 32, &.{6}));
    const found = try schedule.completeSegments(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqual(test_base + 6 * 3600, found[0].start);
}

test "a repeat is skipped, but not before its CRIDs could be resolved" {
    var buffer: [256]u8 = undefined;
    var schedule = EitSchedule.init(std.testing.allocator);
    defer schedule.deinit();
    const section = testSection(&buffer, 1, 16, 16, &.{6});
    try std.testing.expect(schedule.record(section));
    // No authority yet: keep offering it.
    try std.testing.expect(schedule.record(section));
    // SDT other naming the service's authority.
    const sdt = [_]u8{ 0x46, 0xf0, 0, 0x10, 0x4f, 0xc3, 0, 0, 0x23, 0x3a, 0xff, 0x10, 0xbf, 0xfc, 0x80, 0x06, 0x73, 0x04, 'c', '4', '.', 'x', 0, 0, 0, 0 };
    schedule.recordAuthorities(&sdt);
    try std.testing.expectEqual(@as(u32, 1), schedule.authorities.count());
    try std.testing.expect(schedule.record(section));
    try std.testing.expect(!schedule.record(section));
    try std.testing.expectEqual(@as(u32, 1), schedule.new_sections);
}

test "a malformed section makes its segment unusable" {
    var buffer: [256]u8 = undefined;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var schedule = EitSchedule.init(std.testing.allocator);
    defer schedule.deinit();
    const section = testSection(&buffer, 1, 16, 16, &.{ 6, 7 });
    buffer[14 + 12 + 4] = 0xff; // the second start time is undefined
    _ = schedule.record(section);
    try std.testing.expectEqual(@as(usize, 0), (try schedule.completeSegments(arena.allocator())).len);
}
