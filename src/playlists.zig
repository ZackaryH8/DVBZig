const std = @import("std");
const db = @import("db.zig");
const dvb = @import("dvb.zig");
const lineup = @import("lineup.zig");

/// Turns stored playlist definitions into numbered channel lists.
///
/// There is always one built-in playlist, the Freeview lineup: every TV
/// channel at its broadcast number, one regional variant per number, exactly
/// as `lineup.resolve` chooses. Operator playlists sit beside it and never
/// change it. One of them may be made the default, which is what the root
/// export paths (and so Plex) serve.
///
/// A playlist is either
///   - rules: a filter over the resolved lineup (SD / HD / radio, an LCN range,
///     a name or provider match). It is evaluated on every request, so it
///     follows rescans with no editing.
///   - manual: an ordered list of services. It names services rather than
///     numbers, so it can carry both regional variants of one LCN.
///
/// Numbering is the broadcast LCN or a count from a starting number, and a
/// manual entry can pin its own number. Numbers are unique within a playlist,
/// because an HDHomeRun client tunes by number: a clash keeps the earlier
/// entry's number and moves the later one past the end of the list.
pub const builtin_slug = "freeview";
pub const builtin_name = "Freeview";

pub const Item = struct {
    /// Borrowed from the caller's catalogue.
    channel: db.KnownChannel,
    number: u32,
    /// How many received services share this channel's LCN; above 1 means a
    /// regional choice was made. Only the built-in and rule playlists resolve
    /// regions, so a manual entry always reports 1.
    variant_count: u32 = 1,
    /// The number differs from the one the playlist asked for, because an
    /// earlier entry already had it.
    renumbered: bool = false,
};

pub const Published = struct {
    /// Null for the built-in lineup.
    id: ?u32,
    slug: []const u8,
    name: []const u8,
    items: []Item,
};

pub const max_slug_len = 40;
pub const max_name_len = 60;
pub const max_members = 2000;
pub const max_number = 9999;

/// A URL-safe playlist name: lowercase letters, digits and inner hyphens.
pub fn validSlug(slug: []const u8) bool {
    if (slug.len == 0 or slug.len > max_slug_len) return false;
    if (slug[0] == '-' or slug[slug.len - 1] == '-') return false;
    if (std.mem.eql(u8, slug, builtin_slug)) return false;
    for (slug) |byte| switch (byte) {
        'a'...'z', '0'...'9', '-' => {},
        else => return false,
    };
    return true;
}

pub fn builtin(allocator: std.mem.Allocator, catalogue: []const db.KnownChannel, plan: *const dvb.ScanPlan) !Published {
    const entries = try lineup.resolve(allocator, catalogue, plan);
    const items = try allocator.alloc(Item, entries.len);
    for (entries, items) |entry, *item| item.* = .{
        .channel = entry.channel,
        .number = entry.channel.logical_channel_number.?,
        .variant_count = entry.variant_count,
    };
    return .{ .id = null, .slug = builtin_slug, .name = builtin_name, .items = items };
}

pub fn build(allocator: std.mem.Allocator, catalogue: []const db.KnownChannel, plan: *const dvb.ScanPlan, playlist: db.Playlist) !Published {
    const items = switch (playlist.input.kind) {
        .rules => try buildRules(allocator, catalogue, plan, playlist.input),
        .manual => try buildManual(allocator, catalogue, plan, playlist.input),
    };
    return .{ .id = playlist.id, .slug = playlist.input.slug, .name = playlist.input.name, .items = items };
}

/// Every playlist, the built-in first, in display order.
pub fn all(allocator: std.mem.Allocator, database: db.Database, catalogue: []const db.KnownChannel, plan: *const dvb.ScanPlan) ![]Published {
    const stored = try database.listPlaylists(allocator);
    const result = try allocator.alloc(Published, stored.len + 1);
    result[0] = try builtin(allocator, catalogue, plan);
    for (stored, result[1..]) |playlist, *published| published.* = try build(allocator, catalogue, plan, playlist);
    return result;
}

