//! Opening and closing DVR nodes, and keeping a reserved tuner's open.
//!
//! Linux has no way to reserve a tuner. Holding the frontend open would shut
//! other programs out, but it also starts the kernel's frontend thread, which
//! keeps the demodulator awake. The DVR node allows one reader and opening it
//! does not touch the frontend, so a reserved tuner holds that instead: it can
//! sleep while other programs cannot read a stream from it. They can still
//! open the frontend, so this discourages rather than prevents.
//!
//! Every DVR open in the process goes through here, so a stream takes over the
//! held handle instead of competing with it.

const std = @import("std");
const demux = @import("demux.zig");
const frontend = @import("frontend.zig");
const uapi_max_adapters = frontend.max_adapters;
const max_frontends = frontend.max_frontends;

pub const Hold = enum {
    /// Not reserved.
    none,
    /// Reserved and either held idle or in use by DVBZig.
    held,
    /// Reserved, but another program has it.
    blocked,
};

const Slot = struct {
    wanted: bool = false,
    blocked: bool = false,
    lent: bool = false,
    file: ?std.Io.File = null,
};

var mutex: std.Io.Mutex = .init;
var slots: [uapi_max_adapters][max_frontends]Slot = @splat(@splat(.{}));

/// Open the DVR node for reading, non-blocking, with nothing stale in it.
pub fn open(io: std.Io, adapter_index: u8, frontend_index: u8) !std.Io.File {
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    const slot = &slots[adapter_index][frontend_index];
    if (slot.file) |file| {
        slot.file = null;
        if (!gone(file) and drain(file)) {
            slot.lent = true;
            return file;
        }
        file.close(io);
    }
    const file = try openNode(io, adapter_index, frontend_index);
    slot.lent = true;
    return file;
}

/// Give the handle back. A reserved tuner keeps it; otherwise it is closed.
pub fn close(io: std.Io, adapter_index: u8, frontend_index: u8, file: std.Io.File) void {
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    const slot = &slots[adapter_index][frontend_index];
    slot.lent = false;
    if (slot.wanted and slot.file == null and !gone(file)) {
        slot.file = file;
    } else {
        file.close(io);
    }
}

pub fn holdOf(io: std.Io, adapter_index: u8, frontend_index: u8) Hold {
    if (adapter_index >= uapi_max_adapters or frontend_index >= max_frontends) return .none;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    const slot = slots[adapter_index][frontend_index];
    if (!slot.wanted) return .none;
    return if (slot.blocked) .blocked else .held;
}

/// Bring one node's hold in line with what is wanted. The device monitor calls
/// this every half second. It must let go promptly when a tuner is unplugged:
/// the kernel does not finish removing the device while its DVR is open.
pub fn sync(io: std.Io, adapter_index: u8, frontend_index: u8, wanted: bool) void {
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    const slot = &slots[adapter_index][frontend_index];
    slot.wanted = wanted;
    if (slot.file) |file| if (!wanted or gone(file)) {
        file.close(io);
        slot.file = null;
    };
    if (!wanted or slot.lent or slot.file != null) {
        slot.blocked = false;
        return;
    }
    if (openNode(io, adapter_index, frontend_index)) |file| {
        slot.file = file;
        slot.blocked = false;
    } else |_| {
        slot.blocked = true;
    }
}

fn openNode(io: std.Io, adapter_index: u8, frontend_index: u8) !std.Io.File {
    var path: [80]u8 = undefined;
    var file = try std.Io.Dir.openFileAbsolute(io, try frontend.dvrPath(&path, adapter_index, frontend_index), .{});
    demux.enableNonblocking(&file);
    return file;
}

fn gone(file: std.Io.File) bool {
    var fds = [_]std.posix.pollfd{.{ .fd = file.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    _ = std.posix.poll(&fds, 0) catch return true;
    return fds[0].revents & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL) != 0;
}

/// Discard what the last user left behind. Bounded, because a filter may
/// already be feeding the buffer again. False means the handle is unusable.
fn drain(file: std.Io.File) bool {
    var buffer: [64 * 1024]u8 = undefined;
    for (0..64) |_| switch (demux.readDvr(file, &buffer)) {
        .data => |count| if (count == 0) return false,
        .overrun => {},
        .empty => return true,
        .failed => return false,
    };
    return true;
}

test "a handle returned to a reserved tuner is kept, lent again, then closed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Any file will do: nothing here reads DVB data.
    const file = try tmp.dir.createFile(io, "dvr", .{ .read = true });
    const slot = &slots[31][7];
    defer slot.* = .{};
    slot.* = .{ .wanted = true, .lent = true };
    close(io, 31, 7, file);
    try std.testing.expect(slot.file != null and !slot.lent);
    try std.testing.expectEqual(Hold.held, holdOf(io, 31, 7));
    sync(io, 31, 7, false);
    try std.testing.expect(slot.file == null);
    try std.testing.expectEqual(Hold.none, holdOf(io, 31, 7));
    // No such device: reserved, and waiting for it.
    sync(io, 31, 7, true);
    try std.testing.expectEqual(Hold.blocked, holdOf(io, 31, 7));
}
