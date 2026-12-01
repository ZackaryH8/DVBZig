//! A bounded decoder for the three SI tables that identify services on a DVB
//! transport. It accepts arbitrary packet boundaries and only commits a table
//! after its MPEG-2 CRC is valid.

const std = @import("std");
const Catalogue = @import("catalogue.zig").Catalogue;
const Lcn = @import("catalogue.zig").Lcn;
const Service = @import("catalogue.zig").Service;
const max_lcns = @import("catalogue.zig").max_lcns;
const max_services = @import("catalogue.zig").max_services;
const EitEvent = @import("eit.zig").EitEvent;
const EventText = @import("eit.zig").EventText;
const isEitTable = @import("eit.zig").isEitTable;
const max_eit_events = @import("eit.zig").max_eit_events;
const parseEventDescriptors = @import("eit.zig").parseEventDescriptors;
const parseDefaultAuthority = @import("eit.zig").parseDefaultAuthority;
const Crid = @import("eit.zig").Crid;
const EitSchedule = @import("EitSchedule.zig");
const Text = @import("text.zig").Text;
const decodeBcd = @import("time.zig").decodeBcd;
const mjdToUnixSeconds = @import("time.zig").mjdToUnixSeconds;
const setTimestamp = @import("time.zig").setTimestamp;
const SectionAssembler = @import("ts.zig").SectionAssembler;
const TableProgress = @import("ts.zig").TableProgress;
const appendCrc = @import("ts.zig").appendCrc;
const packetFor = @import("ts.zig").packetFor;
const packet_size = @import("ts.zig").packet_size;
const readU16 = @import("ts.zig").readU16;
const sectionCrcValid = @import("ts.zig").sectionCrcValid;

const Parser = @This();

const TransportAuthority = struct { transport_stream_id: u16, original_network_id: u16, authority: Crid };

pat: SectionAssembler = .{},
sdt: SectionAssembler = .{},
nit: SectionAssembler = .{},
eit: SectionAssembler = .{},
network_id: ?u16 = null,
original_network_id: ?u16 = null,
transport_stream_id: ?u16 = null,
services: [max_services]Service = undefined,
service_count: usize = 0,
lcns: [max_lcns]Lcn = undefined,
lcn_count: usize = 0,
epg_events: [max_eit_events]EitEvent = undefined,
epg_event_count: usize = 0,
/// Default CRID authorities from the NIT, used for any service whose SDT
/// entry carries none. The descriptor may be in the SDT (per service), the
/// NIT transport loop (per multiplex) or the NIT first loop (the whole
/// network). That the most specific one wins is assumed.
transport_authorities: [16]TransportAuthority = undefined,
transport_authority_count: usize = 0,
network_authority: Crid = .{},
pat_progress: TableProgress = .{},
sdt_progress: TableProgress = .{},
nit_progress: TableProgress = .{},
/// When set, the schedule is tracked here and repeated sections are skipped.
/// Only a guide grab needs it; a scan's short sample does not.
schedule: ?*EitSchedule = null,

/// PAT, SDT actual and NIT actual have each been received in full. NIT
/// actual carries the UK logical channel numbers, so this is the point at
/// which a scan knows everything it is going to learn about the services.
pub fn siComplete(self: *const Parser) bool {
    return self.pat_progress.complete() and self.sdt_progress.complete() and self.nit_progress.complete();
}

pub fn feed(self: *Parser, packet: []const u8) void {
    if (packet.len != packet_size or packet[0] != 0x47) return;
    if (packet[1] & 0x80 != 0) return; // transport error indicator

    const payload_unit_start = packet[1] & 0x40 != 0;
    const pid: u16 = (@as(u16, packet[1] & 0x1f) << 8) | packet[2];
    const adaptation_control = (packet[3] >> 4) & 0x03;
    if (adaptation_control == 0 or adaptation_control == 2) return;
    var offset: usize = 4;
    if (adaptation_control == 3) {
        if (offset >= packet.len) return;
        const adaptation_length = packet[offset];
        offset += 1 + adaptation_length;
        if (offset > packet.len) return;
    }
    if (offset == packet.len) return;

    const section_assembler = self.assemblerFor(pid) orelse return;
    const continuity_counter: u4 = @intCast(packet[3] & 0x0f);
    if (section_assembler.last_continuity_counter) |previous| {
        if (continuity_counter == previous) return; // duplicate packet
        if (continuity_counter != (previous +% 1)) section_assembler.reset();
    }
    section_assembler.last_continuity_counter = continuity_counter;

    const payload = packet[offset..];
    if (payload_unit_start) {
        if (payload.len == 0) return;
        const pointer: usize = payload[0];
        if (pointer + 1 > payload.len) {
            section_assembler.reset();
            return;
        }
        self.consume(section_assembler, payload[1 .. 1 + pointer]);
        // The pointer field terminates the previous section; any partial
        // bytes cannot belong to the new table section.
        section_assembler.reset();
        self.consume(section_assembler, payload[1 + pointer ..]);
    } else {
        self.consume(section_assembler, payload);
    }
}

