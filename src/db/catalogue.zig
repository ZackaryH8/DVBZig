//! Received multiplexes and the channels found on them.

const std = @import("std");
const psi = @import("../psi.zig");
const c = @import("sqlite.zig");
const Database = @import("Database.zig");
const columnTextDup = @import("Database.zig").columnTextDup;
const bindInt = @import("statement.zig").bindInt;
const bindOptionalInt = @import("statement.zig").bindOptionalInt;
const bindOptionalText = @import("statement.zig").bindOptionalText;
const bindText = @import("statement.zig").bindText;
const testService = @import("test_fixtures.zig").testService;

pub const Multiplex = struct {
    frequency_hz: u32,
    bandwidth_hz: u32,
    delivery_system: []const u8,
    name: ?[]const u8 = null,
    transmitter_site: ?[]const u8 = null,
    network_id: ?u16 = null,
    transport_stream_id: ?u16 = null,
};

pub const KnownMultiplex = struct {
    id: []u8,
    frequency_hz: u32,
    bandwidth_hz: u32,
    delivery_system: []u8,
    name: []u8,
    last_seen_at: []u8,
    channel_count: u32,

    pub fn deinit(self: KnownMultiplex, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.delivery_system);
        allocator.free(self.name);
        allocator.free(self.last_seen_at);
    }
};

pub const KnownChannel = struct {
    id: []u8,
    multiplex_id: []u8,
    logical_channel_number: ?u32,
    name: []u8,
    provider: []u8,
    service_type: ?u32,
    multiplex_name: []u8,
    transmitter_site: []u8,
    frequency_hz: u32,
    delivery_system: []u8,
    last_seen_at: []u8,
    /// Operator override marking this service as the variant to publish for its
    /// LCN.  Duplicate LCNs across transmitter sites are expected and wanted —
    /// receiving both regional variants is the reason for a two-site plan — so
    /// this never removes a channel from the catalogue.  It only decides which
    /// one an exported lineup carries.
    is_preferred_region: bool,
    /// A complete rescan of its multiplex no longer lists this service.
    is_stale: bool = false,
    /// The broadcaster's visible_service_flag. Hidden services are kept but
    /// never presented to a client.
    broadcast_visible: bool = true,
    /// The operator removed this service from exported lineups.
    is_hidden: bool = false,
    /// The name the broadcaster gives the service. `name` is the published
    /// one: the operator's override when there is one, otherwise this.
    broadcast_name: []u8 = &.{},
    /// `name` is an operator override.
    has_display_name: bool = false,
    /// Two of the three parts of the DVB triplet. Identical copies of a
    /// service on another transmitter share both (see `alternates.zig`).
    original_network_id: u16 = 0,
    service_id: u16 = 0,

    pub fn deinit(self: KnownChannel, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.broadcast_name);
        allocator.free(self.multiplex_id);
        allocator.free(self.name);
        allocator.free(self.provider);
        allocator.free(self.multiplex_name);
        allocator.free(self.transmitter_site);
        allocator.free(self.delivery_system);
        allocator.free(self.last_seen_at);
    }
};

/// The subset of a received service required to start a live transport-stream
/// session. The display name is copied into the in-memory stream registry
/// before the detached worker starts.
pub const StreamChannel = struct {
    name: []u8,
    service_id: u16,
    pmt_pid: u16,
    frequency_hz: u32,
    bandwidth_hz: u32,
    delivery_system: DeliverySystem,

    pub fn deinit(self: StreamChannel, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
    }
};

pub const DeliverySystem = enum { dvbt, dvbt2 };

pub const CatalogueCounts = struct {
    multiplexes: u32,
    channels: u32,
};

pub fn catalogueCounts(self: Database) !CatalogueCounts {
    const multiplexes = try self.countRows("multiplexes");
    const channels = try self.countRows("channels");
    return .{ .multiplexes = multiplexes, .channels = channels };
}

