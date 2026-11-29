const std = @import("std");
const db = @import("db.zig");
const dvb = @import("dvb.zig");
const lineup = @import("lineup.zig");

/// Which received services can stand in for a channel when it cannot be
/// tuned, and in what order to try them.
///
/// Two kinds of stand-in exist:
///   - **Copies**, found automatically: the same service broadcast from another
///     transmitter. A copy shares the original network id, service id,
///     broadcast name and service type, so its content is identical. BBC TWO
///     from Belmont and from a relay is the usual case. Regional variants
///     (BBC ONE East and BBC ONE Yorkshire) carry different service ids and
///     names, so they are never copies: switching someone to another
///     region's news without asking would be wrong.
///   - **Fallbacks**, chosen by the operator (`channel_alternates`): anything
///     else worth showing rather than an error, such as the SD version of an
///     HD channel, or another region as a last resort.
///
/// Failover happens when a stream starts. Copies come first, and a copy on a
/// multiplex that is already tuned beats the channel itself, because joining
/// it costs no tuner. Fallbacks follow in the operator's order. Each multiplex
/// is tried once, and the list is capped so that a run of failed tunes cannot
/// outlast a client's patience.
pub const max_attempts = 4;

pub const Kind = enum {
    /// The channel the client asked for.
    requested,
    /// The same service from another transmitter.
    copy,
    /// An operator-chosen fallback.
    fallback,
};

pub const Candidate = struct {
    /// Borrowed from the caller's catalogue.
    channel: db.KnownChannel,
    kind: Kind,
};

/// A service can be streamed: it is still broadcast and its multiplex is in
/// the transmitter plan. Being hidden from lineups does not matter here; an
/// operator may hide a relay's copy to tidy the list and still want it as a
/// stand-in.
pub fn streamable(channel: db.KnownChannel, plan: *const dvb.ScanPlan) bool {
    if (channel.is_stale) return false;
    return lineup.planRank(plan, channel.frequency_hz, channel.delivery_system) != std.math.maxInt(usize);
}

/// `other` carries the same content as `channel` from another multiplex.
pub fn isCopy(channel: db.KnownChannel, other: db.KnownChannel) bool {
    if (std.mem.eql(u8, channel.id, other.id)) return false;
    if (std.mem.eql(u8, channel.multiplex_id, other.multiplex_id)) return false;
    if (channel.original_network_id != other.original_network_id or channel.service_id != other.service_id) return false;
    if (channel.service_type != other.service_type) return false;
    return std.mem.eql(u8, channelBroadcastName(channel), channelBroadcastName(other));
}

/// The broadcaster's name. Test fixtures and older callers may leave
/// `broadcast_name` empty, in which case the published name is it.
fn channelBroadcastName(channel: db.KnownChannel) []const u8 {
    return if (channel.broadcast_name.len > 0) channel.broadcast_name else channel.name;
}

/// Every copy of `channel` in `catalogue` that could be streamed, in
/// transmitter order. The caller owns the slice; its channels are borrowed.
pub fn copiesOf(allocator: std.mem.Allocator, catalogue: []const db.KnownChannel, plan: *const dvb.ScanPlan, channel: db.KnownChannel) ![]db.KnownChannel {
    var result: std.ArrayList(db.KnownChannel) = .empty;
    errdefer result.deinit(allocator);
    for (catalogue) |other| {
        if (isCopy(channel, other) and streamable(other, plan)) try result.append(allocator, other);
    }
    const Context = struct {
        plan: *const dvb.ScanPlan,
        fn lessThan(context: @This(), a: db.KnownChannel, b: db.KnownChannel) bool {
            const rank_a = lineup.planRank(context.plan, a.frequency_hz, a.delivery_system);
            const rank_b = lineup.planRank(context.plan, b.frequency_hz, b.delivery_system);
            if (rank_a != rank_b) return rank_a < rank_b;
            return std.mem.order(u8, a.id, b.id) == .lt;
        }
    };
    std.mem.sort(db.KnownChannel, result.items, Context{ .plan = plan }, Context.lessThan);
    return result.toOwnedSlice(allocator);
}

/// Reports whether a multiplex is already tuned and taking clients.
pub const Served = struct {
    context: *anyopaque,
    isServing: *const fn (context: *anyopaque, frequency_hz: u32, delivery_system: []const u8) bool,

    pub const none: Served = .{ .context = undefined, .isServing = neverServing };
    fn neverServing(_: *anyopaque, _: u32, _: []const u8) bool {
        return false;
    }
};

