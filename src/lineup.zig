const std = @import("std");
const db = @import("db.zig");
const dvb = @import("dvb.zig");

/// Resolves the *published* channel list from the received catalogue.
///
/// Duplicate LCNs are a normal, wanted property of the catalogue: receiving two
/// transmitter sites is how the regional variants of BBC ONE, ITV1 and friends
/// are obtained at all.  Nothing here removes a service from the catalogue.
/// This module answers a narrower question — when an external client (Plex, an
/// M3U player) asks for "channel 1", which of the received variants does it
/// get?
///
/// Precedence, highest first:
///   1. An explicit operator override (`channels.is_preferred_region`).
///   2. Transmitter order: the site configured first in the scan plan wins,
///      because the plan lists site one's targets ahead of site two's.
///   3. Channel id, purely so the result is stable between calls.
pub const Entry = struct {
    /// Borrowed from the caller's catalogue slice; this module allocates only
    /// the entry array itself.
    channel: db.KnownChannel,
    /// How many received services share this LCN, the published one included.
    /// A value above 1 means a regional choice was made.
    variant_count: u32,
};

/// DVB service types that represent television. Radio (2) and data (12) are
/// received and kept in the catalogue, but a TV lineup should not carry them.
pub fn isTelevision(service_type: ?u32) bool {
    const value = service_type orelse return false;
    return switch (value) {
        // Digital television, MPEG-2 HD, advanced codec SD, advanced codec HD.
        0x01, 0x11, 0x16, 0x19 => true,
        else => false,
    };
}

/// Digital radio and advanced-codec radio. Never in the Freeview lineup, but an
/// operator playlist may carry them.
pub fn isRadio(service_type: ?u32) bool {
    const value = service_type orelse return false;
    return value == 0x02 or value == 0x0A;
}

/// MPEG-2 HD and advanced-codec HD service types.
pub fn isHd(service_type: ?u32) bool {
    const value = service_type orelse return false;
    return value == 0x11 or value == 0x19;
}

/// The video codec a DVB service type implies, in HDHomeRun's lineup spelling.
pub fn videoCodec(service_type: ?u32) ?[]const u8 {
    const value = service_type orelse return null;
    return switch (value) {
        0x01, 0x11 => "MPEG2",
        0x16, 0x19 => "H264",
        else => null,
    };
}

/// Whether a catalogue entry belongs in an exported lineup at all. A service
/// a client cannot stream must not be offered: one outside the selected
/// transmitter plan is refused by the stream route, a stale one has left its
/// multiplex, a broadcaster-hidden one must not be presented, and an operator
/// may hide any other.
pub fn publishable(channel: db.KnownChannel, plan: *const dvb.ScanPlan) bool {
    if (!isTelevision(channel.service_type)) return false;
    return available(channel, plan);
}

/// Everything `publishable` asks of a service except that it be television:
/// it can be streamed, is still broadcast, and nobody has hidden it.
pub fn available(channel: db.KnownChannel, plan: *const dvb.ScanPlan) bool {
    if (channel.logical_channel_number == null) return false;
    if (channel.is_stale or channel.is_hidden or !channel.broadcast_visible) return false;
    return planRank(plan, channel.frequency_hz, channel.delivery_system) != std.math.maxInt(usize);
}

/// Position of a channel's multiplex within the ordered scan plan. Targets for
/// the first configured site come first, so a lower rank means a more preferred
/// transmitter. Anything outside the plan sorts last.
pub fn planRank(plan: *const dvb.ScanPlan, frequency_hz: u32, delivery_system: []const u8) usize {
    for (plan.slice(), 0..) |target, index| {
        if (target.frequency_hz == frequency_hz and
            std.mem.eql(u8, dvb.deliverySystemName(target.delivery_system), delivery_system)) return index;
    }
    return std.math.maxInt(usize);
}

const Candidate = struct {
    channel: db.KnownChannel,
    lcn: u32,
    rank: usize,
    preferred: bool,
};