/// The stable deterministic ID makes rescans update a received MUX rather
/// than accumulating duplicate rows (SQLite UNIQUE constraints treat NULL
/// PLP values as distinct).
pub fn upsertMultiplex(self: Database, multiplex: Multiplex) !void {
    var id_buffer: [80]u8 = undefined;
    const id = try multiplexId(&id_buffer, multiplex);
    const statement = try self.prepare(
        "INSERT INTO multiplexes(id, network_id, transport_stream_id, frequency_hz, bandwidth_hz, delivery_system, name, transmitter_site, last_seen_at) " ++
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, CURRENT_TIMESTAMP) " ++
            "ON CONFLICT(id) DO UPDATE SET " ++
            "network_id = COALESCE(excluded.network_id, multiplexes.network_id), " ++
            "transport_stream_id = COALESCE(excluded.transport_stream_id, multiplexes.transport_stream_id), " ++
            "name = COALESCE(excluded.name, multiplexes.name), transmitter_site = COALESCE(excluded.transmitter_site, multiplexes.transmitter_site), last_seen_at = CURRENT_TIMESTAMP;",
    );
    defer _ = c.sqlite3_finalize(statement);
    try bindText(statement, 1, id);
    try bindOptionalInt(statement, 2, multiplex.network_id);
    try bindOptionalInt(statement, 3, multiplex.transport_stream_id);
    try bindInt(statement, 4, multiplex.frequency_hz);
    try bindInt(statement, 5, multiplex.bandwidth_hz);
    try bindText(statement, 6, multiplex.delivery_system);
    if (multiplex.name) |name| {
        try bindText(statement, 7, name);
    } else if (c.sqlite3_bind_null(statement, 7) != c.SQLITE_OK) {
        return error.DatabaseError;
    }
    try bindOptionalText(statement, 8, multiplex.transmitter_site);
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
}

/// What one multiplex's scan did to the catalogue, for the scan summary.
pub const ServiceStats = struct {
    services: u32 = 0,
    without_lcn: u32 = 0,
    newly_stale: u32 = 0,
    tables_complete: bool = false,
};

/// Persist only complete service identities. A scan may receive a carrier
/// but not enough SI in its collection window; the multiplex remains a
/// valid received-MUX entry in that case, without inventing channels.
///
/// Only a catalogue built from complete tables is allowed to say that a
/// service has gone: its absence then means the broadcaster dropped it
/// (or moved it to another multiplex, which gives it a new identity), so
/// the old row is marked stale and leaves exported lineups. An incomplete
/// sample never removes anything and never erases a known LCN.
pub fn upsertDiscoveredServices(self: Database, multiplex: Multiplex, catalogue: psi.Catalogue) !ServiceStats {
    var stats = ServiceStats{ .tables_complete = catalogue.complete };
    var identified_multiplex = multiplex;
    identified_multiplex.network_id = catalogue.network_id;
    identified_multiplex.transport_stream_id = catalogue.transport_stream_id;
    try self.exec("BEGIN IMMEDIATE;");
    errdefer self.exec("ROLLBACK;") catch {};
    try self.upsertMultiplex(identified_multiplex);

    const original_network_id = catalogue.original_network_id orelse {
        try self.exec("COMMIT;");
        return stats;
    };
    const transport_stream_id = catalogue.transport_stream_id orelse {
        try self.exec("COMMIT;");
        return stats;
    };
    var multiplex_id_buffer: [80]u8 = undefined;
    const multiplex_id = try multiplexId(&multiplex_id_buffer, multiplex);
    const stale_before = try staleCount(self, multiplex_id);
    if (catalogue.complete and catalogue.services.len > 0) {
        const mark = try self.prepare("UPDATE channels SET is_stale = 1 WHERE multiplex_id = ?;");
        defer _ = c.sqlite3_finalize(mark);
        try bindText(mark, 1, multiplex_id);
        if (c.sqlite3_step(mark) != c.SQLITE_DONE) return error.DatabaseError;
    }
    for (catalogue.services) |service| {
        try upsertChannel(self, multiplex_id, original_network_id, transport_stream_id, service);
        stats.services += 1;
        if (service.logical_channel_number == null) stats.without_lcn += 1;
    }
    const stale_after = try staleCount(self, multiplex_id);
    stats.newly_stale = stale_after -| stale_before;
    try self.exec("COMMIT;");
    return stats;
}