/// The services to try for `requested_id`, in order, at most `max_attempts`.
/// `fallback_ids` are the operator's stored fallbacks for it, in order. An
/// unknown id gives an empty list. The caller owns the slice; its channels
/// are borrowed from `catalogue`.
pub fn candidates(
    allocator: std.mem.Allocator,
    catalogue: []const db.KnownChannel,
    plan: *const dvb.ScanPlan,
    requested_id: []const u8,
    fallback_ids: []const []const u8,
    served: Served,
) ![]Candidate {
    const requested = for (catalogue) |channel| {
        if (std.mem.eql(u8, channel.id, requested_id)) break channel;
    } else return allocator.alloc(Candidate, 0);

    var result: std.ArrayList(Candidate) = .empty;
    errdefer result.deinit(allocator);

    const copies = try copiesOf(allocator, catalogue, plan, requested);
    defer allocator.free(copies);
    // A copy already on air goes ahead of everything else, because it costs
    // no tuner. Otherwise the requested service leads and copies follow in
    // transmitter order.
    const tuned_copy: ?usize = if (served.isServing(served.context, requested.frequency_hz, requested.delivery_system))
        null
    else for (copies, 0..) |copy, index| {
        if (served.isServing(served.context, copy.frequency_hz, copy.delivery_system)) break index;
    } else null;
    if (tuned_copy) |index| try add(allocator, &result, plan, copies[index], .copy);
    try add(allocator, &result, plan, requested, .requested);
    for (copies, 0..) |copy, index| {
        if (tuned_copy != null and tuned_copy.? == index) continue;
        try add(allocator, &result, plan, copy, .copy);
    }
    for (fallback_ids) |fallback_id| {
        for (catalogue) |channel| {
            if (std.mem.eql(u8, channel.id, fallback_id)) {
                try add(allocator, &result, plan, channel, .fallback);
                break;
            }
        }
    }
    if (result.items.len > max_attempts) result.shrinkRetainingCapacity(max_attempts);
    return result.toOwnedSlice(allocator);
}

/// Append a candidate unless it cannot be streamed or its multiplex is
/// already listed: a second service on a multiplex that just failed to tune
/// would fail the same way.
fn add(allocator: std.mem.Allocator, result: *std.ArrayList(Candidate), plan: *const dvb.ScanPlan, channel: db.KnownChannel, kind: Kind) !void {
    if (!streamable(channel, plan)) return;
    for (result.items) |existing| {
        if (std.mem.eql(u8, existing.channel.multiplex_id, channel.multiplex_id)) return;
    }
    try result.append(allocator, .{ .channel = channel, .kind = kind });
}

// ---- tests -----------------------------------------------------------------

