//! Services found in PAT, SDT and NIT.

const std = @import("std");
const EitEvent = @import("eit.zig").EitEvent;
const Text = @import("text.zig").Text;
const Crid = @import("eit.zig").Crid;

pub const max_services = 128;
pub const max_lcns = 256;

pub const Service = struct {
    service_id: u16,
    pmt_pid: u16,
    service_type: ?u8 = null,
    logical_channel_number: ?u16 = null,
    /// UK DTG `visible_service_flag`. A receiver must not present a service
    /// whose flag is clear, so exported lineups leave it out; the catalogue
    /// still keeps it.
    lcn_visible: bool = true,
    name: Text = .{},
    provider: Text = .{},
    /// TV-Anytime default authority (SDT descriptor 0x73), the name relative
    /// CRIDs in this service's EIT are resolved against.
    default_authority: Crid = .{},
};

pub const Catalogue = struct {
    network_id: ?u16 = null,
    original_network_id: ?u16 = null,
    transport_stream_id: ?u16 = null,
    services: []Service = &.{},
    epg_events: []EitEvent = &.{},
    /// Every section of PAT, SDT actual and NIT actual was received for the
    /// current table versions. Only a complete catalogue may be used to decide
    /// that a previously known service has disappeared from its multiplex.
    complete: bool = false,

    pub fn deinit(self: Catalogue, allocator: std.mem.Allocator) void {
        if (self.services.len > 0) allocator.free(self.services);
        if (self.epg_events.len > 0) allocator.free(self.epg_events);
    }
};

pub const Lcn = struct {
    transport_stream_id: u16,
    original_network_id: u16,
    service_id: u16,
    number: u16,
    visible: bool,
};
