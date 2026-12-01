//! Which USB port each tuner serial number belongs to.
//!
//! Some makers give every stick the same serial number. The first port such a
//! serial is seen on owns it, and any other stick with it goes by its port.
//! That is remembered, because a stick's identity must not depend on whether
//! the other one happens to be plugged in: a disabled tuner would be opened.
//! A serial whose owner is absent follows its stick to a port not seen before.

const std = @import("std");
const Text = @import("frontend.zig").Text;

pub const max_bindings = 128;

pub const Binding = struct {
    serial_key: Text = .{},
    port_key: Text = .{},
    /// The stick known by the serial, rather than one that shares it.
    owner: bool = false,
};

pub const Registry = struct {
    bindings: [max_bindings]Binding = @splat(.{}),
    count: usize = 0,
    /// Differs from what is stored.
    changed: bool = false,

    pub fn add(self: *Registry, serial_key: []const u8, port_key: []const u8, owner: bool) bool {
        if (self.find(serial_key, port_key)) |existing| {
            existing.owner = owner;
            return true;
        }
        if (self.count == max_bindings) return false;
        const binding = &self.bindings[self.count];
        binding.* = .{ .owner = owner };
        binding.serial_key.set(serial_key);
        binding.port_key.set(port_key);
        self.count += 1;
        return true;
    }

    pub fn owns(self: *Registry, serial_key: []const u8, port_key: []const u8) bool {
        return if (self.find(serial_key, port_key)) |binding| binding.owner else false;
    }

    /// Take in every port a serial is present on now.
    pub fn settle(self: *Registry, serial_key: []const u8, ports: []const Text) void {
        const owner = self.ownerOf(serial_key);
        const owner_present = if (owner) |binding| contains(ports, binding.port_key.slice()) else false;
        if (!owner_present) {
            for (ports) |*port| {
                if (self.find(serial_key, port.slice()) != null) continue;
                // New here: the owner has moved, or there has not been one.
                if (owner) |binding| {
                    binding.port_key = port.*;
                } else if (!self.add(serial_key, port.slice(), true)) return;
                self.changed = true;
                break;
            }
        }
        for (ports) |*port| {
            if (self.find(serial_key, port.slice()) != null) continue;
            if (self.add(serial_key, port.slice(), false)) self.changed = true;
        }
    }

    fn ownerOf(self: *Registry, serial_key: []const u8) ?*Binding {
        for (self.bindings[0..self.count]) |*binding| {
            if (binding.owner and std.mem.eql(u8, binding.serial_key.slice(), serial_key)) return binding;
        }
        return null;
    }

    fn find(self: *Registry, serial_key: []const u8, port_key: []const u8) ?*Binding {
        for (self.bindings[0..self.count]) |*binding| {
            if (std.mem.eql(u8, binding.serial_key.slice(), serial_key) and std.mem.eql(u8, binding.port_key.slice(), port_key)) return binding;
        }
        return null;
    }
};

fn contains(ports: []const Text, wanted: []const u8) bool {
    for (ports) |*port| if (std.mem.eql(u8, port.slice(), wanted)) return true;
    return false;
}

/// Process-wide, like the hardware it describes. Hold `mutex` to use it.
pub var mutex: std.Io.Mutex = .init;
pub var registry: Registry = .{};

/// Restore one stored binding, before the first discovery.
pub fn restore(io: std.Io, serial_key: []const u8, port_key: []const u8, owner: bool) void {
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    _ = registry.add(serial_key, port_key, owner);
}

/// A copy to store, if anything changed since the last one.
pub fn takeChanged(io: std.Io) ?Registry {
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    if (!registry.changed) return null;
    registry.changed = false;
    return registry;
}

/// Storing failed; offer it again.
pub fn markChanged(io: std.Io) void {
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    registry.changed = true;
}
