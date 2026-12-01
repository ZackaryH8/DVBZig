//! Event Information Table events and their descriptors.

const std = @import("std");
const appendBounded = @import("text.zig").appendBounded;
const decodeDvbText = @import("text.zig").decodeDvbText;
const TimestampText = @import("time.zig").TimestampText;

pub const max_eit_events = 1536;
const max_categories = 16;

pub const EventText = struct {
    bytes: [256]u8 = @splat(0),
    len: u16 = 0,

    pub fn slice(self: *const EventText) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn setDvb(self: *EventText, value: []const u8) void {
        self.len = 0;
        self.appendDvb(value);
    }

    fn appendDvb(self: *EventText, value: []const u8) void {
        var decoded: [768]u8 = undefined;
        self.len = appendBounded(&self.bytes, self.len, decodeDvbText(value, &decoded));
        std.mem.replaceScalar(u8, self.bytes[0..self.len], '\n', ' ');
    }
};

pub const EventDescription = struct {
    bytes: [768]u8 = @splat(0),
    len: u16 = 0,

    pub fn slice(self: *const EventDescription) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn setDvb(self: *EventDescription, value: []const u8) void {
        self.len = 0;
        self.appendDvb(value);
    }

    fn appendDvb(self: *EventDescription, value: []const u8) void {
        var decoded: [768]u8 = undefined;
        self.len = appendBounded(&self.bytes, self.len, decodeDvbText(value, &decoded));
    }
};

/// A TV-Anytime content reference identifier (ETSI TS 102 323), as carried
/// by the DVB content_identifier_descriptor (0x76) and, for its authority, the
/// default_authority_descriptor (0x73). The bytes are plain ASCII, not DVB
/// text, and CRIDs compare case-insensitively, so they are stored lower-cased:
/// two showings of one episode must produce the same string.
///
/// A CRID that does not fit, or that contains anything but printable ASCII, is
/// dropped rather than truncated. A truncated CRID would silently match the
/// wrong series.
pub const Crid = struct {
    bytes: [max_crid_len]u8 = @splat(0),
    len: u8 = 0,

    pub const max_crid_len = 64;

    pub fn slice(self: *const Crid) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn set(self: *Crid, value: []const u8) void {
        self.len = 0;
        if (value.len == 0 or value.len > max_crid_len) return;
        for (value) |byte| if (byte < 0x21 or byte > 0x7e) return;
        for (value, 0..) |byte, index| self.bytes[index] = std.ascii.toLower(byte);
        self.len = @intCast(value.len);
    }
};

pub const EitEvent = struct {
    original_network_id: u16,
    transport_stream_id: u16,
    service_id: u16,
    event_id: u16,
    table_id: u8,
    version: u8,
    running_status: u8,
    start_at: TimestampText = .{},
    end_at: TimestampText = .{},
    title: EventText = .{},
    subtitle: EventText = .{},
    description: EventDescription = .{},
    categories: [max_categories]u8 = @splat(0),
    category_count: u8 = 0,
    has_subtitles: bool = false,
    has_audio_description: bool = false,
    /// This showing's programme (episode) CRID, as broadcast: either
    /// `authority/data` or, far more often on Freeview, `/data` relative to
    /// the service's default authority from the SDT.
    programme_crid: Crid = .{},
    /// The series this programme belongs to, in the same form.
    series_crid: Crid = .{},
};

pub fn isEitTable(table_id: u8) bool {
    return (table_id >= 0x4e and table_id <= 0x6f);
}

pub fn parseEventDescriptors(event: *EitEvent, descriptors: []const u8) void {
    var offset: usize = 0;
    while (offset + 2 <= descriptors.len) {
        const tag = descriptors[offset];
        const length: usize = descriptors[offset + 1];
        offset += 2;
        if (offset + length > descriptors.len) return;
        const descriptor = descriptors[offset .. offset + length];
        switch (tag) {
            0x4d => parseShortEventDescriptor(event, descriptor),
            0x4e => parseExtendedEventDescriptor(event, descriptor),
            0x50 => parseComponentDescriptor(event, descriptor),
            0x54 => parseContentDescriptor(event, descriptor),
            0x76 => parseContentIdentifierDescriptor(event, descriptor),
            else => {},
        }
        offset += length;
    }
}

fn parseShortEventDescriptor(event: *EitEvent, descriptor: []const u8) void {
    if (descriptor.len < 5) return;
    var offset: usize = 3; // ISO 639 language code
    const title_length: usize = descriptor[offset];
    offset += 1;
    if (offset + title_length > descriptor.len) return;
    event.title.setDvb(descriptor[offset .. offset + title_length]);
    offset += title_length;
    if (offset >= descriptor.len) return;
    const text_length: usize = descriptor[offset];
    offset += 1;
    if (offset + text_length > descriptor.len) return;
    event.description.setDvb(descriptor[offset .. offset + text_length]);
}

