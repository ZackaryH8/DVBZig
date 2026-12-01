//! Frontend discovery: which adapters exist, what each frontend can do, and
//! where its device nodes and sysfs attributes are.

const std = @import("std");
const uapi = @import("uapi.zig");
const SignalMetrics = @import("signal.zig").SignalMetrics;
const readSignalMetrics = @import("signal.zig").readSignalMetrics;

pub const max_frontends = 8;
pub const max_adapters = 32;

pub const Text = struct {
    bytes: [128]u8 = @splat(0),
    len: u8 = 0,

    pub fn slice(self: *const Text) []const u8 {
        return self.bytes[0..self.len];
    }

    fn set(self: *Text, value: []const u8) void {
        const trimmed = std.mem.trim(u8, value, " \t\r\n");
        const length = @min(trimmed.len, self.bytes.len);
        @memcpy(self.bytes[0..length], trimmed[0..length]);
        self.len = @intCast(length);
    }
};

pub const Adapter = struct {
    index: u8,
    frontend_count: u8 = 0,
    frontends: [max_frontends]Frontend = @splat(.{}),
    has_demux: bool = false,
    has_dvr: bool = false,
    has_network: bool = false,
};

pub const Frontend = struct {
    index: u8 = 0,
    has_demux: bool = false,
    has_dvr: bool = false,
    has_ca: bool = false,
    has_network: bool = false,
    name: Text = .{},
    legacy_type: u32 = 0,
    frequency_min_hz: u32 = 0,
    frequency_max_hz: u32 = 0,
    frequency_step_hz: u32 = 0,
    caps: u32 = 0,
    api_version: u32 = 0,
    delivery_systems: [uapi.max_delivery_systems]u8 = @splat(0),
    delivery_system_count: u8 = 0,
    signal: SignalMetrics = .{},
    usb: UsbDevice = .{},
};

pub const UsbDevice = struct {
    manufacturer: Text = .{},
    product: Text = .{},
    serial: Text = .{},
    vendor_id: Text = .{},
    product_id: Text = .{},
    bus: Text = .{},
    port_path: Text = .{},
    version: Text = .{},
    speed_mbps: Text = .{},
};

/// Discover Linux DVB adapters and collect read-only diagnostics. Frontend
/// ioctls are best-effort: a usable device remains discoverable even if a
/// driver does not implement one of the newer DVBv5 properties.
pub fn discover(allocator: std.mem.Allocator, io: std.Io) ![]Adapter {
    var result: std.ArrayList(Adapter) = .empty;
    errdefer result.deinit(allocator);

    var adapter_index: u8 = 0;
    while (adapter_index < 32) : (adapter_index += 1) {
        var adapter = Adapter{ .index = adapter_index };
        var frontend_index: u8 = 0;
        while (frontend_index < max_frontends) : (frontend_index += 1) {
            var path_buffer: [80]u8 = undefined;
            const path = try frontendPath(&path_buffer, adapter_index, frontend_index);
            const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch continue;
            var frontend = inspectFrontend(io, file, adapter_index, frontend_index);
            file.close(io);
            frontend.has_demux = nodeExists(io, adapter_index, frontend_index, "demux");
            frontend.has_dvr = nodeExists(io, adapter_index, frontend_index, "dvr");
            frontend.has_ca = nodeExists(io, adapter_index, frontend_index, "ca");
            frontend.has_network = nodeExists(io, adapter_index, frontend_index, "net");
            adapter.has_demux = adapter.has_demux or frontend.has_demux;
            adapter.has_dvr = adapter.has_dvr or frontend.has_dvr;
            adapter.has_network = adapter.has_network or frontend.has_network;
            adapter.frontends[adapter.frontend_count] = frontend;
            adapter.frontend_count += 1;
        }
        if (adapter.frontend_count == 0) continue;
        try result.append(allocator, adapter);
    }
    return result.toOwnedSlice(allocator);
}

/// Open a frontend the way tuning does, read-write, and close it again. Linux
/// allows one such user at a time, so `error.DeviceBusy` means it is taken.
pub fn openFrontendForUse(io: std.Io, adapter_index: u8, frontend_index: u8) !void {
    var path_buffer: [80]u8 = undefined;
    const path = try frontendPath(&path_buffer, adapter_index, frontend_index);
    const file = try std.Io.Dir.openFileAbsolute(io, path, .{ .mode = .read_write });
    file.close(io);
}

pub fn frontendSupports(frontend: Frontend, delivery_system: u8) bool {
    // Older DVBv3 drivers do not enumerate delivery systems; their OFDM
    // frontend type still proves DVB-T support.
    if (frontend.delivery_system_count == 0) return delivery_system == uapi.sys_dvbt and frontend.legacy_type == 2;
    for (frontend.delivery_systems[0..frontend.delivery_system_count]) |candidate| {
        if (candidate == delivery_system) return true;
    }
    return false;
}

fn inspectFrontend(io: std.Io, file: std.Io.File, adapter_index: u8, frontend_index: u8) Frontend {
    var frontend = Frontend{ .index = frontend_index };
    var info: uapi.FrontendInfo = std.mem.zeroes(uapi.FrontendInfo);
    if (std.posix.errno(std.os.linux.ioctl(file.handle, uapi.fe_get_info, @intFromPtr(&info))) == .SUCCESS) {
        frontend.name.set(std.mem.sliceTo(&info.name, 0));
        frontend.legacy_type = info.legacy_type;
        frontend.frequency_min_hz = info.frequency_min_hz;
        frontend.frequency_max_hz = info.frequency_max_hz;
        frontend.frequency_step_hz = info.frequency_step_hz;
        frontend.caps = info.caps;
    }
    queryDvbV5Properties(file, &frontend);
    frontend.signal = readSignalMetrics(file);
    frontend.usb = usbDevice(io, adapter_index, frontend_index);
    return frontend;
}