pub fn catalogue(self: *const Parser, allocator: std.mem.Allocator) !Catalogue {
    var count: usize = 0;
    for (self.services[0..self.service_count]) |service| {
        if (service.pmt_pid != 0 and service.name.len > 0) count += 1;
    }
    const services = try allocator.alloc(Service, count);
    // The event copy below can fail, and a Catalogue is only returned
    // whole -- so there would be no owner left to free this.
    errdefer allocator.free(services);
    var index: usize = 0;
    for (self.services[0..self.service_count]) |service| {
        if (service.pmt_pid == 0 or service.name.len == 0) continue;
        services[index] = service;
        if (service.default_authority.len == 0) services[index].default_authority = self.inheritedAuthority();
        index += 1;
    }
    return .{
        .network_id = self.network_id,
        .original_network_id = self.original_network_id orelse self.network_id,
        .transport_stream_id = self.transport_stream_id,
        .services = services,
        .epg_events = try allocator.dupe(EitEvent, self.epg_events[0..self.epg_event_count]),
        .complete = self.siComplete(),
    };
}

pub fn epgEventCount(self: *const Parser) usize {
    return self.epg_event_count;
}

/// True once `addEitEvent` has to start discarding events. A scan's short
/// SI sample never reaches this; a full EPG grab reads an eight-day
/// schedule and does, which is what `drainEpgEvents` is for.
pub fn epgBatchFull(self: *const Parser) bool {
    return self.epg_event_count == self.epg_events.len;
}

/// Hand the collected events to a caller that persists them now, and start
/// a fresh batch. The returned slice aliases the parser's own storage, so
/// it is only valid until the next `feed`. Draining also forgets what has
/// been seen, so a repeating EIT cycle re-delivers events the caller has
/// already stored; that is harmless because the store upserts them.
pub fn drainEpgEvents(self: *Parser) []const EitEvent {
    const drained = self.epg_events[0..self.epg_event_count];
    self.epg_event_count = 0;
    return drained;
}

/// A matching LCN is the useful completion signal for the bounded SI
/// sample.  It remains correct whichever order PAT, SDT, and NIT arrive.
pub fn hasLcnForDiscoveredService(self: *const Parser) bool {
    for (self.services[0..self.service_count]) |service| {
        if (service.pmt_pid != 0 and service.name.len > 0 and service.logical_channel_number != null) return true;
    }
    return false;
}

fn assemblerFor(self: *Parser, pid: u16) ?*SectionAssembler {
    return switch (pid) {
        0x0000 => &self.pat,
        0x0010 => &self.nit,
        0x0011 => &self.sdt,
        0x0012 => &self.eit,
        else => null,
    };
}

fn consume(self: *Parser, section_assembler: *SectionAssembler, bytes: []const u8) void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        if (section_assembler.len == 0 and bytes[offset] == 0xff) return;
        if (section_assembler.len == section_assembler.bytes.len) {
            section_assembler.reset();
            return;
        }
        section_assembler.bytes[section_assembler.len] = bytes[offset];
        section_assembler.len += 1;
        offset += 1;
        if (section_assembler.len == 3) {
            const section_length = (@as(usize, section_assembler.bytes[1] & 0x0f) << 8) | section_assembler.bytes[2];
            const total = 3 + section_length;
            if (section_length < 4 or total > section_assembler.bytes.len) {
                section_assembler.reset();
                return;
            }
            section_assembler.expected_len = total;
        }
        if (section_assembler.expected_len) |expected| {
            if (section_assembler.len == expected) {
                self.parseSection(section_assembler.bytes[0..expected]);
                section_assembler.reset();
            }
        }
    }
}

fn parseSection(self: *Parser, section: []const u8) void {
    if (!sectionCrcValid(section)) return;
    switch (section[0]) {
        0x00 => self.parsePat(section),
        0x40 => self.parseNit(section),
        // Some broadcasters place the transport carrying the service in
        // NIT other rather than NIT actual. The descriptor payload has
        // the same layout, and LCN matching below remains constrained by
        // transport stream and original network IDs.
        0x41 => self.parseNit(section),
        0x42 => {
            if (self.schedule) |schedule| schedule.recordAuthorities(section);
            self.parseSdt(section);
        },
        0x46 => if (self.schedule) |schedule| schedule.recordAuthorities(section),
        0x4e...0x6f => self.parseEit(section),
        else => {},
    }
}

fn parsePat(self: *Parser, section: []const u8) void {
    if (section.len < 12 or section[1] & 0x80 == 0) return;
    if (section[5] & 0x01 == 0) return; // not yet applicable
    self.pat_progress.record(section);
    self.transport_stream_id = readU16(section[3..5]);
    self.applyLcns();
    var offset: usize = 8;
    const end = section.len - 4;
    while (offset + 4 <= end) : (offset += 4) {
        const service_id = readU16(section[offset .. offset + 2]);
        if (service_id == 0) continue; // NIT PID entry
        const service = self.serviceFor(service_id) orelse continue;
        service.pmt_pid = readU16(section[offset + 2 .. offset + 4]) & 0x1fff;
    }
}

