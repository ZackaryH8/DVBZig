//! Frontend discovery: which adapters exist, what each frontend can do, and
//! where its device nodes and sysfs attributes are.

const std = @import("std");
const uapi = @import("uapi.zig");
const SignalMetrics = @import("signal.zig").SignalMetrics;
const readSignalMetrics = @import("signal.zig").readSignalMetrics;
const tuner_policy = @import("tuner_policy.zig");
const tuner_ports = @import("tuner_ports.zig");

pub const max_frontends = 8;
pub const max_adapters = 32;

pub const Text = struct {
    bytes: [128]u8 = @splat(0),
    len: u8 = 0,

    pub fn slice(self: *const Text) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn set(self: *Text, value: []const u8) void {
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
    /// Which physical tuner this is, whatever number Linux gave it today.
    key: Text = .{},
    mode: tuner_policy.Mode = .shared,
    /// The operator's restriction; `frontendSupports` honours it.
    systems: tuner_policy.Systems = .all,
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
///
/// A disabled tuner is identified from sysfs and not opened.
///
/// The device monitor calls this every 500 ms, so what cannot change while a
/// device node exists (sysfs identity, driver capabilities) is cached per
/// node, and signal statistics are re-read at most every
/// `signal_refresh_ms`; in between, a frontend is not opened at all.
pub fn discover(allocator: std.mem.Allocator, io: std.Io) ![]Adapter {
    const located = try locate(allocator, io, true);
    defer allocator.free(located);
    const now_ms = std.Io.Clock.awake.now(io).toMilliseconds();
    var result: std.ArrayList(Adapter) = .empty;
    errdefer result.deinit(allocator);
    for (located) |item| {
        const frontend = inspect(io, item, now_ms) orelse continue;
        if (result.items.len == 0 or result.items[result.items.len - 1].index != item.adapter_index) {
            try result.append(allocator, .{ .index = item.adapter_index });
        }
        const adapter = &result.items[result.items.len - 1];
        adapter.has_demux = adapter.has_demux or frontend.has_demux;
        adapter.has_dvr = adapter.has_dvr or frontend.has_dvr;
        adapter.has_network = adapter.has_network or frontend.has_network;
        adapter.frontends[adapter.frontend_count] = frontend;
        adapter.frontend_count += 1;
    }
    return result.toOwnedSlice(allocator);
}

/// Inspect one frontend the caller has already been given, leaving every other
/// device alone.
pub fn discoverFrontend(allocator: std.mem.Allocator, io: std.Io, adapter_index: u8, frontend_index: u8) !?Frontend {
    const located = try locate(allocator, io, false);
    defer allocator.free(located);
    for (located) |item| if (item.adapter_index == adapter_index and item.frontend_index == frontend_index) return inspect(io, item, null);
    return null;
}

/// A frontend node and what identifies the hardware behind it, found without
/// opening it.
const Located = struct {
    adapter_index: u8,
    frontend_index: u8,
    usb: UsbDevice = .{},
    pci_slot: Text = .{},
    key: Text = .{},
    node: NodeId = .{},
};

/// Which device node this is. Unplugging removes the node and plugging in
/// creates a new one, so a matching identity means the same device.
const NodeId = struct {
    inode: u64 = 0,
    rdev_major: u32 = 0,
    rdev_minor: u32 = 0,
    ctime_sec: i64 = 0,
    ctime_nsec: u32 = 0,

    fn eql(a: NodeId, b: NodeId) bool {
        return a.inode == b.inode and a.rdev_major == b.rdev_major and a.rdev_minor == b.rdev_minor and a.ctime_sec == b.ctime_sec and a.ctime_nsec == b.ctime_nsec;
    }
};

fn nodeId(adapter_index: u8, frontend_index: u8) ?NodeId {
    var path_buffer: [80]u8 = undefined;
    const path = std.fmt.bufPrintZ(&path_buffer, "/dev/dvb/adapter{d}/frontend{d}", .{ adapter_index, frontend_index }) catch return null;
    var stx: std.os.linux.Statx = undefined;
    const mask: std.os.linux.STATX = .{ .INO = true, .CTIME = true };
    if (std.os.linux.errno(std.os.linux.statx(std.os.linux.AT.FDCWD, path, 0, mask, &stx)) != .SUCCESS) return null;
    return .{ .inode = stx.ino, .rdev_major = stx.rdev_major, .rdev_minor = stx.rdev_minor, .ctime_sec = stx.ctime.sec, .ctime_nsec = stx.ctime.nsec };
}

fn adapterExists(adapter_index: u8) bool {
    var path_buffer: [40]u8 = undefined;
    const path = std.fmt.bufPrintZ(&path_buffer, "/dev/dvb/adapter{d}", .{adapter_index}) catch return false;
    return std.os.linux.errno(std.os.linux.faccessat(std.os.linux.AT.FDCWD, path, std.os.linux.F_OK, 0)) == .SUCCESS;
}

/// Signal statistics are for display (the tuner pages, /metrics, the
/// minute-by-minute history), and reading them is I2C traffic on a USB stick.
pub const signal_refresh_ms = 2000;

/// What the last probe of one frontend node found. More frontends than
/// slots only costs re-reading.
const Probe = struct {
    used: bool = false,
    adapter_index: u8 = 0,
    frontend_index: u8 = 0,
    node: NodeId = .{},
    usb: UsbDevice = .{},
    pci_slot: Text = .{},
    /// Capabilities and the latest signal, once the node has been opened.
    opened: ?Frontend = null,
    signal_at_ms: i64 = 0,

    fn matches(self: *const Probe, adapter_index: u8, frontend_index: u8, node: NodeId) bool {
        return self.used and self.adapter_index == adapter_index and self.frontend_index == frontend_index and self.node.eql(node);
    }
};

const probes = struct {
    var mutex: std.Io.Mutex = .init;
    var slots: [16]Probe = @splat(.{});
    var next_victim: usize = 0;

    /// The slot holding this frontend, else a free one, else the next in
    /// turn to be reused.
    fn slot(adapter_index: u8, frontend_index: u8) *Probe {
        var free: ?*Probe = null;
        for (&slots) |*entry| {
            if (!entry.used) {
                if (free == null) free = entry;
            } else if (entry.adapter_index == adapter_index and entry.frontend_index == frontend_index) return entry;
        }
        if (free) |entry| return entry;
        next_victim = (next_victim + 1) % slots.len;
        return &slots[next_victim];
    }
};

fn locate(allocator: std.mem.Allocator, io: std.Io, cached: bool) ![]Located {
    var result: std.ArrayList(Located) = .empty;
    errdefer result.deinit(allocator);
    for (0..max_adapters) |adapter| {
        const adapter_index: u8 = @intCast(adapter);
        if (!adapterExists(adapter_index)) continue;
        for (0..max_frontends) |frontend| {
            const frontend_index: u8 = @intCast(frontend);
            const node = nodeId(adapter_index, frontend_index) orelse continue;
            var item = Located{ .adapter_index = adapter_index, .frontend_index = frontend_index, .node = node };
            if (cached and cachedIdentity(io, &item)) {
                try result.append(allocator, item);
                continue;
            }
            item.usb = usbDevice(io, adapter_index, frontend_index);
            if (item.usb.vendor_id.len == 0) item.pci_slot = pciSlot(io, adapter_index, frontend_index);
            if (cached) storeIdentity(io, item);
            try result.append(allocator, item);
        }
    }
    tuner_ports.mutex.lockUncancelable(io);
    defer tuner_ports.mutex.unlock(io);
    assignKeys(&tuner_ports.registry, result.items);
    return result.toOwnedSlice(allocator);
}

/// Name each physical tuner. A USB serial number is best, because it follows
/// the stick to another port. Sticks without one go by port, and so does any
/// but the first to share one (see `tuner_ports.zig`). One device may present
/// several adapters, told apart by order.
fn assignKeys(ports: *tuner_ports.Registry, items: []Located) void {
    for (items) |item| settleSerial(ports, item, items);
    for (items) |*item| {
        var buffer: [256]u8 = undefined;
        const base = baseKey(ports, &buffer, item.*);
        if (base.len == 0) {
            var plain: [40]u8 = undefined;
            item.key.set(positionKey(&plain, item.adapter_index, item.frontend_index));
            continue;
        }
        // Keys assigned so far belong to lower-numbered adapters.
        var ordinal: u8 = 0;
        var last: ?u8 = null;
        for (items) |other| {
            if (other.adapter_index >= item.adapter_index) break;
            if (last == other.adapter_index) continue;
            var other_buffer: [256]u8 = undefined;
            if (!std.mem.eql(u8, baseKey(ports, &other_buffer, other), base)) continue;
            last = other.adapter_index;
            ordinal += 1;
        }
        var key: [300]u8 = undefined;
        item.key.set(std.fmt.bufPrint(&key, "{s}/{d}.{d}", .{ base, ordinal, item.frontend_index }) catch base);
    }
}

fn settleSerial(ports: *tuner_ports.Registry, item: Located, all: []const Located) void {
    var buffer: [256]u8 = undefined;
    const serial_key = serialKey(&buffer, &item.usb);
    if (serial_key.len == 0) return;
    var present: [max_adapters]Text = undefined;
    var count: usize = 0;
    next: for (all) |*other| {
        var other_buffer: [256]u8 = undefined;
        if (!std.mem.eql(u8, serialKey(&other_buffer, &other.usb), serial_key)) continue;
        var port = Text{};
        port.set(portKey(&other_buffer, &other.usb));
        for (present[0..count]) |*seen| if (std.mem.eql(u8, seen.slice(), port.slice())) continue :next;
        if (count == present.len) break;
        present[count] = port;
        count += 1;
    }
    ports.settle(serial_key, present[0..count]);
}

fn baseKey(ports: *tuner_ports.Registry, buffer: []u8, item: Located) []const u8 {
    if (item.usb.vendor_id.len > 0) {
        var port_buffer: [256]u8 = undefined;
        const port = portKey(&port_buffer, &item.usb);
        const serial = serialKey(buffer, &item.usb);
        if (serial.len > 0 and ports.owns(serial, port)) return serial;
        return portKey(buffer, &item.usb);
    }
    if (item.pci_slot.len > 0) return std.fmt.bufPrint(buffer, "pci:{s}", .{item.pci_slot.slice()}) catch "";
    return "";
}

/// Empty for a device without a serial number worth the name.
fn serialKey(buffer: []u8, usb: *const UsbDevice) []const u8 {
    const serial = usableSerial(usb.serial.slice());
    if (usb.vendor_id.len == 0 or serial.len == 0) return "";
    return std.fmt.bufPrint(buffer, "usb:{s}:{s}:{s}", .{ usb.vendor_id.slice()[0..@min(4, usb.vendor_id.len)], usb.product_id.slice()[0..@min(4, usb.product_id.len)], serial }) catch "";
}

fn portKey(buffer: []u8, usb: *const UsbDevice) []const u8 {
    return std.fmt.bufPrint(buffer, "usb:{s}:{s}@{s}-{s}", .{ usb.vendor_id.slice()[0..@min(4, usb.vendor_id.len)], usb.product_id.slice()[0..@min(4, usb.product_id.len)], usb.bus.slice()[0..@min(8, usb.bus.len)], usb.port_path.slice()[0..@min(32, usb.port_path.len)] }) catch "";
}

/// "00000001" and the like are factory placeholders, not serial numbers.
fn usableSerial(serial: []const u8) []const u8 {
    if (std.mem.trimStart(u8, serial, "0").len < 4) return "";
    return serial[0..@min(serial.len, 80)];
}

/// The key of a tuner known only by its number, as every pin was before tuners
/// were identified by their hardware.
pub fn positionKey(buffer: []u8, adapter_index: u8, frontend_index: u8) []const u8 {
    return std.fmt.bufPrint(buffer, "adapter{d}/frontend{d}", .{ adapter_index, frontend_index }) catch unreachable;
}

fn cachedIdentity(io: std.Io, item: *Located) bool {
    probes.mutex.lockUncancelable(io);
    defer probes.mutex.unlock(io);
    const probe = probes.slot(item.adapter_index, item.frontend_index);
    if (!probe.matches(item.adapter_index, item.frontend_index, item.node)) return false;
    item.usb = probe.usb;
    item.pci_slot = probe.pci_slot;
    return true;
}

fn storeIdentity(io: std.Io, item: Located) void {
    // Just after a hot-plug the node can appear before sysfs is filled in.
    // An identity read then is not kept, so the next pass reads it again.
    if (item.usb.vendor_id.len == 0 and item.pci_slot.len == 0) return;
    probes.mutex.lockUncancelable(io);
    defer probes.mutex.unlock(io);
    probes.slot(item.adapter_index, item.frontend_index).* = .{
        .used = true,
        .adapter_index = item.adapter_index,
        .frontend_index = item.frontend_index,
        .node = item.node,
        .usb = item.usb,
        .pci_slot = item.pci_slot,
    };
}

/// `now_ms` null reads everything afresh and leaves the cache alone.
fn inspect(io: std.Io, item: Located, now_ms: ?i64) ?Frontend {
    const mode = tuner_policy.modeOf(io, item.key.slice());
    var frontend = Frontend{ .index = item.frontend_index };
    if (mode != .disabled) {
        frontend = (if (now_ms) |now| inspectCached(io, item, now) else inspectNode(io, item, null)) orelse return null;
    }
    frontend.usb = item.usb;
    frontend.key = item.key;
    frontend.mode = mode;
    frontend.systems = tuner_policy.systemsOf(io, item.key.slice());
    frontend.has_demux = nodeExists(io, item.adapter_index, item.frontend_index, "demux");
    frontend.has_dvr = nodeExists(io, item.adapter_index, item.frontend_index, "dvr");
    frontend.has_ca = nodeExists(io, item.adapter_index, item.frontend_index, "ca");
    frontend.has_network = nodeExists(io, item.adapter_index, item.frontend_index, "net");
    return frontend;
}

fn inspectCached(io: std.Io, item: Located, now_ms: i64) ?Frontend {
    var known: ?Frontend = null;
    {
        probes.mutex.lockUncancelable(io);
        defer probes.mutex.unlock(io);
        const probe = probes.slot(item.adapter_index, item.frontend_index);
        if (probe.matches(item.adapter_index, item.frontend_index, item.node)) {
            if (probe.opened) |opened| {
                if (now_ms - probe.signal_at_ms < signal_refresh_ms) return opened;
                known = opened;
            }
        }
    }
    const frontend = inspectNode(io, item, known) orelse return null;
    probes.mutex.lockUncancelable(io);
    defer probes.mutex.unlock(io);
    const probe = probes.slot(item.adapter_index, item.frontend_index);
    if (probe.matches(item.adapter_index, item.frontend_index, item.node)) {
        probe.opened = frontend;
        probe.signal_at_ms = now_ms;
    }
    return frontend;
}

/// Open the node read-only and read its signal, and its capabilities too
/// unless `known` already has them.
fn inspectNode(io: std.Io, item: Located, known: ?Frontend) ?Frontend {
    var path_buffer: [80]u8 = undefined;
    const path = frontendPath(&path_buffer, item.adapter_index, item.frontend_index) catch return null;
    const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return null;
    defer file.close(io);
    if (known) |value| {
        var frontend = value;
        frontend.signal = readSignalMetrics(file);
        return frontend;
    }
    return inspectFrontend(file, item.frontend_index);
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
    if (!frontend.systems.allows(delivery_system)) return false;
    return hardwareSupports(frontend, delivery_system);
}

/// What the hardware can receive, ignoring the operator's restriction.
pub fn hardwareSupports(frontend: Frontend, delivery_system: u8) bool {
    // Older DVBv3 drivers do not enumerate delivery systems; their OFDM
    // frontend type still proves DVB-T support.
    if (frontend.delivery_system_count == 0) return delivery_system == uapi.sys_dvbt and frontend.legacy_type == 2;
    for (frontend.delivery_systems[0..frontend.delivery_system_count]) |candidate| {
        if (candidate == delivery_system) return true;
    }
    return false;
}

fn inspectFrontend(file: std.Io.File, frontend_index: u8) Frontend {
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

fn pciSlot(io: std.Io, adapter_index: u8, frontend_index: u8) Text {
    const uevent = sysfsValue(io, adapter_index, frontend_index, "uevent");
    var lines = std.mem.tokenizeScalar(u8, uevent.slice(), '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "PCI_SLOT_NAME=")) continue;
        var slot = Text{};
        slot.set(line["PCI_SLOT_NAME=".len..]);
        return slot;
    }
    return .{};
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

fn testUsb(adapter_index: u8, serial: []const u8, port: []const u8) Located {
    var item = Located{ .adapter_index = adapter_index, .frontend_index = 0 };
    item.usb.vendor_id.set("045e");
    item.usb.product_id.set("02d5");
    item.usb.serial.set(serial);
    item.usb.bus.set("3");
    item.usb.port_path.set(port);
    return item;
}

test "a tuner keeps its key when Linux renumbers it or it moves port" {
    var ports = tuner_ports.Registry{};
    var before = [_]Located{ testUsb(0, "000817280615", "1"), testUsb(1, "006432220515", "2") };
    var after = [_]Located{ testUsb(0, "006432220515", "4"), testUsb(1, "000817280615", "1") };
    assignKeys(&ports, &before);
    assignKeys(&ports, &after);
    try std.testing.expectEqualStrings("usb:045e:02d5:000817280615/0.0", before[0].key.slice());
    try std.testing.expectEqualStrings(before[0].key.slice(), after[1].key.slice());
    try std.testing.expectEqualStrings(before[1].key.slice(), after[0].key.slice());
}

test "a placeholder serial number is not used, and a shared one only by its first stick" {
    var ports = tuner_ports.Registry{};
    var items = [_]Located{ testUsb(0, "00000001", "1"), testUsb(1, "ABCD1234", "2"), testUsb(2, "ABCD1234", "3") };
    assignKeys(&ports, &items);
    try std.testing.expectEqualStrings("usb:045e:02d5@3-1/0.0", items[0].key.slice());
    try std.testing.expectEqualStrings("usb:045e:02d5:ABCD1234/0.0", items[1].key.slice());
    try std.testing.expectEqualStrings("usb:045e:02d5@3-3/0.0", items[2].key.slice());
}

test "two adapters on one stick get different keys, and unidentified ones go by number" {
    var ports = tuner_ports.Registry{};
    var items = [_]Located{ testUsb(0, "ABCD1234", "1"), testUsb(1, "ABCD1234", "1"), .{ .adapter_index = 2, .frontend_index = 1 } };
    assignKeys(&ports, &items);
    try std.testing.expectEqualStrings("usb:045e:02d5:ABCD1234/0.0", items[0].key.slice());
    try std.testing.expectEqualStrings("usb:045e:02d5:ABCD1234/1.0", items[1].key.slice());
    try std.testing.expectEqualStrings("adapter2/frontend1", items[2].key.slice());
}

test "sticks sharing a serial number keep their keys whichever of them is plugged in" {
    const first = "usb:045e:02d5:ABCD1234/0.0";
    const second = "usb:045e:02d5@3-2/0.0";
    var ports = tuner_ports.Registry{};
    // One stick, disabled under its serial; then another with the same serial.
    var alone = [_]Located{testUsb(0, "ABCD1234", "1")};
    assignKeys(&ports, &alone);
    try std.testing.expectEqualStrings(first, alone[0].key.slice());
    var both = [_]Located{ testUsb(0, "ABCD1234", "2"), testUsb(1, "ABCD1234", "1") };
    assignKeys(&ports, &both);
    try std.testing.expectEqualStrings(second, both[0].key.slice());
    try std.testing.expectEqualStrings(first, both[1].key.slice());
    // Started again from what was stored, with only the second there.
    var stored = tuner_ports.Registry{};
    for (ports.bindings[0..ports.count]) |*item| try std.testing.expect(stored.add(item.serial_key.slice(), item.port_key.slice(), item.owner));
    var only_second = [_]Located{testUsb(0, "ABCD1234", "2")};
    assignKeys(&stored, &only_second);
    try std.testing.expectEqualStrings(second, only_second[0].key.slice());
    // The first comes back on a port nothing has used.
    var moved = [_]Located{ testUsb(0, "ABCD1234", "2"), testUsb(1, "ABCD1234", "7") };
    assignKeys(&stored, &moved);
    try std.testing.expectEqualStrings(second, moved[0].key.slice());
    try std.testing.expectEqualStrings(first, moved[1].key.slice());
    // Nothing new to store while nothing changes.
    stored.changed = false;
    assignKeys(&stored, &moved);
    try std.testing.expect(!stored.changed);
}

test "a cached identity is reused only for the same device node, and an empty one is never kept" {
    const io = std.testing.io;
    var item = Located{ .adapter_index = 31, .frontend_index = 7, .node = .{ .inode = 10, .rdev_major = 212, .rdev_minor = 3 } };
    // A node whose sysfs entry is not filled in yet.
    storeIdentity(io, item);
    var probe = item;
    try std.testing.expect(!cachedIdentity(io, &probe));

    item.usb.vendor_id.set("2040");
    item.usb.serial.set("4034123456");
    storeIdentity(io, item);
    probe = Located{ .adapter_index = 31, .frontend_index = 7, .node = item.node };
    try std.testing.expect(cachedIdentity(io, &probe));
    try std.testing.expectEqualStrings("4034123456", probe.usb.serial.slice());

    // Unplugged and plugged back in: same numbers, new node.
    probe = Located{ .adapter_index = 31, .frontend_index = 7, .node = .{ .inode = 11, .rdev_major = 212, .rdev_minor = 3 } };
    try std.testing.expect(!cachedIdentity(io, &probe));
}

test "every present tuner keeps its own cached identity" {
    const io = std.testing.io;
    // Adapters 0 and 2 once shared a slot and evicted each other every pass.
    for ([_]u8{ 20, 22, 24 }) |adapter| {
        var item = Located{ .adapter_index = adapter, .frontend_index = 0, .node = .{ .inode = adapter } };
        item.usb.vendor_id.set("045e");
        storeIdentity(io, item);
    }
    for ([_]u8{ 20, 22, 24 }) |adapter| {
        var probe = Located{ .adapter_index = adapter, .frontend_index = 0, .node = .{ .inode = adapter } };
        try std.testing.expect(cachedIdentity(io, &probe));
    }
}
