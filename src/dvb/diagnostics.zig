//! The start-up log of every frontend's capabilities.

const std = @import("std");
const log = std.log.scoped(.dvb);
const Adapter = @import("frontend.zig").Adapter;
const Frontend = @import("frontend.zig").Frontend;

const Capability = struct {
    bit: u32,
    label: []const u8,
};

const capabilities = [_]Capability{
    .{ .bit = 0x00000001, .label = "auto inversion" },
    .{ .bit = 0x00000200, .label = "auto FEC" },
    .{ .bit = 0x00000400, .label = "QPSK" },
    .{ .bit = 0x00000800, .label = "QAM-16" },
    .{ .bit = 0x00001000, .label = "QAM-32" },
    .{ .bit = 0x00002000, .label = "QAM-64" },
    .{ .bit = 0x00004000, .label = "QAM-128" },
    .{ .bit = 0x00008000, .label = "QAM-256" },
    .{ .bit = 0x00010000, .label = "auto QAM" },
    .{ .bit = 0x00020000, .label = "auto transmission mode" },
    .{ .bit = 0x00040000, .label = "auto bandwidth" },
    .{ .bit = 0x00080000, .label = "auto guard interval" },
    .{ .bit = 0x00100000, .label = "auto hierarchy" },
    .{ .bit = 0x04000000, .label = "multistream" },
    .{ .bit = 0x10000000, .label = "second-generation modulation" },
    .{ .bit = 0x40000000, .label = "automatic recovery" },
    .{ .bit = 0x80000000, .label = "transport-stream mute" },
};

/// Print hardware diagnostics once during startup. Do not call this from a
/// request handler: `/api/adapters` performs a fresh probe for the UI.
/// One line per frontend at the default level; the full capability list is
/// `debug` (DVBZIG_LOG_LEVEL=info,dvb=debug).
pub fn logDiagnostics(adapters: []const Adapter) void {
    if (adapters.len == 0) {
        log.warn("no DVB tuners found under /dev/dvb: check the tuner is plugged in, its driver/firmware loaded (dmesg), and, in Docker, that /dev/dvb is mounted into the container", .{});
        return;
    }
    for (adapters) |adapter| {
        if (!adapter.has_demux or !adapter.has_dvr) {
            log.warn("adapter{d} is missing its {s} device; it cannot stream until the driver provides it", .{
                adapter.index,
                if (!adapter.has_demux and !adapter.has_dvr) "demux and dvr" else if (!adapter.has_demux) "demux" else "dvr",
            });
        }
        for (adapter.frontends[0..adapter.frontend_count]) |frontend| {
            log.info("adapter{d}/frontend{d}: {s} ({f}), {d}-{d} MHz, DVB API {d}.{d}{f}", .{
                adapter.index,
                frontend.index,
                frontend.name.slice(),
                DeliverySystemList{ .frontend = &frontend },
                frontend.frequency_min_hz / 1_000_000,
                frontend.frequency_max_hz / 1_000_000,
                frontend.api_version >> 8,
                frontend.api_version & 0xff,
                UsbSummary{ .usb = &frontend.usb },
            });
            log.debug("adapter{d}/frontend{d}: legacy type {s}, step {d} Hz, demux={s}, dvr={s}, net={s}, caps=0x{x} ({f})", .{
                adapter.index,
                frontend.index,
                legacyTypeName(frontend.legacy_type),
                frontend.frequency_step_hz,
                yesNo(adapter.has_demux),
                yesNo(adapter.has_dvr),
                yesNo(adapter.has_network),
                frontend.caps,
                CapabilityList{ .caps = frontend.caps },
            });
        }
    }
}

const DeliverySystemList = struct {
    frontend: *const Frontend,

    pub fn format(self: DeliverySystemList, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const systems = self.frontend.delivery_systems[0..self.frontend.delivery_system_count];
        if (systems.len == 0) return writer.writeAll(legacyTypeName(self.frontend.legacy_type));
        for (systems, 0..) |system, index| {
            if (index > 0) try writer.writeAll(", ");
            try writer.writeAll(deliverySystemName(system));
        }
    }
};

const CapabilityList = struct {
    caps: u32,

    pub fn format(self: CapabilityList, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        var first = true;
        for (capabilities) |capability| {
            if (self.caps & capability.bit == 0) continue;
            if (!first) try writer.writeAll(", ");
            first = false;
            try writer.writeAll(capability.label);
        }
    }
};

const UsbSummary = struct {
    usb: *const @FieldType(Frontend, "usb"),

    pub fn format(self: UsbSummary, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const usb = self.usb;
        if (usb.product.len == 0 and usb.manufacturer.len == 0) return;
        try writer.print("; USB {s} {s} ({s}:{s}), serial {s}, bus {s} port {s}, {s} Mb/s", .{
            usb.manufacturer.slice(),
            usb.product.slice(),
            usb.vendor_id.slice(),
            usb.product_id.slice(),
            usb.serial.slice(),
            usb.bus.slice(),
            usb.port_path.slice(),
            usb.speed_mbps.slice(),
        });
    }
};

pub fn legacyTypeName(frontend_type: u32) []const u8 {
    return switch (frontend_type) {
        0 => "QPSK",
        1 => "QAM",
        2 => "OFDM",
        3 => "ATSC",
        else => "unknown",
    };
}

pub fn deliverySystemName(system: u8) []const u8 {
    return switch (system) {
        1 => "DVB-C Annex A",
        2 => "DVB-C Annex B",
        3 => "DVB-T",
        5 => "DVB-S",
        6 => "DVB-S2",
        8 => "ISDB-T",
        11 => "ATSC",
        13 => "DTMB",
        15 => "DAB",
        16 => "DVB-T2",
        19 => "DVB-C2",
        else => "unknown",
    };
}

fn yesNo(value: bool) []const u8 {
    return if (value) "yes" else "no";
}

test "known delivery systems have readable names" {
    try std.testing.expectEqualStrings("DVB-T", deliverySystemName(3));
    try std.testing.expectEqualStrings("DVB-T2", deliverySystemName(16));
    try std.testing.expectEqualStrings("unknown", deliverySystemName(255));
}