/// The playlist a slug names; null slug means the default one. Returns null
/// for an unknown slug. A default that has since been deleted falls back to
/// the built-in lineup (the schema clears it, but never serve nothing).
pub fn lookup(allocator: std.mem.Allocator, database: db.Database, catalogue: []const db.KnownChannel, plan: *const dvb.ScanPlan, slug: ?[]const u8) !?Published {
    if (slug) |wanted| if (std.mem.eql(u8, wanted, builtin_slug)) return try builtin(allocator, catalogue, plan);
    const default_id = if (slug == null) try database.defaultPlaylistId() else null;
    if (slug == null and default_id == null) return try builtin(allocator, catalogue, plan);
    const stored = try database.listPlaylists(allocator);
    for (stored) |playlist| {
        const matches = if (slug) |wanted| std.mem.eql(u8, playlist.input.slug, wanted) else playlist.id == default_id.?;
        if (matches) return try build(allocator, catalogue, plan, playlist);
    }
    return if (slug == null) try builtin(allocator, catalogue, plan) else null;
}

/// Find the entry a client tuned by number.
pub fn findNumber(published: Published, number: u32) ?Item {
    for (published.items) |item| if (item.number == number) return item;
    return null;
}

fn buildRules(allocator: std.mem.Allocator, catalogue: []const db.KnownChannel, plan: *const dvb.ScanPlan, input: db.PlaylistInput) ![]Item {
    const entries = try lineup.resolveServices(allocator, catalogue, plan, .{ .radio = input.include_radio });
    var items: std.ArrayList(Item) = .empty;
    for (entries) |entry| {
        const channel = entry.channel;
        const lcn = channel.logical_channel_number.?;
        const wanted = if (lineup.isRadio(channel.service_type))
            input.include_radio
        else if (lineup.isHd(channel.service_type))
            input.include_hd
        else
            input.include_sd;
        if (!wanted) continue;
        if (input.lcn_from) |from| if (lcn < from) continue;
        if (input.lcn_to) |to| if (lcn > to) continue;
        if (input.match_text.len > 0 and
            std.ascii.indexOfIgnoreCase(channel.name, input.match_text) == null and
            std.ascii.indexOfIgnoreCase(channel.provider, input.match_text) == null) continue;
        try items.append(allocator, .{
            .channel = channel,
            .number = switch (input.numbering) {
                .broadcast => lcn,
                .sequential => input.number_start + @as(u32, @intCast(items.items.len)),
            },
            .variant_count = entry.variant_count,
        });
    }
    // Resolution yields one entry per LCN, and sequential numbers are distinct
    // by construction, so a rule playlist never needs renumbering.
    return items.toOwnedSlice(allocator);
}

fn buildManual(allocator: std.mem.Allocator, catalogue: []const db.KnownChannel, plan: *const dvb.ScanPlan, input: db.PlaylistInput) ![]Item {
    var by_id = std.StringHashMap(db.KnownChannel).init(allocator);
    defer by_id.deinit();
    for (catalogue) |channel| try by_id.put(channel.id, channel);

    const Wanted = struct { channel: db.KnownChannel, number: u32, pinned: bool };
    var wanted: std.ArrayList(Wanted) = .empty;
    defer wanted.deinit(allocator);
    for (input.members) |member| {
        const channel = by_id.get(member.channel_id) orelse continue;
        // A listed service that has since left its multiplex, been hidden, or
        // fallen outside the transmitter plan cannot be streamed; skip it but
        // keep it listed, so it returns when the service does.
        if (!lineup.isTelevision(channel.service_type) and !lineup.isRadio(channel.service_type)) continue;
        if (!lineup.available(channel, plan)) continue;
        const number = member.number orelse switch (input.numbering) {
            .broadcast => channel.logical_channel_number.?,
            .sequential => input.number_start + @as(u32, @intCast(wanted.items.len)),
        };
        try wanted.append(allocator, .{ .channel = channel, .number = number, .pinned = member.number != null });
    }

    // Pinned numbers are claimed first: a number the operator typed in beats
    // one that was merely derived. Within each class, list order decides.
    var taken = std.AutoHashMap(u32, void).init(allocator);
    defer taken.deinit();
    const assigned = try allocator.alloc(?u32, wanted.items.len);
    defer allocator.free(assigned);
    @memset(assigned, null);
    var highest: u32 = 0;
    for ([_]bool{ true, false }) |pinned_pass| {
        for (wanted.items, assigned) |entry, *slot| {
            if (entry.pinned != pinned_pass or slot.* != null) continue;
            if (taken.contains(entry.number)) continue;
            try taken.put(entry.number, {});
            slot.* = entry.number;
            highest = @max(highest, entry.number);
        }
    }
    const items = try allocator.alloc(Item, wanted.items.len);
    for (wanted.items, assigned, items) |entry, slot, *item| {
        const number = slot orelse blk: {
            highest += 1;
            break :blk highest;
        };
        item.* = .{ .channel = entry.channel, .number = number, .renumbered = slot == null };
    }
    return items;
}