fn parseExtendedEventDescriptor(event: *EitEvent, descriptor: []const u8) void {
    if (descriptor.len < 6) return;
    var offset: usize = 4; // descriptor number/last plus ISO 639 language code
    const items_length: usize = descriptor[offset];
    offset += 1;
    if (offset + items_length > descriptor.len) return;
    offset += items_length;
    if (offset >= descriptor.len) return;
    const text_length: usize = descriptor[offset];
    offset += 1;
    if (offset + text_length > descriptor.len) return;
    event.description.appendDvb(descriptor[offset .. offset + text_length]);
}

fn parseComponentDescriptor(event: *EitEvent, descriptor: []const u8) void {
    if (descriptor.len < 6) return;
    const stream_content: u4 = @truncate(descriptor[0]);
    const stream_content_ext: u4 = @intCast(descriptor[0] >> 4);
    const component_type = descriptor[1];
    if (isAudioDescription(stream_content, stream_content_ext, component_type)) event.has_audio_description = true;
    if (stream_content == 0x3 and isSubtitles(component_type)) event.has_subtitles = true;
}

/// Audio description for the visually impaired: EN 300 468 V1.17.1 table 26
/// and, for receiver-mix and broadcast-mix, tables J.1 and J.2.
fn isAudioDescription(stream_content: u4, stream_content_ext: u4, component_type: u8) bool {
    return switch (stream_content) {
        0x2 => switch (component_type) { // MPEG-1 Layer 2
            0x40, 0x47, 0x48 => true,
            else => false, // 0x41 is for the hard of hearing, 0x42 supplementary
        },
        0x4 => component_type == 0x90 or component_type & 0xf8 == 0x50 or component_type & 0xf8 == 0xd0, // (E-)AC-3
        0x6 => switch (component_type) { // HE-AAC
            0x40, 0x44, 0x47...0x4a => true,
            else => false,
        },
        0x7 => component_type & 0x78 == 0x08 or component_type & 0x78 == 0x28, // DTS
        0x9 => stream_content_ext == 0x1 and switch (component_type) { // AC-4, DTS-UHD
            0x06...0x0d, 0x16...0x1d => true,
            else => false,
        },
        else => false,
    };
}

/// EN 300 468 V1.17.1 table 26, stream_content 0x3: EBU Teletext subtitles,
/// and DVB subtitles with and without provision for the hard of hearing. The
/// subtitling_descriptor is no use here: table 12 allows it only in a PMT.
fn isSubtitles(component_type: u8) bool {
    return switch (component_type) {
        0x01, 0x10...0x16, 0x20...0x26 => true,
        else => false,
    };
}

fn parseContentDescriptor(event: *EitEvent, descriptor: []const u8) void {
    var offset: usize = 0;
    while (offset + 2 <= descriptor.len and event.category_count < event.categories.len) : (offset += 2) {
        event.categories[event.category_count] = descriptor[offset] >> 4;
        event.category_count += 1;
    }
}

/// ETSI TS 102 323 section 12.1. Each entry is a type, a location, and either
/// the CRID text inline (location 0) or a reference into a Content
/// Identifier Table (location 1), which is not read and so is skipped. Types
/// 0x01/0x02 are the TV-Anytime programme and series CRIDs. 0x31/0x32 are
/// user-private values, assumed to be the UK's equivalents: the document that
/// assigns them (the DTG D-Book) is not public.
fn parseContentIdentifierDescriptor(event: *EitEvent, descriptor: []const u8) void {
    var offset: usize = 0;
    while (offset < descriptor.len) {
        const crid_type = descriptor[offset] >> 2;
        const location = descriptor[offset] & 0x03;
        offset += 1;
        switch (location) {
            0 => {
                if (offset >= descriptor.len) return;
                const length: usize = descriptor[offset];
                offset += 1;
                if (offset + length > descriptor.len) return;
                const crid = descriptor[offset .. offset + length];
                offset += length;
                switch (crid_type) {
                    0x01, 0x31 => event.programme_crid.set(crid),
                    0x02, 0x32 => event.series_crid.set(crid),
                    else => {},
                }
            },
            1 => offset += 2,
            else => return, // reserved: the rest of the loop cannot be framed
        }
    }
}

/// The default_authority_descriptor (0x73) body: the authority name that a
/// relative CRID (one starting with `/`) is resolved against.
pub fn parseDefaultAuthority(authority: *Crid, descriptor: []const u8) void {
    authority.set(descriptor);
}

/// The full `crid://authority/data` form of a broadcast CRID, or null when it
/// is relative and no authority is known. CRIDs from different broadcasters
/// can share a relative part, so a relative CRID must not be published as if
/// it were unique.
pub fn resolveCrid(buffer: []u8, crid: []const u8, default_authority: []const u8) ?[]const u8 {
    if (crid.len == 0) return null;
    const prefix = "crid://";
    if (std.ascii.startsWithIgnoreCase(crid, prefix)) return std.fmt.bufPrint(buffer, "{s}", .{crid}) catch null;
    if (crid[0] == '/') {
        if (default_authority.len == 0) return null;
        return std.fmt.bufPrint(buffer, prefix ++ "{s}{s}", .{ default_authority, crid }) catch null;
    }
    // Without a slash there is no authority, only data. One broadcaster sends
    // these; taking the data for an authority would name a different thing.
    if (std.mem.indexOfScalar(u8, crid, '/') == null) return null;
    return std.fmt.bufPrint(buffer, prefix ++ "{s}", .{crid}) catch null;
}