fn testChannel(id: []const u8, multiplex: []const u8, frequency_hz: u32, name: []const u8, service_id: u16) db.KnownChannel {
    return .{
        .id = @constCast(id),
        .multiplex_id = @constCast(multiplex),
        .logical_channel_number = 2,
        .name = @constCast(name),
        .broadcast_name = @constCast(name),
        .provider = @constCast("BBC"),
        .service_type = 1,
        .multiplex_name = @constCast(multiplex),
        .transmitter_site = @constCast(""),
        .frequency_hz = frequency_hz,
        .delivery_system = @constCast("DVB-T"),
        .last_seen_at = @constCast(""),
        .is_preferred_region = false,
        .original_network_id = 0x233a,
        .service_id = service_id,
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

// Belmont's BBC A on 482 MHz, the Kings Lynn relay's on 634 MHz, and an HD
// multiplex on 530 MHz.
const belmont = 482_000_000;
const relay = 634_000_000;
const hd_mux = 530_000_000;

const test_catalogue = [_]db.KnownChannel{
    testChannel("two-belmont", "mux-belmont", belmont, "BBC TWO", 0x10bf),
    testChannel("two-relay", "mux-relay", relay, "BBC TWO", 0x10bf),
    testChannel("one-yorks", "mux-belmont", belmont, "BBC ONE Yk&Li", 0x104f),
    testChannel("one-east", "mux-relay", relay, "BBC ONE East", 0x1047),
    testChannel("two-hd", "mux-hd", hd_mux, "BBC TWO HD", 0x4440),
};

fn ids(list: []const Candidate, buffer: *[max_attempts][]const u8) []const []const u8 {
    for (list, 0..) |candidate, index| buffer[index] = candidate.channel.id;
    return buffer[0..list.len];
}

fn expectIds(expected: []const []const u8, list: []const Candidate) !void {
    var buffer: [max_attempts][]const u8 = undefined;
    const actual = ids(list, &buffer);
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "the same service from another transmitter is a copy, another region is not" {
    try std.testing.expect(isCopy(test_catalogue[0], test_catalogue[1]));
    try std.testing.expect(!isCopy(test_catalogue[2], test_catalogue[3]));
    try std.testing.expect(!isCopy(test_catalogue[0], test_catalogue[4]));
    try std.testing.expect(!isCopy(test_catalogue[0], test_catalogue[0]));
}

test "an operator's rename does not stop a copy being recognised" {
    var renamed = test_catalogue[0];
    renamed.name = @constCast("BBC Two");
    try std.testing.expect(isCopy(renamed, test_catalogue[1]));
}

test "the requested service leads, then its copies, then the operator's fallbacks" {
    const plan = testPlan(&.{ belmont, hd_mux, relay });
    const list = try candidates(std.testing.allocator, &test_catalogue, &plan, "two-belmont", &.{"two-hd"}, .none);
    defer std.testing.allocator.free(list);
    try expectIds(&.{ "two-belmont", "two-relay", "two-hd" }, list);
    try std.testing.expectEqual(Kind.requested, list[0].kind);
    try std.testing.expectEqual(Kind.copy, list[1].kind);
    try std.testing.expectEqual(Kind.fallback, list[2].kind);
}

test "a copy on a multiplex that is already tuned goes first" {
    const plan = testPlan(&.{ belmont, hd_mux, relay });
    const Tuned = struct {
        fn isServing(_: *anyopaque, frequency_hz: u32, _: []const u8) bool {
            return frequency_hz == relay;
        }
    };
    var unused: u8 = 0;
    const list = try candidates(std.testing.allocator, &test_catalogue, &plan, "two-belmont", &.{}, .{ .context = &unused, .isServing = Tuned.isServing });
    defer std.testing.allocator.free(list);
    try expectIds(&.{ "two-relay", "two-belmont" }, list);
}

test "a regional variant is only tried when the operator adds it" {
    const plan = testPlan(&.{ belmont, hd_mux, relay });
    const alone = try candidates(std.testing.allocator, &test_catalogue, &plan, "one-east", &.{}, .none);
    defer std.testing.allocator.free(alone);
    try expectIds(&.{"one-east"}, alone);
    const with = try candidates(std.testing.allocator, &test_catalogue, &plan, "one-east", &.{"one-yorks"}, .none);
    defer std.testing.allocator.free(with);
    try expectIds(&.{ "one-east", "one-yorks" }, with);
}

test "services outside the plan, stale ones and repeated multiplexes are skipped" {
    // The relay is not in this plan, so its copy cannot be streamed.
    const plan = testPlan(&.{ belmont, hd_mux });
    var catalogue = test_catalogue;
    catalogue[4].is_stale = true;
    // BBC ONE Yorkshire shares Belmont's multiplex with the requested BBC TWO.
    const list = try candidates(std.testing.allocator, &catalogue, &plan, "two-belmont", &.{ "two-hd", "one-yorks", "two-relay" }, .none);
    defer std.testing.allocator.free(list);
    try expectIds(&.{"two-belmont"}, list);
}

test "the list is capped and an unknown channel gives nothing" {
    var catalogue: [8]db.KnownChannel = undefined;
    var frequencies: [8]u32 = undefined;
    const names = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h" };
    for (&catalogue, &frequencies, names, 0..) |*channel, *frequency, name, index| {
        frequency.* = 474_000_000 + @as(u32, @intCast(index)) * 8_000_000;
        channel.* = testChannel(name, name, frequency.*, "Same", 0x1000);
    }
    const plan = testPlan(&frequencies);
    const list = try candidates(std.testing.allocator, &catalogue, &plan, "a", &.{}, .none);
    defer std.testing.allocator.free(list);
    try std.testing.expectEqual(@as(usize, max_attempts), list.len);
    const none = try candidates(std.testing.allocator, &catalogue, &plan, "missing", &.{}, .none);
    defer std.testing.allocator.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}