fn before(_: void, a: Candidate, b: Candidate) bool {
    if (a.lcn != b.lcn) return a.lcn < b.lcn;
    if (a.preferred != b.preferred) return a.preferred;
    if (a.rank != b.rank) return a.rank < b.rank;
    return std.mem.order(u8, a.channel.id, b.channel.id) == .lt;
}

/// Returns one entry per LCN, ordered by LCN. The caller owns the returned
/// slice; the channels inside it remain owned by `channels`.
pub fn resolve(allocator: std.mem.Allocator, channels: []const db.KnownChannel, plan: *const dvb.ScanPlan) ![]Entry {
    return resolveServices(allocator, channels, plan, .{});
}

pub const Services = struct {
    /// Also resolve radio services, by the same rules, alongside television.
    radio: bool = false,
};

/// `resolve`, optionally widened to radio. Radio LCNs (700+) do not collide
/// with television ones, so one resolution covers both.
pub fn resolveServices(allocator: std.mem.Allocator, channels: []const db.KnownChannel, plan: *const dvb.ScanPlan, services: Services) ![]Entry {
    var candidates: std.ArrayList(Candidate) = .empty;
    defer candidates.deinit(allocator);
    for (channels) |channel| {
        const wanted = isTelevision(channel.service_type) or (services.radio and isRadio(channel.service_type));
        if (!wanted or !available(channel, plan)) continue;
        const lcn = channel.logical_channel_number orelse continue;
        try candidates.append(allocator, .{
            .channel = channel,
            .lcn = lcn,
            .rank = planRank(plan, channel.frequency_hz, channel.delivery_system),
            .preferred = channel.is_preferred_region,
        });
    }
    std.mem.sort(Candidate, candidates.items, {}, before);

    var result: std.ArrayList(Entry) = .empty;
    errdefer result.deinit(allocator);
    var index: usize = 0;
    while (index < candidates.items.len) {
        const lcn = candidates.items[index].lcn;
        var count: u32 = 0;
        while (index + count < candidates.items.len and candidates.items[index + count].lcn == lcn) count += 1;
        // The sort placed the winner first within each LCN run.
        try result.append(allocator, .{ .channel = candidates.items[index].channel, .variant_count = count });
        index += count;
    }
    return result.toOwnedSlice(allocator);
}

fn testChannel(id: []const u8, lcn: u32, frequency_hz: u32, preferred: bool, service_type: u32) db.KnownChannel {
    return .{
        .id = @constCast(id),
        .multiplex_id = @constCast("mux"),
        .logical_channel_number = lcn,
        .name = @constCast("Channel"),
        .provider = @constCast("Provider"),
        .service_type = service_type,
        .multiplex_name = @constCast("C22"),
        .transmitter_site = @constCast(""),
        .frequency_hz = frequency_hz,
        .delivery_system = @constCast("DVB-T"),
        .last_seen_at = @constCast(""),
        .is_preferred_region = preferred,
    };
}

fn testPlan(frequencies: []const u32) dvb.ScanPlan {
    var plan = dvb.ScanPlan{};
    for (frequencies) |frequency| {
        plan.appendUnique(.{
            .label = "test",
            .frequency_hz = frequency,
            .delivery_system = dvb.sys_dvbt,
            .code_rate_hp = 2,
            .modulation = 3,
            .transmission_mode = 1,
            .guard_interval = 0,
        }) catch unreachable;
    }
    return plan;
}

test "transmitter order decides a duplicate LCN" {
    // 482 MHz belongs to the first configured site, 522 MHz to the second.
    const plan = testPlan(&.{ 482_000_000, 522_000_000 });
    const channels = [_]db.KnownChannel{
        testChannel("b-east", 1, 522_000_000, false, 1),
        testChannel("a-yorks", 1, 482_000_000, false, 1),
    };
    const entries = try resolve(std.testing.allocator, &channels, &plan);
    defer std.testing.allocator.free(entries);
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("a-yorks", entries[0].channel.id);
    // Both variants stay in the catalogue; the entry reports that a choice was made.
    try std.testing.expectEqual(@as(u32, 2), entries[0].variant_count);
}