fn testEvent() EitEvent {
    return .{ .original_network_id = 1, .transport_stream_id = 1, .service_id = 1, .event_id = 1, .table_id = 0x4e, .version = 0, .running_status = 4 };
}

test "content identifier descriptor yields lower-cased programme and series CRIDs" {
    var event = testEvent();
    // tag 0x76: [type 0x31, loc 0] "/1ABC23", [type 0x32, loc 0] "/KM2X", and
    // a CIT reference (type 0x33, loc 1) that must be stepped over.
    const descriptors = [_]u8{ 0x76, 19, 0x31 << 2, 7, '/', '1', 'A', 'B', 'C', '2', '3', 0x33 << 2 | 1, 0x00, 0x01, 0x32 << 2, 5, '/', 'K', 'M', '2', 'X' };
    parseEventDescriptors(&event, &descriptors);
    try std.testing.expectEqualStrings("/1abc23", event.programme_crid.slice());
    try std.testing.expectEqualStrings("/km2x", event.series_crid.slice());
}

test "a truncated or non-ASCII CRID is dropped, not stored partially" {
    var event = testEvent();
    const truncated = [_]u8{ 0x76, 4, 0x31 << 2, 9, '/', 'A' };
    parseEventDescriptors(&event, &truncated);
    try std.testing.expectEqual(@as(u8, 0), event.programme_crid.len);
    const binary = [_]u8{ 0x76, 4, 0x32 << 2, 2, '/', 0xc3 };
    parseEventDescriptors(&event, &binary);
    try std.testing.expectEqual(@as(u8, 0), event.series_crid.len);
}

test "relative CRIDs resolve against the default authority" {
    var buffer: [160]u8 = undefined;
    try std.testing.expectEqualStrings("crid://fp.bbc.co.uk/1abc23", resolveCrid(&buffer, "/1abc23", "fp.bbc.co.uk").?);
    try std.testing.expectEqualStrings("crid://itv.com/x", resolveCrid(&buffer, "itv.com/x", "").?);
    try std.testing.expectEqualStrings("crid://c4.com/y", resolveCrid(&buffer, "crid://c4.com/y", "other").?);
    try std.testing.expect(resolveCrid(&buffer, "/1abc23", "") == null);
    try std.testing.expect(resolveCrid(&buffer, "TBN110052480636", "www.tbnuk.org") == null);
    try std.testing.expect(resolveCrid(&buffer, "", "fp.bbc.co.uk") == null);
}

fn testComponent(content: u8, component_type: u8) EitEvent {
    var event = testEvent();
    parseEventDescriptors(&event, &.{ 0x50, 6, content, component_type, 1, 'e', 'n', 'g' });
    return event;
}

test "EN 300 468 tables 26, J.1 and J.2: audio description components" {
    const described = [_][2]u8{
        .{ 0xf2, 0x40 }, .{ 0xf2, 0x47 }, .{ 0xf2, 0x48 }, .{ 0xf4, 0x90 }, .{ 0xf4, 0x52 }, .{ 0xf4, 0xd2 },
        .{ 0xf6, 0x40 }, .{ 0xf6, 0x44 }, .{ 0xf6, 0x47 }, .{ 0xf6, 0x48 }, .{ 0xf6, 0x49 }, .{ 0xf6, 0x4a },
        .{ 0xf7, 0x09 }, .{ 0xf7, 0xa9 }, .{ 0x19, 0x0c }, .{ 0x19, 0x16 },
    };
    for (described) |code| try std.testing.expect(testComponent(code[0], code[1]).has_audio_description);
    const others = [_][2]u8{
        .{ 0xf2, 0x03 }, .{ 0xf2, 0x41 }, .{ 0xf2, 0x42 }, .{ 0xf2, 0x46 }, .{ 0xf2, 0x49 }, .{ 0xf4, 0x42 },
        .{ 0xf6, 0x41 }, .{ 0xf6, 0x42 }, .{ 0xf6, 0x43 }, .{ 0xf6, 0x45 }, .{ 0xf6, 0x46 }, .{ 0xf6, 0x4b },
        .{ 0xf5, 0x40 }, .{ 0x09, 0x0c }, .{ 0x19, 0x0e },
    };
    for (others) |code| try std.testing.expect(!testComponent(code[0], code[1]).has_audio_description);
}

test "EN 300 468 table 26: subtitle components" {
    for ([_]u8{ 0x01, 0x10, 0x16, 0x20, 0x26 }) |code| try std.testing.expect(testComponent(0xf3, code).has_subtitles);
    for ([_]u8{ 0x02, 0x0f, 0x17, 0x27, 0x30, 0x40 }) |code| try std.testing.expect(!testComponent(0xf3, code).has_subtitles);
    try std.testing.expect(!testComponent(0xf1, 0x10).has_subtitles);
}