fn parseSdt(self: *Parser, section: []const u8) void {
    if (section.len < 15 or section[1] & 0x80 == 0) return;
    if (section[5] & 0x01 == 0) return;
    self.sdt_progress.record(section);
    self.transport_stream_id = readU16(section[3..5]);
    self.original_network_id = readU16(section[8..10]);
    self.applyLcns();
    var offset: usize = 11;
    const end = section.len - 4;
    while (offset + 5 <= end) {
        const service_id = readU16(section[offset .. offset + 2]);
        const descriptors_length = (@as(usize, section[offset + 3] & 0x0f) << 8) | section[offset + 4];
        offset += 5;
        if (offset + descriptors_length > end) return;
        const service = self.serviceFor(service_id) orelse {
            offset += descriptors_length;
            continue;
        };
        self.parseServiceDescriptors(service, section[offset .. offset + descriptors_length]);
        offset += descriptors_length;
    }
}

fn parseNit(self: *Parser, section: []const u8) void {
    if (section.len < 16 or section[1] & 0x80 == 0) return;
    if (section[5] & 0x01 == 0) return;
    // Only NIT actual gates completion; NIT other is a bonus source of
    // LCNs and may legitimately never arrive.
    if (section[0] == 0x40) self.nit_progress.record(section);
    self.network_id = readU16(section[3..5]);
    self.applyLcns();
    const end = section.len - 4;
    const network_descriptors_length = (@as(usize, section[8] & 0x0f) << 8) | section[9];
    if (section[0] == 0x40 and 10 + network_descriptors_length <= end) {
        var cursor: usize = 10;
        while (cursor + 2 <= 10 + network_descriptors_length) {
            const tag = section[cursor];
            const length: usize = section[cursor + 1];
            cursor += 2;
            if (cursor + length > 10 + network_descriptors_length) break;
            if (tag == 0x73) parseDefaultAuthority(&self.network_authority, section[cursor .. cursor + length]);
            cursor += length;
        }
    }
    var offset: usize = 10 + network_descriptors_length;
    if (offset + 2 > end) return;
    const transport_loop_length = (@as(usize, section[offset] & 0x0f) << 8) | section[offset + 1];
    offset += 2;
    const loop_end = @min(end, offset + transport_loop_length);
    while (offset + 6 <= loop_end) {
        const transport_stream_id = readU16(section[offset .. offset + 2]);
        const original_network_id = readU16(section[offset + 2 .. offset + 4]);
        const descriptors_length = (@as(usize, section[offset + 4] & 0x0f) << 8) | section[offset + 5];
        offset += 6;
        if (offset + descriptors_length > loop_end) return;
        self.parseTransportDescriptors(transport_stream_id, original_network_id, section[offset .. offset + descriptors_length]);
        offset += descriptors_length;
    }
}

fn parseEit(self: *Parser, section: []const u8) void {
    if (section.len < 18 or section[1] & 0x80 == 0) return;
    const table_id = section[0];
    if (!isEitTable(table_id)) return;
    if (section[5] & 0x01 == 0) return; // not yet applicable (EN 300 468 5.2.4)
    if (self.schedule) |schedule| if (!schedule.record(section)) return;
    const service_id = readU16(section[3..5]);
    const version = (section[5] >> 1) & 0x1f;
    const transport_stream_id = readU16(section[8..10]);
    const original_network_id = readU16(section[10..12]);
    const end = section.len - 4;
    var offset: usize = 14;
    while (offset + 12 <= end) {
        const event_id = readU16(section[offset .. offset + 2]);
        const mjd = readU16(section[offset + 2 .. offset + 4]);
        const times = section[offset + 4 .. offset + 10];
        const running_status = section[offset + 10] >> 5;
        const descriptors_length = (@as(usize, section[offset + 10] & 0x0f) << 8) | section[offset + 11];
        offset += 12;
        if (offset + descriptors_length > end) return;
        const descriptors = section[offset .. offset + descriptors_length];
        offset += descriptors_length;

        // A start time of all ones is legal and means "undefined" (EN 300 468
        // 5.2.4). Such an event cannot be listed, but the next one can.
        const start_h = decodeBcd(times[0]) orelse continue;
        const start_m = decodeBcd(times[1]) orelse continue;
        const start_s = decodeBcd(times[2]) orelse continue;
        const duration_h = decodeBcd(times[3]) orelse continue;
        const duration_m = decodeBcd(times[4]) orelse continue;
        const duration_s = decodeBcd(times[5]) orelse continue;
        const start_seconds = mjdToUnixSeconds(mjd, start_h, start_m, start_s);
        const duration_seconds = @as(i64, duration_h) * 3600 + @as(i64, duration_m) * 60 + duration_s;
        var event = EitEvent{
            .original_network_id = original_network_id,
            .transport_stream_id = transport_stream_id,
            .service_id = service_id,
            .event_id = event_id,
            .table_id = table_id,
            .version = version,
            .running_status = running_status,
        };
        setTimestamp(&event.start_at, start_seconds);
        setTimestamp(&event.end_at, start_seconds + duration_seconds);
        parseEventDescriptors(&event, descriptors);
        self.addEitEvent(event);
    }
}

fn parseServiceDescriptors(_: *Parser, service: *Service, descriptors: []const u8) void {
    var offset: usize = 0;
    while (offset + 2 <= descriptors.len) {
        const tag = descriptors[offset];
        const length: usize = descriptors[offset + 1];
        offset += 2;
        if (offset + length > descriptors.len) return;
        if (tag == 0x73) parseDefaultAuthority(&service.default_authority, descriptors[offset .. offset + length]);
        if (tag == 0x48 and length >= 3) {
            const descriptor = descriptors[offset .. offset + length];
            service.service_type = descriptor[0];
            const provider_length: usize = descriptor[1];
            if (2 + provider_length >= descriptor.len) return;
            service.provider.setDvb(descriptor[2 .. 2 + provider_length]);
            const name_length: usize = descriptor[2 + provider_length];
            if (3 + provider_length + name_length > descriptor.len) return;
            service.name.setDvb(descriptor[3 + provider_length .. 3 + provider_length + name_length]);
        }
        offset += length;
    }
}

