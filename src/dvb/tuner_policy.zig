//! What the operator allows each tuner to be used for, by tuner identity.
//!
//! Discovery consults this before it opens a device, so a disabled tuner is
//! never touched. Settings live in the database; `App` loads them here at
//! startup and after each change.

const std = @import("std");
const Text = @import("frontend.zig").Text;
const uapi = @import("uapi.zig");

pub const Mode = enum {
    /// Used when needed, and free to other programs while idle.
    shared,
    /// The same, but the stream output stays open while idle, so other
    /// programs cannot read from the tuner. See `dvr.zig`.
    reserved,
    /// Never opened.
    disabled,
};

pub const max_entries = 64;

const Entry = struct { key: Text = .{}, mode: Mode = .shared };

/// Process-wide, like the hardware it describes.
var mutex: std.Io.Mutex = .init;
var entries: [max_entries]Entry = @splat(.{});

pub fn modeOf(io: std.Io, key: []const u8) Mode {
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    for (&entries) |*entry| if (entry.mode != .shared and std.mem.eql(u8, entry.key.slice(), key)) return entry.mode;
    return .shared;
}

/// Returns false when too many tuners already have a setting.
pub fn set(io: std.Io, key: []const u8, mode: Mode) bool {
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    var free: ?*Entry = null;
    for (&entries) |*entry| {
        if (entry.mode == .shared) {
            if (free == null) free = entry;
        } else if (std.mem.eql(u8, entry.key.slice(), key)) {
            entry.mode = mode;
            return true;
        }
    }
    if (mode == .shared) return true;
    const entry = free orelse return false;
    entry.key.set(key);
    entry.mode = mode;
    return true;
}

/// Which delivery systems DVBZig may use a tuner for, whatever else the
/// hardware supports. A restricted tuner is never offered a multiplex of
/// another system: not for viewing, scanning or guide collection.
pub const Systems = enum {
    all,
    @"DVB-T",
    @"DVB-T2",

    pub fn allows(self: Systems, delivery_system: u8) bool {
        return switch (self) {
            .all => true,
            .@"DVB-T" => delivery_system == uapi.sys_dvbt,
            .@"DVB-T2" => delivery_system == uapi.sys_dvbt2,
        };
    }
};

const SystemsEntry = struct { key: Text = .{}, systems: Systems = .all };
var systems_entries: [max_entries]SystemsEntry = @splat(.{});

pub fn systemsOf(io: std.Io, key: []const u8) Systems {
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    for (&systems_entries) |*entry| if (entry.systems != .all and std.mem.eql(u8, entry.key.slice(), key)) return entry.systems;
    return .all;
}

/// Returns false when too many tuners already have a restriction.
pub fn setSystems(io: std.Io, key: []const u8, systems: Systems) bool {
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    var free: ?*SystemsEntry = null;
    for (&systems_entries) |*entry| {
        if (entry.systems == .all) {
            if (free == null) free = entry;
        } else if (std.mem.eql(u8, entry.key.slice(), key)) {
            entry.systems = systems;
            return true;
        }
    }
    if (systems == .all) return true;
    const entry = free orelse return false;
    entry.key.set(key);
    entry.systems = systems;
    return true;
}

test "a tuner may use every system until it is restricted" {
    const io = std.testing.io;
    try std.testing.expectEqual(Systems.all, systemsOf(io, "test:s"));
    try std.testing.expect(setSystems(io, "test:s", .@"DVB-T"));
    try std.testing.expectEqual(Systems.@"DVB-T", systemsOf(io, "test:s"));
    try std.testing.expect(Systems.@"DVB-T".allows(uapi.sys_dvbt));
    try std.testing.expect(!Systems.@"DVB-T".allows(uapi.sys_dvbt2));
    try std.testing.expect(setSystems(io, "test:s", .all));
    try std.testing.expectEqual(Systems.all, systemsOf(io, "test:s"));
}

test "a tuner is shared until it is given another mode" {
    const io = std.testing.io;
    try std.testing.expectEqual(Mode.shared, modeOf(io, "test:a"));
    try std.testing.expect(set(io, "test:a", .disabled));
    try std.testing.expectEqual(Mode.disabled, modeOf(io, "test:a"));
    try std.testing.expectEqual(Mode.shared, modeOf(io, "test:b"));
    try std.testing.expect(set(io, "test:a", .shared));
    try std.testing.expectEqual(Mode.shared, modeOf(io, "test:a"));
}