pub fn staleCount(self: Database, multiplex_id: []const u8) !u32 {
    const statement = try self.prepare("SELECT COUNT(*) FROM channels WHERE multiplex_id = ? AND is_stale = 1;");
    defer _ = c.sqlite3_finalize(statement);
    try bindText(statement, 1, multiplex_id);
    if (c.sqlite3_step(statement) != c.SQLITE_ROW) return error.DatabaseError;
    return @intCast(c.sqlite3_column_int(statement, 0));
}

/// List the durable catalogue used by the operations UI. The query is
/// deliberately independent of a scan worker, so a completed scan remains
/// visible across process restarts.
pub fn listMultiplexes(self: Database) ![]KnownMultiplex {
    const statement = try self.prepare(
        "SELECT m.id, m.frequency_hz, m.bandwidth_hz, m.delivery_system, " ++
            "COALESCE(m.name, ''), COALESCE(m.last_seen_at, ''), COUNT(c.id) " ++
            "FROM multiplexes AS m LEFT JOIN channels AS c ON c.multiplex_id = m.id " ++
            "GROUP BY m.id ORDER BY m.frequency_hz;",
    );
    defer _ = c.sqlite3_finalize(statement);

    var result: std.ArrayList(KnownMultiplex) = .empty;
    errdefer {
        for (result.items) |multiplex| multiplex.deinit(self.allocator);
        result.deinit(self.allocator);
    }
    while (true) {
        const status = c.sqlite3_step(statement);
        if (status == c.SQLITE_DONE) break;
        if (status != c.SQLITE_ROW) return error.DatabaseError;
        try result.append(self.allocator, .{
            .id = try columnTextDup(self, statement, 0),
            .frequency_hz = @intCast(c.sqlite3_column_int(statement, 1)),
            .bandwidth_hz = @intCast(c.sqlite3_column_int(statement, 2)),
            .delivery_system = try columnTextDup(self, statement, 3),
            .name = try columnTextDup(self, statement, 4),
            .last_seen_at = try columnTextDup(self, statement, 5),
            .channel_count = @intCast(c.sqlite3_column_int(statement, 6)),
        });
    }
    return result.toOwnedSlice(self.allocator);
}

/// Channel records are populated by the PSI/SI scan stage. Returning an
/// empty list before that stage is intentional: the API never invents
/// services from a transmitter plan.
pub fn listChannels(self: Database) ![]KnownChannel {
    const statement = try self.prepare(
        "SELECT c.id, c.multiplex_id, c.logical_channel_number, COALESCE(c.display_name, c.name), " ++
            "COALESCE(c.provider, ''), c.service_type, COALESCE(m.name, ''), COALESCE(m.transmitter_site, ''), " ++
            "m.frequency_hz, m.delivery_system, COALESCE(c.last_seen_at, ''), c.is_preferred_region, " ++
            "c.is_stale, c.broadcast_visible, c.is_hidden, c.name, c.display_name IS NOT NULL, " ++
            "c.original_network_id, c.service_id " ++
            "FROM channels AS c JOIN multiplexes AS m ON m.id = c.multiplex_id " ++
            "ORDER BY c.logical_channel_number IS NULL, c.logical_channel_number, c.name;",
    );
    defer _ = c.sqlite3_finalize(statement);

    var result: std.ArrayList(KnownChannel) = .empty;
    errdefer {
        for (result.items) |channel| channel.deinit(self.allocator);
        result.deinit(self.allocator);
    }
    while (true) {
        const status = c.sqlite3_step(statement);
        if (status == c.SQLITE_DONE) break;
        if (status != c.SQLITE_ROW) return error.DatabaseError;
        try result.append(self.allocator, .{
            .id = try columnTextDup(self, statement, 0),
            .multiplex_id = try columnTextDup(self, statement, 1),
            .logical_channel_number = if (c.sqlite3_column_type(statement, 2) == c.SQLITE_NULL) null else @intCast(c.sqlite3_column_int(statement, 2)),
            .name = try columnTextDup(self, statement, 3),
            .provider = try columnTextDup(self, statement, 4),
            .service_type = if (c.sqlite3_column_type(statement, 5) == c.SQLITE_NULL) null else @intCast(c.sqlite3_column_int(statement, 5)),
            .multiplex_name = try columnTextDup(self, statement, 6),
            .transmitter_site = try columnTextDup(self, statement, 7),
            .frequency_hz = @intCast(c.sqlite3_column_int(statement, 8)),
            .delivery_system = try columnTextDup(self, statement, 9),
            .last_seen_at = try columnTextDup(self, statement, 10),
            .is_preferred_region = c.sqlite3_column_int(statement, 11) != 0,
            .is_stale = c.sqlite3_column_int(statement, 12) != 0,
            .broadcast_visible = c.sqlite3_column_int(statement, 13) != 0,
            .is_hidden = c.sqlite3_column_int(statement, 14) != 0,
            .broadcast_name = try columnTextDup(self, statement, 15),
            .has_display_name = c.sqlite3_column_int(statement, 16) != 0,
            .original_network_id = @intCast(c.sqlite3_column_int(statement, 17)),
            .service_id = @intCast(c.sqlite3_column_int(statement, 18)),
        });
    }
    return result.toOwnedSlice(self.allocator);
}

