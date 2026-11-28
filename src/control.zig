//! The runtime that owns the tuners.
//!
//! `tuner_manager` holds the frontend leases and `mux_manager` decides what
//! each frontend should be doing (see docs/CONTROL_PLANE.md). `mux_stream` is
//! the data plane that fans one tuned multiplex out to many viewers, and
//! `streams` records those viewers for the operations view. `device_monitor`
//! follows hot-plug, and `scan` and `epg_refresh` are the background jobs that
//! borrow a frontend to read the broadcast tables.

pub const tuner_manager = @import("control/tuner_manager.zig");
pub const mux_manager = @import("control/mux_manager.zig");
pub const mux_stream = @import("control/mux_stream.zig");
pub const streams = @import("control/streams.zig");
pub const device_monitor = @import("control/device_monitor.zig");
pub const scan = @import("control/scan.zig");
pub const epg_refresh = @import("control/epg_refresh.zig");

test {
    _ = tuner_manager;
    _ = mux_manager;
    _ = mux_stream;
    _ = streams;
    _ = device_monitor;
    _ = scan;
    _ = epg_refresh;
}