// ---- tests -----------------------------------------------------------------

fn testChannel(id: []const u8, lcn: u32, name: []const u8, service_type: u32) db.KnownChannel {
    return .{
        .id = @constCast(id),
        .multiplex_id = @constCast("mux"),
        .logical_channel_number = lcn,
        .name = @constCast(name),
        .provider = @constCast("Provider"),
        .service_type = service_type,
        .multiplex_name = @constCast("C22"),
        .transmitter_site = @constCast(""),
        .frequency_hz = 482_000_000,
        .delivery_system = @constCast("DVB-T"),
        .last_seen_at = @constCast(""),
        .is_preferred_region = false,
    };
}

fn testPlan() dvb.ScanPlan {
    var plan = dvb.ScanPlan{};
    plan.appendUnique(.{
        .label = "test",
        .frequency_hz = 482_000_000,
        .delivery_system = dvb.sys_dvbt,
        .code_rate_hp = 2,
        .modulation = 3,
        .transmission_mode = 1,
        .guard_interval = 0,
    }) catch unreachable;
    return plan;
}

const test_catalogue = [_]db.KnownChannel{
    testChannel("bbc1", 1, "BBC ONE", 0x01),
    testChannel("bbc2", 2, "BBC TWO", 0x01),
    testChannel("cbbc", 201, "CBBC", 0x16),
    testChannel("cbeebies", 202, "CBeebies", 0x16),
    testChannel("bbc1hd", 101, "BBC ONE HD", 0x19),
    testChannel("radio1", 700, "BBC Radio 1", 0x02),
};

fn testPlaylist(input: db.PlaylistInput) db.Playlist {
    return .{ .id = 7, .position = 0, .input = input };
}

test "slugs are url safe and cannot shadow the built-in lineup" {
    try std.testing.expect(validSlug("kids"));
    try std.testing.expect(validSlug("sport-2"));
    try std.testing.expect(!validSlug(""));
    try std.testing.expect(!validSlug("Kids"));
    try std.testing.expect(!validSlug("-kids"));
    try std.testing.expect(!validSlug("kids/../x"));
    try std.testing.expect(!validSlug(builtin_slug));
}

test "the built-in playlist is the resolved lineup at broadcast numbers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const plan = testPlan();
    const published = try builtin(arena.allocator(), &test_catalogue, &plan);
    // Radio stays out of the Freeview lineup.
    try std.testing.expectEqual(@as(usize, 5), published.items.len);
    try std.testing.expectEqual(@as(u32, 1), published.items[0].number);
    try std.testing.expectEqual(@as(u32, 202), published.items[4].number);
}