/// Mark one service as the published variant for its LCN, clearing the flag
/// from every sibling sharing that number.  Services without an LCN cannot
/// collide, so they are rejected rather than silently accepted.
pub fn setPreferredRegion(self: Database, channel_id: []const u8) !bool {
    const lcn = blk: {
        const statement = try self.prepare("SELECT logical_channel_number FROM channels WHERE id = ? LIMIT 1;");
        defer _ = c.sqlite3_finalize(statement);
        try bindText(statement, 1, channel_id);
        if (c.sqlite3_step(statement) != c.SQLITE_ROW) return false;
        if (c.sqlite3_column_type(statement, 0) == c.SQLITE_NULL) return error.InvalidState;
        break :blk c.sqlite3_column_int(statement, 0);
    };
    try self.exec("BEGIN IMMEDIATE;");
    errdefer self.exec("ROLLBACK;") catch {};
    {
        const statement = try self.prepare("UPDATE channels SET is_preferred_region = 0 WHERE logical_channel_number = ?;");
        defer _ = c.sqlite3_finalize(statement);
        try bindInt(statement, 1, @intCast(lcn));
        if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
    }
    {
        const statement = try self.prepare("UPDATE channels SET is_preferred_region = 1 WHERE id = ?;");
        defer _ = c.sqlite3_finalize(statement);
        try bindText(statement, 1, channel_id);
        if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
    }
    try self.exec("COMMIT;");
    return true;
}

/// Drop the override, returning the LCN to automatic transmitter-order
/// resolution.
pub fn clearPreferredRegion(self: Database, channel_id: []const u8) !bool {
    const statement = try self.prepare("UPDATE channels SET is_preferred_region = 0 WHERE id = ?;");
    defer _ = c.sqlite3_finalize(statement);
    try bindText(statement, 1, channel_id);
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
    return c.sqlite3_changes(self.handle) > 0;
}

/// Look up a service and its display name for a live session.
pub fn streamChannel(self: Database, channel_id: []const u8) !?StreamChannel {
    const statement = try self.prepare(
        "SELECT COALESCE(c.display_name, c.name), c.service_id, c.pmt_pid, m.frequency_hz, m.bandwidth_hz, m.delivery_system " ++
            "FROM channels AS c JOIN multiplexes AS m ON m.id = c.multiplex_id " ++
            "WHERE c.id = ? LIMIT 1;",
    );
    defer _ = c.sqlite3_finalize(statement);
    try bindText(statement, 1, channel_id);
    if (c.sqlite3_step(statement) == c.SQLITE_DONE) return null;
    if (c.sqlite3_column_type(statement, 2) == c.SQLITE_NULL) return error.InvalidState;
    const delivery = c.sqlite3_column_text(statement, 5) orelse return error.InvalidState;
    const delivery_system: DeliverySystem = if (std.mem.eql(u8, std.mem.span(delivery), "DVB-T")) .dvbt else if (std.mem.eql(u8, std.mem.span(delivery), "DVB-T2")) .dvbt2 else return error.InvalidState;
    return .{
        .name = try columnTextDup(self, statement, 0),
        .service_id = @intCast(c.sqlite3_column_int(statement, 1)),
        .pmt_pid = @intCast(c.sqlite3_column_int(statement, 2)),
        .frequency_hz = @intCast(c.sqlite3_column_int(statement, 3)),
        .bandwidth_hz = @intCast(c.sqlite3_column_int(statement, 4)),
        .delivery_system = delivery_system,
    };
}