fn parseTransportDescriptors(self: *Parser, transport_stream_id: u16, original_network_id: u16, descriptors: []const u8) void {
    var offset: usize = 0;
    while (offset + 2 <= descriptors.len) {
        const tag = descriptors[offset];
        const length: usize = descriptors[offset + 1];
        offset += 2;
        if (offset + length > descriptors.len) return;
        if (tag == 0x73) self.addTransportAuthority(transport_stream_id, original_network_id, descriptors[offset .. offset + length]);
        // UK DTG logical-channel descriptor.  Its visibility flag is bit
        // 15 and its ten-bit LCN follows in bits 9..0.
        if (tag == 0x83) {
            var entry: usize = offset;
            const descriptor_end = offset + length;
            while (entry + 4 <= descriptor_end) : (entry += 4) {
                const service_id = readU16(descriptors[entry .. entry + 2]);
                const raw = readU16(descriptors[entry + 2 .. entry + 4]);
                const lcn = raw & 0x03ff;
                // LCN 0 is assumed reserved; it is never a real channel.
                if (lcn == 0) continue;
                self.addLcn(transport_stream_id, original_network_id, service_id, lcn, raw & 0x8000 != 0);
            }
        }
        offset += length;
    }
}

fn serviceFor(self: *Parser, service_id: u16) ?*Service {
    for (self.services[0..self.service_count]) |*service| {
        if (service.service_id == service_id) return service;
    }
    if (self.service_count == self.services.len) return null;
    self.services[self.service_count] = .{ .service_id = service_id, .pmt_pid = 0 };
    self.service_count += 1;
    self.applyLcn(self.service_count - 1);
    return &self.services[self.service_count - 1];
}

fn addLcn(self: *Parser, transport_stream_id: u16, original_network_id: u16, service_id: u16, number: u16, visible: bool) void {
    for (self.lcns[0..self.lcn_count]) |*existing| {
        if (existing.transport_stream_id == transport_stream_id and existing.original_network_id == original_network_id and existing.service_id == service_id) {
            existing.number = number;
            existing.visible = visible;
            self.applyLcns();
            return;
        }
    }
    if (self.lcn_count == self.lcns.len) return;
    self.lcns[self.lcn_count] = .{
        .transport_stream_id = transport_stream_id,
        .original_network_id = original_network_id,
        .service_id = service_id,
        .number = number,
        .visible = visible,
    };
    self.lcn_count += 1;
    self.applyLcns();
}

fn inheritedAuthority(self: *const Parser) Crid {
    if (self.transport_stream_id) |transport_stream_id| if (self.original_network_id) |original_network_id| {
        for (self.transport_authorities[0..self.transport_authority_count]) |entry| {
            if (entry.transport_stream_id == transport_stream_id and entry.original_network_id == original_network_id) return entry.authority;
        }
    };
    return self.network_authority;
}

fn addTransportAuthority(self: *Parser, transport_stream_id: u16, original_network_id: u16, descriptor: []const u8) void {
    var authority: Crid = .{};
    parseDefaultAuthority(&authority, descriptor);
    if (authority.len == 0) return;
    for (self.transport_authorities[0..self.transport_authority_count]) |*entry| {
        if (entry.transport_stream_id == transport_stream_id and entry.original_network_id == original_network_id) {
            entry.authority = authority;
            return;
        }
    }
    if (self.transport_authority_count == self.transport_authorities.len) return;
    self.transport_authorities[self.transport_authority_count] = .{ .transport_stream_id = transport_stream_id, .original_network_id = original_network_id, .authority = authority };
    self.transport_authority_count += 1;
}

fn applyLcns(self: *Parser) void {
    for (self.services[0..self.service_count], 0..) |_, index| self.applyLcn(index);
}

fn applyLcn(self: *Parser, service_index: usize) void {
    const transport_stream_id = self.transport_stream_id orelse return;
    const original_network_id = self.original_network_id orelse return;
    const service = &self.services[service_index];
    for (self.lcns[0..self.lcn_count]) |lcn| {
        if (lcn.transport_stream_id == transport_stream_id and lcn.original_network_id == original_network_id and lcn.service_id == service.service_id) {
            service.logical_channel_number = lcn.number;
            service.lcn_visible = lcn.visible;
            return;
        }
    }
}

fn addEitEvent(self: *Parser, event: EitEvent) void {
    if (event.title.len == 0 or event.start_at.len == 0 or event.end_at.len == 0) return;
    for (self.epg_events[0..self.epg_event_count]) |*existing| {
        if (existing.original_network_id == event.original_network_id and
            existing.transport_stream_id == event.transport_stream_id and
            existing.service_id == event.service_id and
            existing.event_id == event.event_id and
            std.mem.eql(u8, existing.start_at.slice(), event.start_at.slice()))
        {
            existing.* = event;
            return;
        }
    }
    if (self.epg_event_count == self.epg_events.len) return;
    self.epg_events[self.epg_event_count] = event;
    self.epg_event_count += 1;
}