test "an operator override beats transmitter order" {
    const plan = testPlan(&.{ 482_000_000, 522_000_000 });
    const channels = [_]db.KnownChannel{
        testChannel("a-yorks", 1, 482_000_000, false, 1),
        testChannel("b-east", 1, 522_000_000, true, 1),
    };
    const entries = try resolve(std.testing.allocator, &channels, &plan);
    defer std.testing.allocator.free(entries);
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("b-east", entries[0].channel.id);
}

test "radio and data services stay out of a television lineup" {
    const plan = testPlan(&.{482_000_000});
    const channels = [_]db.KnownChannel{
        testChannel("tv", 1, 482_000_000, false, 1),
        testChannel("radio", 700, 482_000_000, false, 2),
        testChannel("data", 800, 482_000_000, false, 12),
        testChannel("hd", 101, 482_000_000, false, 0x19),
    };
    const entries = try resolve(std.testing.allocator, &channels, &plan);
    defer std.testing.allocator.free(entries);
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("tv", entries[0].channel.id);
    try std.testing.expectEqualStrings("hd", entries[1].channel.id);
}

test "entries are ordered by channel number" {
    const plan = testPlan(&.{482_000_000});
    const channels = [_]db.KnownChannel{
        testChannel("c", 30, 482_000_000, false, 1),
        testChannel("a", 2, 482_000_000, false, 1),
        testChannel("b", 9, 482_000_000, false, 1),
    };
    const entries = try resolve(std.testing.allocator, &channels, &plan);
    defer std.testing.allocator.free(entries);
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    try std.testing.expectEqual(@as(u32, 2), entries[0].channel.logical_channel_number.?);
    try std.testing.expectEqual(@as(u32, 9), entries[1].channel.logical_channel_number.?);
    try std.testing.expectEqual(@as(u32, 30), entries[2].channel.logical_channel_number.?);
    // A single received variant means no regional choice was involved.
    try std.testing.expectEqual(@as(u32, 1), entries[0].variant_count);
}

test "a channel the stream route would refuse is not published" {
    // Older catalogue rows can predate the current transmitter selection; the
    // stream route refuses them, so offering them to Plex only creates a
    // channel that always fails to tune.
    const plan = testPlan(&.{482_000_000});
    var stale = testChannel("stale", 6, 482_000_000, false, 1);
    stale.is_stale = true;
    var hidden = testChannel("hidden", 7, 482_000_000, false, 1);
    hidden.is_hidden = true;
    var invisible = testChannel("invisible", 8, 482_000_000, false, 1);
    invisible.broadcast_visible = false;
    const channels = [_]db.KnownChannel{
        testChannel("orphan", 5, 999_000_000, false, 1),
        stale,
        hidden,
        invisible,
        testChannel("kept", 9, 482_000_000, false, 1),
    };
    const entries = try resolve(std.testing.allocator, &channels, &plan);
    defer std.testing.allocator.free(entries);
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("kept", entries[0].channel.id);
}

test "a stale variant does not win its LCN over a live one" {
    const plan = testPlan(&.{ 482_000_000, 522_000_000 });
    var old = testChannel("a-old", 1, 482_000_000, true, 1);
    old.is_stale = true;
    const channels = [_]db.KnownChannel{ old, testChannel("b-live", 1, 522_000_000, false, 1) };
    const entries = try resolve(std.testing.allocator, &channels, &plan);
    defer std.testing.allocator.free(entries);
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("b-live", entries[0].channel.id);
}

test "hd services and codecs are reported in HDHomeRun's terms" {
    try std.testing.expect(isHd(0x19));
    try std.testing.expect(!isHd(0x16));
    try std.testing.expectEqualStrings("H264", videoCodec(0x19).?);
    try std.testing.expectEqualStrings("MPEG2", videoCodec(0x01).?);
    try std.testing.expect(videoCodec(0x02) == null);
}