pub fn setChannelHidden(self: Database, channel_id: []const u8, hidden: bool) !bool {
    const statement = try self.prepare("UPDATE channels SET is_hidden = ? WHERE id = ?;");
    defer _ = c.sqlite3_finalize(statement);
    try bindInt(statement, 1, if (hidden) 1 else 0);
    try bindText(statement, 2, channel_id);
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
    return c.sqlite3_changes(self.handle) > 0;
}

/// Set or clear (null) the operator's name for a service. A rescan rewrites
/// the broadcast name but leaves this alone.
pub fn setDisplayName(self: Database, channel_id: []const u8, display_name: ?[]const u8) !bool {
    const statement = try self.prepare("UPDATE channels SET display_name = ? WHERE id = ?;");
    defer _ = c.sqlite3_finalize(statement);
    try bindOptionalText(statement, 1, display_name);
    try bindText(statement, 2, channel_id);
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
    return c.sqlite3_changes(self.handle) > 0;
}

/// A service's published and broadcast names, for finding its picon.
pub const ChannelNames = struct {
    name: []u8,
    broadcast_name: []u8,

    pub fn deinit(self: ChannelNames, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.broadcast_name);
    }
};

pub fn channelNames(self: Database, channel_id: []const u8) !?ChannelNames {
    const statement = try self.prepare("SELECT COALESCE(display_name, name), name FROM channels WHERE id = ?;");
    defer _ = c.sqlite3_finalize(statement);
    try bindText(statement, 1, channel_id);
    if (c.sqlite3_step(statement) != c.SQLITE_ROW) return null;
    const name = try columnTextDup(self, statement, 0);
    errdefer self.allocator.free(name);
    return .{ .name = name, .broadcast_name = try columnTextDup(self, statement, 1) };
}

/// One operator-chosen fallback for a channel.
pub const ChannelAlternate = struct {
    channel_id: []u8,
    alternate_id: []u8,

    pub fn deinit(self: ChannelAlternate, allocator: std.mem.Allocator) void {
        allocator.free(self.channel_id);
        allocator.free(self.alternate_id);
    }
};

/// Every stored fallback, grouped by channel and in the order they are tried.
pub fn listAlternates(self: Database) ![]ChannelAlternate {
    return queryAlternates(self, null);
}

/// The fallbacks of one channel, in the order they are tried.
pub fn alternatesOf(self: Database, channel_id: []const u8) ![]ChannelAlternate {
    return queryAlternates(self, channel_id);
}

fn queryAlternates(self: Database, channel_id: ?[]const u8) ![]ChannelAlternate {
    const statement = try self.prepare(
        "SELECT channel_id, alternate_id FROM channel_alternates " ++
            "WHERE ?1 IS NULL OR channel_id = ?1 ORDER BY channel_id, position;",
    );
    defer _ = c.sqlite3_finalize(statement);
    try bindOptionalText(statement, 1, channel_id);
    var result: std.ArrayList(ChannelAlternate) = .empty;
    errdefer {
        for (result.items) |item| item.deinit(self.allocator);
        result.deinit(self.allocator);
    }
    while (true) {
        const status = c.sqlite3_step(statement);
        if (status == c.SQLITE_DONE) break;
        if (status != c.SQLITE_ROW) return error.DatabaseError;
        const owner = try columnTextDup(self, statement, 0);
        errdefer self.allocator.free(owner);
        try result.append(self.allocator, .{ .channel_id = owner, .alternate_id = try columnTextDup(self, statement, 1) });
    }
    return result.toOwnedSlice(self.allocator);
}