test "PAT, SDT, and NIT produce a channel catalogue" {
    var parser = Parser{};
    var section: [128]u8 = undefined;
    var packet: [packet_size]u8 = undefined;

    // PAT: transport 0x1001, service 0x2001 -> PMT PID 0x0100.
    const pat_payload = [_]u8{ 0x00, 0xb0, 0x0d, 0x10, 0x01, 0xc1, 0x00, 0x00, 0x20, 0x01, 0xe1, 0x00 };
    @memcpy(section[0..pat_payload.len], &pat_payload);
    const pat_total = appendCrc(&section, pat_payload.len);
    packetFor(&packet, 0, 0, section[0..pat_total]);
    parser.feed(&packet);

    // SDT carries the provider, visible service name, and original network.
    const sdt_payload = [_]u8{ 0x42, 0xb0, 0x20, 0x10, 0x01, 0xc1, 0x00, 0x00, 0x23, 0x33, 0xff, 0x20, 0x01, 0xfc, 0x80, 0x0f, 0x48, 0x0d, 0x01, 0x03, 'B', 'B', 'C', 0x07, 'B', 'B', 'C', ' ', 'O', 'n', 'e' };
    @memcpy(section[0..sdt_payload.len], &sdt_payload);
    const sdt_total = appendCrc(&section, sdt_payload.len);
    packetFor(&packet, 0x11, 0, section[0..sdt_total]);
    parser.feed(&packet);

    // NIT's UK logical-channel descriptor assigns service 0x2001 to LCN 1.
    const nit_payload = [_]u8{ 0x40, 0xb0, 0x19, 0x23, 0x33, 0xc1, 0x00, 0x00, 0xf0, 0x00, 0xf0, 0x0c, 0x10, 0x01, 0x23, 0x33, 0xf0, 0x06, 0x83, 0x04, 0x20, 0x01, 0x80, 0x01 };
    @memcpy(section[0..nit_payload.len], &nit_payload);
    const nit_total = appendCrc(&section, nit_payload.len);
    packetFor(&packet, 0x10, 0, section[0..nit_total]);
    parser.feed(&packet);

    // The same mapping may be carried in NIT other. It must be accepted and
    // overwrite the earlier value for the matching transport/service.
    const nit_other_payload = [_]u8{ 0x41, 0xb0, 0x19, 0x23, 0x33, 0xc1, 0x00, 0x00, 0xf0, 0x00, 0xf0, 0x0c, 0x10, 0x01, 0x23, 0x33, 0xf0, 0x06, 0x83, 0x04, 0x20, 0x01, 0x80, 0x07 };
    @memcpy(section[0..nit_other_payload.len], &nit_other_payload);
    const nit_other_total = appendCrc(&section, nit_other_payload.len);
    packetFor(&packet, 0x10, 1, section[0..nit_other_total]);
    parser.feed(&packet);

    const found = try parser.catalogue(std.testing.allocator);
    defer found.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u16, 0x2333), found.original_network_id);
    try std.testing.expectEqual(@as(?u16, 0x1001), found.transport_stream_id);
    try std.testing.expectEqual(@as(usize, 1), found.services.len);
    try std.testing.expectEqual(@as(u16, 0x0100), found.services[0].pmt_pid);
    try std.testing.expectEqual(@as(?u16, 7), found.services[0].logical_channel_number);
    try std.testing.expectEqualStrings("BBC One", found.services[0].name.slice());
}

test "a service takes its CRID authority from the SDT, else from the NIT" {
    var section: [128]u8 = undefined;
    var packet: [packet_size]u8 = undefined;
    const pat_payload = [_]u8{ 0x00, 0xb0, 0x0d, 0x10, 0x01, 0xc1, 0x00, 0x00, 0x20, 0x01, 0xe1, 0x00 };
    const plain_sdt = [_]u8{ 0x42, 0xb0, 0x20, 0x10, 0x01, 0xc1, 0x00, 0x00, 0x23, 0x33, 0xff, 0x20, 0x01, 0xfc, 0x80, 0x0f, 0x48, 0x0d, 0x01, 0x03, 'B', 'B', 'C', 0x07, 'B', 'B', 'C', ' ', 'O', 'n', 'e' };
    const authority_sdt = plain_sdt[0..2] ++ [_]u8{0x2e} ++ plain_sdt[3..15] ++ [_]u8{0x1d} ++ plain_sdt[16..] ++
        [_]u8{ 0x73, 0x0c } ++ "FP.bbc.co.uk".*;
    // NIT with a default_authority_descriptor in the transport loop.
    const nit_payload = [_]u8{ 0x40, 0xb0, 0x22, 0x23, 0x33, 0xc1, 0x00, 0x00, 0xf0, 0x00, 0xf0, 0x15, 0x10, 0x01, 0x23, 0x33, 0xf0, 0x0f, 0x83, 0x04, 0x20, 0x01, 0x80, 0x01, 0x73, 0x07 } ++ "itv.com".*;

    for ([_][]const u8{ &plain_sdt, authority_sdt }, [_][]const u8{ "itv.com", "fp.bbc.co.uk" }) |sdt_payload, expected| {
        var parser = Parser{};
        for ([_]struct { pid: u16, payload: []const u8 }{
            .{ .pid = 0, .payload = &pat_payload },
            .{ .pid = 0x11, .payload = sdt_payload },
            .{ .pid = 0x10, .payload = &nit_payload },
        }) |table| {
            @memcpy(section[0..table.payload.len], table.payload);
            packetFor(&packet, table.pid, 0, section[0..appendCrc(&section, table.payload.len)]);
            parser.feed(&packet);
        }
        const found = try parser.catalogue(std.testing.allocator);
        defer found.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 1), found.services.len);
        try std.testing.expectEqual(@as(?u16, 1), found.services[0].logical_channel_number);
        try std.testing.expectEqualStrings(expected, found.services[0].default_authority.slice());
    }
}