test "a rule playlist filters by kind and number range" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const plan = testPlan();
    const kids = try build(arena.allocator(), &test_catalogue, &plan, testPlaylist(.{
        .slug = "kids",
        .name = "Kids",
        .kind = .rules,
        .lcn_from = 200,
        .lcn_to = 229,
    }));
    try std.testing.expectEqual(@as(usize, 2), kids.items.len);
    try std.testing.expectEqualStrings("cbbc", kids.items[0].channel.id);

    const hd = try build(arena.allocator(), &test_catalogue, &plan, testPlaylist(.{ .slug = "hd", .name = "HD", .kind = .rules, .include_sd = false }));
    try std.testing.expectEqual(@as(usize, 1), hd.items.len);
    try std.testing.expectEqualStrings("bbc1hd", hd.items[0].channel.id);

    const radio = try build(arena.allocator(), &test_catalogue, &plan, testPlaylist(.{
        .slug = "radio",
        .name = "Radio",
        .kind = .rules,
        .include_sd = false,
        .include_hd = false,
        .include_radio = true,
    }));
    try std.testing.expectEqual(@as(usize, 1), radio.items.len);
    try std.testing.expectEqual(@as(u32, 700), radio.items[0].number);
}

test "a rule playlist can match names and number from a start" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const plan = testPlan();
    const bbc = try build(arena.allocator(), &test_catalogue, &plan, testPlaylist(.{
        .slug = "bbc",
        .name = "BBC",
        .kind = .rules,
        .numbering = .sequential,
        .number_start = 10,
        .match_text = "bbc one",
    }));
    try std.testing.expectEqual(@as(usize, 2), bbc.items.len);
    try std.testing.expectEqual(@as(u32, 10), bbc.items[0].number);
    try std.testing.expectEqual(@as(u32, 11), bbc.items[1].number);
}

test "a manual playlist keeps its order and pinned numbers win a clash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const plan = testPlan();
    const members = [_]db.PlaylistMember{
        .{ .channel_id = "cbeebies" },
        .{ .channel_id = "bbc2" },
        .{ .channel_id = "missing" },
        .{ .channel_id = "cbbc", .number = 202 },
    };
    const published = try build(arena.allocator(), &test_catalogue, &plan, testPlaylist(.{ .slug = "mine", .name = "Mine", .members = &members }));
    try std.testing.expectEqual(@as(usize, 3), published.items.len);
    // CBeebies wanted 202 by broadcast number, but CBBC pinned it.
    try std.testing.expectEqualStrings("cbeebies", published.items[0].channel.id);
    try std.testing.expect(published.items[0].renumbered);
    try std.testing.expectEqual(@as(u32, 203), published.items[0].number);
    try std.testing.expectEqual(@as(u32, 2), published.items[1].number);
    try std.testing.expectEqual(@as(u32, 202), published.items[2].number);
}

test "a manual playlist can carry both regional variants of one number" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const plan = testPlan();
    const catalogue = [_]db.KnownChannel{
        testChannel("bbc1-yorks", 1, "BBC ONE Yorks", 0x01),
        testChannel("bbc1-east", 1, "BBC ONE East", 0x01),
    };
    const members = [_]db.PlaylistMember{ .{ .channel_id = "bbc1-yorks" }, .{ .channel_id = "bbc1-east" } };
    const published = try build(arena.allocator(), &catalogue, &plan, testPlaylist(.{
        .slug = "regions",
        .name = "Regions",
        .numbering = .sequential,
        .members = &members,
    }));
    try std.testing.expectEqual(@as(usize, 2), published.items.len);
    try std.testing.expectEqual(@as(u32, 1), published.items[0].number);
    try std.testing.expectEqual(@as(u32, 2), published.items[1].number);
    try std.testing.expect(!published.items[1].renumbered);
}

test "a hidden or stale member is skipped, not published" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const plan = testPlan();
    var hidden = testChannel("hidden", 5, "Hidden", 0x01);
    hidden.is_hidden = true;
    var stale = testChannel("stale", 6, "Stale", 0x01);
    stale.is_stale = true;
    const catalogue = [_]db.KnownChannel{ hidden, stale, testChannel("kept", 7, "Kept", 0x01) };
    const members = [_]db.PlaylistMember{ .{ .channel_id = "hidden" }, .{ .channel_id = "stale" }, .{ .channel_id = "kept" } };
    const published = try build(arena.allocator(), &catalogue, &plan, testPlaylist(.{ .slug = "x", .name = "X", .members = &members }));
    try std.testing.expectEqual(@as(usize, 1), published.items.len);
    try std.testing.expectEqualStrings("kept", published.items[0].channel.id);
}