/// Replace a channel's fallbacks with `alternate_ids`, in that order. Returns
/// false for an unknown channel; an id naming no service, the channel itself,
/// or a repeat is `error.InvalidValue`, and nothing changes.
pub fn setAlternates(self: Database, channel_id: []const u8, alternate_ids: []const []const u8) !bool {
    {
        const statement = try self.prepare("SELECT 1 FROM channels WHERE id = ?;");
        defer _ = c.sqlite3_finalize(statement);
        try bindText(statement, 1, channel_id);
        if (c.sqlite3_step(statement) != c.SQLITE_ROW) return false;
    }
    try self.exec("BEGIN IMMEDIATE;");
    errdefer self.exec("ROLLBACK;") catch {};
    {
        const statement = try self.prepare("DELETE FROM channel_alternates WHERE channel_id = ?;");
        defer _ = c.sqlite3_finalize(statement);
        try bindText(statement, 1, channel_id);
        if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
    }
    const insert = try self.prepare(
        "INSERT INTO channel_alternates(channel_id, alternate_id, position) " ++
            "SELECT ?1, id, ?3 FROM channels WHERE id = ?2;",
    );
    defer _ = c.sqlite3_finalize(insert);
    for (alternate_ids, 0..) |alternate_id, position| {
        _ = c.sqlite3_reset(insert);
        try bindText(insert, 1, channel_id);
        try bindText(insert, 2, alternate_id);
        try bindInt(insert, 3, @intCast(position));
        switch (c.sqlite3_step(insert)) {
            c.SQLITE_DONE => {},
            c.SQLITE_CONSTRAINT => return error.InvalidValue,
            else => return error.DatabaseError,
        }
        if (c.sqlite3_changes(self.handle) != 1) return error.InvalidValue;
    }
    try self.exec("COMMIT;");
    return true;
}

pub fn upsertChannel(self: Database, multiplex_id: []const u8, original_network_id: u16, transport_stream_id: u16, service: psi.Service) !void {
    var id_buffer: [72]u8 = undefined;
    const id = try channelId(&id_buffer, original_network_id, transport_stream_id, service.service_id);
    const statement = try self.prepare(
        "INSERT INTO channels(id, multiplex_id, original_network_id, transport_stream_id, service_id, logical_channel_number, name, provider, service_type, pmt_pid, broadcast_visible, default_authority, is_stale, last_seen_at) " ++
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, CURRENT_TIMESTAMP) " ++
            "ON CONFLICT(original_network_id, transport_stream_id, service_id) DO UPDATE SET " ++
            // A sample that missed the NIT must not erase a known channel
            // number: losing it drops the service from every export.
            "multiplex_id = excluded.multiplex_id, logical_channel_number = COALESCE(excluded.logical_channel_number, channels.logical_channel_number), " ++
            "broadcast_visible = CASE WHEN excluded.logical_channel_number IS NULL THEN channels.broadcast_visible ELSE excluded.broadcast_visible END, " ++
            "name = excluded.name, provider = excluded.provider, service_type = excluded.service_type, " ++
            "default_authority = COALESCE(excluded.default_authority, channels.default_authority), " ++
            "pmt_pid = excluded.pmt_pid, is_stale = 0, last_seen_at = CURRENT_TIMESTAMP;",
    );
    defer _ = c.sqlite3_finalize(statement);
    try bindText(statement, 1, id);
    try bindText(statement, 2, multiplex_id);
    try bindInt(statement, 3, original_network_id);
    try bindInt(statement, 4, transport_stream_id);
    try bindInt(statement, 5, service.service_id);
    try bindOptionalInt(statement, 6, service.logical_channel_number);
    try bindText(statement, 7, service.name.slice());
    try bindText(statement, 8, service.provider.slice());
    try bindOptionalInt(statement, 9, service.service_type);
    try bindInt(statement, 10, service.pmt_pid);
    try bindInt(statement, 11, if (service.lcn_visible) 1 else 0);
    try bindOptionalText(statement, 12, if (service.default_authority.len > 0) service.default_authority.slice() else null);
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.DatabaseError;
}

fn multiplexId(buffer: []u8, multiplex: Multiplex) ![]const u8 {
    return std.fmt.bufPrint(buffer, "mux-{s}-{d}-{d}", .{
        multiplex.delivery_system,
        multiplex.frequency_hz,
        multiplex.bandwidth_hz,
    });
}

pub fn channelId(buffer: []u8, original_network_id: u16, transport_stream_id: u16, service_id: u16) ![]const u8 {
    return std.fmt.bufPrint(buffer, "service-{d}-{d}-{d}", .{ original_network_id, transport_stream_id, service_id });
}