test "EIT present/following section produces programme events" {
    var parser = Parser{};
    var section: [192]u8 = undefined;
    var packet: [packet_size]u8 = undefined;

    const eit_payload = [_]u8{
        0x4e, 0xb0, 0x3d, 0x20, 0x01, 0xc1, 0x00, 0x00,
        0x10, 0x01, 0x23, 0x33, 0x00, 0x4e, 0x00, 0x31,
        0x9e, 0x8b, 0x12, 0x30, 0x00, 0x01, 0x00, 0x00,
        0x40, 0x22, 0x4d, 0x12, 'e',  'n',  'g',  0x04,
        'N',  'e',  'w',  's',  0x09, 'H',  'e',  'a',
        'd',  'l',  'i',  'n',  'e',  's',  0x54, 0x02,
        0x20, 0x00, 0x50, 0x08, 0xf3, 0x10, 0x01, 'e',
        'n',  'g',  'S',  'u',
    };
    @memcpy(section[0..eit_payload.len], &eit_payload);
    const total = appendCrc(&section, eit_payload.len);
    try std.testing.expect(sectionCrcValid(section[0..total]));
    var descriptor_event = EitEvent{
        .original_network_id = 0x2333,
        .transport_stream_id = 0x1001,
        .service_id = 0x2001,
        .event_id = 0x31,
        .table_id = 0x4e,
        .version = 1,
        .running_status = 2,
    };
    parseEventDescriptors(&descriptor_event, section[26..60]);
    try std.testing.expectEqualStrings("News", descriptor_event.title.slice());
    setTimestamp(&descriptor_event.start_at, mjdToUnixSeconds(0x9e8b, 12, 30, 0));
    setTimestamp(&descriptor_event.end_at, mjdToUnixSeconds(0x9e8b, 13, 30, 0));
    try std.testing.expectEqualStrings("1970-01-01T12:30:00Z", descriptor_event.start_at.slice());
    parser.addEitEvent(descriptor_event);
    try std.testing.expectEqual(@as(usize, 1), parser.epg_event_count);
    parser = .{};
    parser.parseSection(section[0..total]);
    try std.testing.expectEqual(@as(usize, 1), parser.epg_event_count);

    parser = .{};
    packetFor(&packet, 0x12, 0, section[0..total]);
    parser.feed(&packet);

    const found = try parser.catalogue(std.testing.allocator);
    defer found.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), found.epg_events.len);
    const event = found.epg_events[0];
    try std.testing.expectEqual(@as(u16, 0x2001), event.service_id);
    try std.testing.expectEqual(@as(u16, 0x0031), event.event_id);
    try std.testing.expectEqualStrings("1970-01-01T12:30:00Z", event.start_at.slice());
    try std.testing.expectEqualStrings("1970-01-01T13:30:00Z", event.end_at.slice());
    try std.testing.expectEqualStrings("News", event.title.slice());
    try std.testing.expectEqualStrings("Headlines", event.description.slice());
    try std.testing.expectEqual(@as(u8, 2), event.categories[0]);
    try std.testing.expect(event.has_subtitles);
}

fn feedTestEit(parser: *Parser, current_next: u8, first_start: [5]u8) void {
    var section: [128]u8 = undefined;
    var packet: [packet_size]u8 = undefined;
    const header = [_]u8{ 0x4e, 0xb0, 0x39, 0x20, 0x01, 0xc0 | current_next, 0x00, 0x01, 0x10, 0x01, 0x23, 0x33, 0x01, 0x4e };
    const rest = [_]u8{ 0x00, 0x30, 0x00, 0x40, 0x0a, 0x4d, 0x08, 'e', 'n', 'g', 0x03, 'A', 'B', 'C', 0x00 };
    const payload = header ++ [_]u8{ 0x00, 0x31 } ++ first_start ++ rest ++ [_]u8{ 0x00, 0x32, 0xc0, 0x79, 0x12, 0x45, 0x00 } ++ rest;
    @memcpy(section[0..payload.len], &payload);
    section[2] = payload.len + 4 - 3;
    packetFor(&packet, 0x12, 0, section[0..appendCrc(&section, payload.len)]);
    parser.feed(&packet);
}

test "EN 300 468 5.2.4: an event with an undefined start does not cost the next one" {
    var parser = Parser{};
    feedTestEit(&parser, 1, @splat(0xff));
    try std.testing.expectEqual(@as(usize, 1), parser.epg_event_count);
    try std.testing.expectEqual(@as(u16, 0x32), parser.epg_events[0].event_id);
    // The clause's own example: 93/10/13 12:45:00 is coded as 0xC079124500.
    try std.testing.expectEqualStrings("1993-10-13T12:45:00Z", parser.epg_events[0].start_at.slice());
}