fn queryDvbV5Properties(file: std.Io.File, frontend: *Frontend) void {
    var properties: [2][uapi.dtv_property_size]u8 = std.mem.zeroes([2][uapi.dtv_property_size]u8);
    std.mem.writeInt(u32, properties[0][0..4], uapi.dtv_enum_delsys, .native);
    std.mem.writeInt(u32, properties[1][0..4], uapi.dtv_api_version, .native);
    var request = uapi.DtvProperties{ .num = properties.len, .props = &properties[0] };
    if (std.posix.errno(std.os.linux.ioctl(file.handle, uapi.fe_get_property, @intFromPtr(&request))) != .SUCCESS) return;

    frontend.api_version = std.mem.readInt(u32, properties[1][16..20], .native);
    const length = @min(std.mem.readInt(u32, properties[0][48..52], .native), 32);
    for (properties[0][16 .. 16 + length]) |system| {
        if (system == 0 or frontend.delivery_system_count == uapi.max_delivery_systems) continue;
        frontend.delivery_systems[frontend.delivery_system_count] = system;
        frontend.delivery_system_count += 1;
    }
}

fn usbDevice(io: std.Io, adapter_index: u8, frontend_index: u8) UsbDevice {
    return .{
        .manufacturer = sysfsValue(io, adapter_index, frontend_index, "manufacturer"),
        .product = sysfsValue(io, adapter_index, frontend_index, "product"),
        .serial = sysfsValue(io, adapter_index, frontend_index, "serial"),
        .vendor_id = sysfsValue(io, adapter_index, frontend_index, "idVendor"),
        .product_id = sysfsValue(io, adapter_index, frontend_index, "idProduct"),
        .bus = sysfsValue(io, adapter_index, frontend_index, "busnum"),
        .port_path = sysfsValue(io, adapter_index, frontend_index, "devpath"),
        .version = sysfsValue(io, adapter_index, frontend_index, "version"),
        .speed_mbps = sysfsValue(io, adapter_index, frontend_index, "speed"),
    };
}

fn sysfsValue(io: std.Io, adapter_index: u8, frontend_index: u8, name: []const u8) Text {
    var path_buffer: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buffer, "/sys/class/dvb/dvb{d}.frontend{d}/device/{s}", .{ adapter_index, frontend_index, name }) catch return .{};
    const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return .{};
    defer file.close(io);
    var buffer: [256]u8 = undefined;
    const length = file.readPositionalAll(io, &buffer, 0) catch return .{};
    var value = Text{};
    value.set(buffer[0..length]);
    return value;
}

/// Existence, not availability. Opening the node to find out was wrong twice
/// over: Linux allows a single DVR reader (and a single dvb_net user), so any
/// adapter this process was already streaming from reported its DVR as
/// missing, and the probe itself briefly held an idle adapter's DVR, making a
/// concurrent stream or scan fail with EBUSY.
fn nodeExists(io: std.Io, adapter_index: u8, frontend_index: u8, node: []const u8) bool {
    _ = io;
    var path_buffer: [80]u8 = undefined;
    const path = std.fmt.bufPrintZ(&path_buffer, "/dev/dvb/adapter{d}/{s}{d}", .{ adapter_index, node, frontend_index }) catch return false;
    return std.os.linux.errno(std.os.linux.faccessat(std.os.linux.AT.FDCWD, path, std.os.linux.F_OK, 0)) == .SUCCESS;
}

pub fn frontendPath(buffer: []u8, adapter_index: u8, frontend_index: u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "/dev/dvb/adapter{d}/frontend{d}", .{ adapter_index, frontend_index });
}

pub fn dvrPath(buffer: []u8, adapter_index: u8, frontend_index: u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "/dev/dvb/adapter{d}/dvr{d}", .{ adapter_index, frontend_index });
}

pub fn demuxPath(buffer: []u8, adapter_index: u8, frontend_index: u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "/dev/dvb/adapter{d}/demux{d}", .{ adapter_index, frontend_index });
}

test "adapter filesystem path is bounded" {
    var buffer: [80]u8 = undefined;
    const path = try frontendPath(&buffer, 31, 7);
    try std.testing.expectEqualStrings("/dev/dvb/adapter31/frontend7", path);
}

test "DVR filesystem path is bounded" {
    var buffer: [80]u8 = undefined;
    const path = try dvrPath(&buffer, 31, 0);
    try std.testing.expectEqualStrings("/dev/dvb/adapter31/dvr0", path);
}

test "demux TS tap ABI matches Linux DVB UAPI" {
    try std.testing.expectEqual(@as(usize, 20), @sizeOf(uapi.DmxPesFilterParams));
}

test "demux filesystem path is bounded" {
    var buffer: [80]u8 = undefined;
    const path = try demuxPath(&buffer, 31, 0);
    try std.testing.expectEqualStrings("/dev/dvb/adapter31/demux0", path);
}

test "legacy OFDM frontends remain DVB-T scan compatible" {
    const frontend = Frontend{ .legacy_type = 2 };
    try std.testing.expect(frontendSupports(frontend, uapi.sys_dvbt));
    try std.testing.expect(!frontendSupports(frontend, uapi.sys_dvbt2));
}

test "node probing reports existence without opening the node" {
    // /dev/null cannot stand in for a DVB node, but the probe must only care
    // whether the path exists.
    try std.testing.expect(!nodeExists(std.testing.io, 31, 7, "definitely-not-a-node"));
}