test "received multiplexes are durable catalogue entries" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const database = try Database.init(std.testing.allocator, std.testing.io, path_buffer[0..path_len]);
    defer database.deinit();

    try database.upsertMultiplex(.{
        .frequency_hz = 482_000_000,
        .bandwidth_hz = 8_000_000,
        .delivery_system = "DVB-T",
        .name = "C22 BBC A",
    });
    const multiplexes = try database.listMultiplexes();
    defer {
        for (multiplexes) |multiplex| multiplex.deinit(std.testing.allocator);
        std.testing.allocator.free(multiplexes);
    }
    try std.testing.expectEqual(@as(usize, 1), multiplexes.len);
    try std.testing.expectEqualStrings("mux-DVB-T-482000000-8000000", multiplexes[0].id);
    try std.testing.expectEqualStrings("C22 BBC A", multiplexes[0].name);
    try std.testing.expectEqual(@as(u32, 0), multiplexes[0].channel_count);
}

test "PSI services persist with their stable DVB identity and LCN" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const database = try Database.init(std.testing.allocator, std.testing.io, path_buffer[0..path_len]);
    defer database.deinit();

    var services = try std.testing.allocator.alloc(psi.Service, 1);
    defer std.testing.allocator.free(services);
    services[0] = .{
        .service_id = 0x2001,
        .pmt_pid = 0x0100,
        .service_type = 1,
        .logical_channel_number = 1,
    };
    @memcpy(services[0].name.bytes[0..7], "BBC One");
    services[0].name.len = 7;
    @memcpy(services[0].provider.bytes[0..3], "BBC");
    services[0].provider.len = 3;

    _ = try database.upsertDiscoveredServices(.{
        .frequency_hz = 482_000_000,
        .bandwidth_hz = 8_000_000,
        .delivery_system = "DVB-T",
        .name = "C22 BBC A",
    }, .{
        .network_id = 0x2333,
        .original_network_id = 0x2333,
        .transport_stream_id = 0x1001,
        .services = services,
    });
    const channels = try database.listChannels();
    defer {
        for (channels) |channel| channel.deinit(std.testing.allocator);
        std.testing.allocator.free(channels);
    }
    try std.testing.expectEqual(@as(usize, 1), channels.len);
    try std.testing.expectEqualStrings("service-9011-4097-8193", channels[0].id);
    try std.testing.expectEqual(@as(?u32, 1), channels[0].logical_channel_number);
    try std.testing.expectEqualStrings("BBC One", channels[0].name);
    const stream = try database.streamChannel(channels[0].id) orelse return error.TestUnexpectedResult;
    defer stream.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u16, 0x2001), stream.service_id);
    try std.testing.expectEqual(@as(u16, 0x0100), stream.pmt_pid);
    try std.testing.expectEqual(@as(u32, 482_000_000), stream.frequency_hz);
    try std.testing.expectEqual(DeliverySystem.dvbt, stream.delivery_system);
}

test "a rescan that misses the NIT keeps known channel numbers" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const database = try Database.init(std.testing.allocator, std.testing.io, path_buffer[0..path_len]);
    defer database.deinit();
    const mux = Multiplex{ .frequency_hz = 514_000_000, .bandwidth_hz = 8_000_000, .delivery_system = "DVB-T" };

    var first = [_]psi.Service{testService(0x3001, 30, "Channel")};
    _ = try database.upsertDiscoveredServices(mux, .{ .original_network_id = 0x233a, .transport_stream_id = 0x3000, .services = &first, .complete = true });
    var thin = [_]psi.Service{testService(0x3001, null, "Channel")};
    const stats = try database.upsertDiscoveredServices(mux, .{ .original_network_id = 0x233a, .transport_stream_id = 0x3000, .services = &thin });
    try std.testing.expectEqual(@as(u32, 1), stats.without_lcn);

    const channels = try database.listChannels();
    defer {
        for (channels) |channel| channel.deinit(std.testing.allocator);
        std.testing.allocator.free(channels);
    }
    try std.testing.expectEqual(@as(?u32, 30), channels[0].logical_channel_number);
}