test "EN 300 468 5.2.4: an EIT that is not yet applicable is not stored" {
    var parser = Parser{};
    feedTestEit(&parser, 0, .{ 0xc0, 0x79, 0x12, 0x15, 0x00 });
    try std.testing.expectEqual(@as(usize, 0), parser.epg_event_count);
    // Nor does it displace the current one, sent next.
    parser.eit.last_continuity_counter = null;
    feedTestEit(&parser, 1, .{ 0xc0, 0x79, 0x12, 0x15, 0x00 });
    try std.testing.expectEqual(@as(usize, 2), parser.epg_event_count);
}

test "UK Freeview Huffman EIT text is decoded before it is stored" {
    var event = EitEvent{
        .original_network_id = 0,
        .transport_stream_id = 0,
        .service_id = 0,
        .event_id = 0,
        .table_id = 0x4e,
        .version = 0,
        .running_status = 4,
    };
    event.title.setDvb(&.{ 0x1f, 0x01, 0x48, 0xd7, 0xdb, 0x00 });
    event.description.setDvb(&.{ 0x1f, 0x02, 0xde, 0xdb, 0x25, 0xe0 });
    try std.testing.expectEqualStrings("BBC One", event.title.slice());
    try std.testing.expectEqualStrings("News", event.description.slice());
}

test "ISO-6937 EIT text is decoded before it is stored" {
    var event = EitEvent{
        .original_network_id = 0,
        .transport_stream_id = 0,
        .service_id = 0,
        .event_id = 0,
        .table_id = 0x4e,
        .version = 0,
        .running_status = 4,
    };
    // ISO-6937 transmits an acute accent before the base letter. The DVB
    // table also assigns 0xa4 to the euro sign.
    event.title.setDvb(&.{ 'C', 'a', 'f', 0xc2, 'e', ' ', 0xa3, '2', '0', ' ', 0xa4 });
    try std.testing.expectEqualStrings("Cafe\u{301} £20 €", event.title.slice());
}

test "stored EIT text is always valid UTF-8" {
    var name = Text{};

    // Compressed text whose non-ASCII characters are escaped UTF-8 bytes must
    // not be put through the ISO-6937 table a second time.
    name.setDvb(&.{
        0x1f, 0x01, 0xef, 0xef, 0xba, 0x33, 0x0e, 0xa5, 0xb7,
        0x1a, 0xb0, 0x33, 0xdf, 0x64, 0x5b, 0x23, 0xf3, 0x5f,
        0x8c,
    });
    try std.testing.expectEqualStrings("Pokémon Horizons: The Series", name.slice());

    // A descriptor claiming UTF-8 that is not UTF-8 loses the bad bytes only.
    name.setDvb(&.{ 0x15, 'A', 0x82, 0x7f, 0xa1, 0xc0, 0xf6, 0x9c, 'B' });
    try std.testing.expectEqualStrings("A\x7fB", name.slice());

    // Compressed text that will not decode publishes nothing rather than the
    // bitstream, which is what made an XMLTV export unparseable.
    name.setDvb(&.{ 0x1f, 0x03, 0x82, 0x7f, 0xa1, 0xc0, 0xf6, 0x9c });
    try std.testing.expectEqualStrings("", name.slice());

    // A character straddling the end of a bounded field is dropped whole,
    // never split into a partial sequence.
    var title = EventText{};
    var long: [300]u8 = @splat('a');
    long[0] = 0x15; // UTF-8 selector, so 'a' fills from index 1
    @memcpy(long[255..261], "€€");
    title.setDvb(&long);
    try std.testing.expectEqual(@as(u16, 254), title.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(title.slice()));
}

// `catalogue` allocates twice and only ever hands back a whole Catalogue, so
// a failure in the second allocation has to release the first itself.
test "catalogue releases the service array when the EIT copy fails" {
    var parser = Parser{};
    parser.services[0] = .{ .service_id = 4287, .pmt_pid = 4288, .name = .{ .len = 3 } };
    parser.service_count = 1;
    parser.epg_events[0] = .{
        .original_network_id = 9018,
        .transport_stream_id = 4175,
        .service_id = 4287,
        .event_id = 1,
        .table_id = 0x4e,
        .version = 0,
        .running_status = 4,
    };
    parser.epg_event_count = 1;

    // Allocation 0 (`services`) succeeds; allocation 1 (`epg_events`) fails.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    try std.testing.expectError(error.OutOfMemory, parser.catalogue(failing.allocator()));
}

test "draining events empties the batch so a long grab keeps collecting" {
    var parser = Parser{};
    var event = EitEvent{
        .original_network_id = 9018,
        .transport_stream_id = 4175,
        .service_id = 4287,
        .event_id = 1,
        .table_id = 0x50,
        .version = 0,
        .running_status = 1,
    };
    event.title.setDvb("Programme");
    event.start_at.set("2026-08-01T20:00:00Z");
    event.end_at.set("2026-08-01T21:00:00Z");

    var index: usize = 0;
    while (index < max_eit_events) : (index += 1) {
        event.event_id = @intCast(index);
        parser.addEitEvent(event);
    }
    try std.testing.expect(parser.epgBatchFull());

    // The full batch is handed over whole, and the parser then has room for
    // the rest of the schedule rather than silently discarding it.
    try std.testing.expectEqual(@as(usize, max_eit_events), parser.drainEpgEvents().len);
    try std.testing.expectEqual(@as(usize, 0), parser.epgEventCount());
    try std.testing.expect(!parser.epgBatchFull());
    event.event_id = max_eit_events;
    parser.addEitEvent(event);
    try std.testing.expectEqual(@as(usize, 1), parser.epgEventCount());
}

test "service tables are complete only once every section has arrived" {
    var parser = Parser{};
    var section: [128]u8 = undefined;
    var packet: [packet_size]u8 = undefined;

    const pat_payload = [_]u8{ 0x00, 0xb0, 0x0d, 0x10, 0x01, 0xc1, 0x00, 0x00, 0x20, 0x01, 0xe1, 0x00 };
    @memcpy(section[0..pat_payload.len], &pat_payload);
    packetFor(&packet, 0, 0, section[0..appendCrc(&section, pat_payload.len)]);
    parser.feed(&packet);

    // SDT section 0 of 1 (two sections in all).
    var sdt_payload = [_]u8{ 0x42, 0xb0, 0x20, 0x10, 0x01, 0xc1, 0x00, 0x01, 0x23, 0x33, 0xff, 0x20, 0x01, 0xfc, 0x80, 0x0f, 0x48, 0x0d, 0x01, 0x03, 'B', 'B', 'C', 0x07, 'B', 'B', 'C', ' ', 'O', 'n', 'e' };
    @memcpy(section[0..sdt_payload.len], &sdt_payload);
    packetFor(&packet, 0x11, 0, section[0..appendCrc(&section, sdt_payload.len)]);
    parser.feed(&packet);

    const nit_payload = [_]u8{ 0x40, 0xb0, 0x19, 0x23, 0x33, 0xc1, 0x00, 0x00, 0xf0, 0x00, 0xf0, 0x0c, 0x10, 0x01, 0x23, 0x33, 0xf0, 0x06, 0x83, 0x04, 0x20, 0x01, 0x80, 0x01 };
    @memcpy(section[0..nit_payload.len], &nit_payload);
    packetFor(&packet, 0x10, 0, section[0..appendCrc(&section, nit_payload.len)]);
    parser.feed(&packet);

    // One service already has a name and an LCN -- the old stopping rule --
    // but half the SDT is still missing.
    try std.testing.expect(parser.hasLcnForDiscoveredService());
    try std.testing.expect(!parser.siComplete());

    sdt_payload[6] = 0x01; // section 1 of 1
    @memcpy(section[0..sdt_payload.len], &sdt_payload);
    packetFor(&packet, 0x11, 1, section[0..appendCrc(&section, sdt_payload.len)]);
    parser.feed(&packet);
    try std.testing.expect(parser.siComplete());
    const found = try parser.catalogue(std.testing.allocator);
    defer found.deinit(std.testing.allocator);
    try std.testing.expect(found.complete);
}

test "the LCN visibility flag is kept and LCN zero is ignored" {
    var parser = Parser{};
    var section: [128]u8 = undefined;
    var packet: [packet_size]u8 = undefined;

    const pat_payload = [_]u8{ 0x00, 0xb0, 0x11, 0x10, 0x01, 0xc1, 0x00, 0x00, 0x20, 0x01, 0xe1, 0x00, 0x20, 0x02, 0xe2, 0x00 };
    @memcpy(section[0..pat_payload.len], &pat_payload);
    packetFor(&packet, 0, 0, section[0..appendCrc(&section, pat_payload.len)]);
    parser.feed(&packet);
    const sdt_payload = [_]u8{ 0x42, 0xb0, 0x0c, 0x10, 0x01, 0xc1, 0x00, 0x00, 0x23, 0x33, 0xff };
    @memcpy(section[0..sdt_payload.len], &sdt_payload);
    packetFor(&packet, 0x11, 0, section[0..appendCrc(&section, sdt_payload.len)]);
    parser.feed(&packet);

    // Service 0x2001 is LCN 5 with the visible flag clear; 0x2002 is LCN 0.
    const nit_payload = [_]u8{ 0x40, 0xb0, 0x1d, 0x23, 0x33, 0xc1, 0x00, 0x00, 0xf0, 0x00, 0xf0, 0x10, 0x10, 0x01, 0x23, 0x33, 0xf0, 0x0a, 0x83, 0x08, 0x20, 0x01, 0x00, 0x05, 0x20, 0x02, 0x80, 0x00 };
    @memcpy(section[0..nit_payload.len], &nit_payload);
    packetFor(&packet, 0x10, 0, section[0..appendCrc(&section, nit_payload.len)]);
    parser.feed(&packet);

    var hidden: ?Service = null;
    var zero: ?Service = null;
    for (parser.services[0..parser.service_count]) |service| {
        if (service.service_id == 0x2001) hidden = service;
        if (service.service_id == 0x2002) zero = service;
    }
    try std.testing.expectEqual(@as(?u16, 5), hidden.?.logical_channel_number);
    try std.testing.expect(!hidden.?.lcn_visible);
    try std.testing.expectEqual(@as(?u16, null), zero.?.logical_channel_number);
}