test "only a complete rescan marks a vanished service stale, and a later sighting revives it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const database = try Database.init(std.testing.allocator, std.testing.io, path_buffer[0..path_len]);
    defer database.deinit();
    const mux = Multiplex{ .frequency_hz = 514_000_000, .bandwidth_hz = 8_000_000, .delivery_system = "DVB-T" };

    var both = [_]psi.Service{ testService(0x3001, 30, "Stays"), testService(0x3002, 31, "Leaves") };
    _ = try database.upsertDiscoveredServices(mux, .{ .original_network_id = 0x233a, .transport_stream_id = 0x3000, .services = &both, .complete = true });
    var one = [_]psi.Service{testService(0x3001, 30, "Stays")};
    // An incomplete sample proves nothing about the missing service.
    var stats = try database.upsertDiscoveredServices(mux, .{ .original_network_id = 0x233a, .transport_stream_id = 0x3000, .services = &one });
    try std.testing.expectEqual(@as(u32, 0), stats.newly_stale);
    stats = try database.upsertDiscoveredServices(mux, .{ .original_network_id = 0x233a, .transport_stream_id = 0x3000, .services = &one, .complete = true });
    try std.testing.expectEqual(@as(u32, 1), stats.newly_stale);
    {
        const channels = try database.listChannels();
        defer {
            for (channels) |channel| channel.deinit(std.testing.allocator);
            std.testing.allocator.free(channels);
        }
        for (channels) |channel| try std.testing.expectEqual(std.mem.eql(u8, channel.name, "Leaves"), channel.is_stale);
    }
    _ = try database.upsertDiscoveredServices(mux, .{ .original_network_id = 0x233a, .transport_stream_id = 0x3000, .services = &both, .complete = true });
    const channels = try database.listChannels();
    defer {
        for (channels) |channel| channel.deinit(std.testing.allocator);
        std.testing.allocator.free(channels);
    }
    for (channels) |channel| try std.testing.expect(!channel.is_stale);
}

test "an operator name survives a rescan and fallbacks keep their order" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const database = try Database.init(std.testing.allocator, std.testing.io, path_buffer[0..path_len]);
    defer database.deinit();

    var services = [_]psi.Service{ testService(0x10bf, 2, "BBC TWO"), testService(0x10c0, 3, "BBC THREE"), testService(0x10c1, 4, "BBC FOUR") };
    const multiplex: Multiplex = .{ .frequency_hz = 482_000_000, .bandwidth_hz = 8_000_000, .delivery_system = "DVB-T" };
    const catalogue: psi.Catalogue = .{ .network_id = 0x233a, .original_network_id = 0x233a, .transport_stream_id = 0x104f, .services = &services };
    _ = try database.upsertDiscoveredServices(multiplex, catalogue);
    try std.testing.expect(try database.setDisplayName("service-9018-4175-4287", "BBC Two"));
    try std.testing.expect(!try database.setDisplayName("service-0-0-0", "Nothing"));
    _ = try database.upsertDiscoveredServices(multiplex, catalogue);

    const channels = try database.listChannels();
    defer {
        for (channels) |channel| channel.deinit(std.testing.allocator);
        std.testing.allocator.free(channels);
    }
    for (channels) |channel| if (std.mem.eql(u8, channel.id, "service-9018-4175-4287")) {
        try std.testing.expectEqualStrings("BBC Two", channel.name);
        try std.testing.expectEqualStrings("BBC TWO", channel.broadcast_name);
        try std.testing.expect(channel.has_display_name);
        try std.testing.expectEqual(@as(u16, 0x10bf), channel.service_id);
    };
    const stream = (try database.streamChannel("service-9018-4175-4287")).?;
    defer stream.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("BBC Two", stream.name);

    const two = "service-9018-4175-4287";
    try std.testing.expect(try database.setAlternates(two, &.{ "service-9018-4175-4289", "service-9018-4175-4288" }));
    try std.testing.expectError(error.InvalidValue, database.setAlternates(two, &.{two}));
    try std.testing.expectError(error.InvalidValue, database.setAlternates(two, &.{"service-0-0-0"}));
    const stored = try database.alternatesOf(two);
    defer {
        for (stored) |item| item.deinit(std.testing.allocator);
        std.testing.allocator.free(stored);
    }
    // The rejected replacements rolled back; the first list stands.
    try std.testing.expectEqual(@as(usize, 2), stored.len);
    try std.testing.expectEqualStrings("service-9018-4175-4289", stored[0].alternate_id);
    try std.testing.expectEqualStrings("service-9018-4175-4288", stored[1].alternate_id);
}
