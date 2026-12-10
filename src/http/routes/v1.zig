const auth = @import("v1/auth.zig");
const backup = @import("v1/backup.zig");
const channels = @import("v1/channels.zig");
const epg = @import("v1/epg.zig");
const guide = @import("v1/guide.zig");
const lineup = @import("v1/lineup.zig");
const logs = @import("v1/logs.zig");
const metrics = @import("v1/metrics.zig");
const multiplexes = @import("v1/multiplexes.zig");
const operations = @import("v1/operations.zig");
const playlists = @import("v1/playlists.zig");
const scans = @import("v1/scans.zig");
const scan_targets = @import("v1/scan_targets.zig");
const settings = @import("v1/settings.zig");
const streams = @import("v1/streams.zig");
const tuners = @import("v1/tuners.zig");
const users = @import("v1/users.zig");

/// Version 1 of the operations API.  Every module below registers paths
/// relative to the mount prefix, so a future `v2.zig` can mount its own set
/// (reusing whichever v1 modules are unchanged) without either version having
/// to know its own prefix.
pub fn register(router: anytype) void {
    auth.register(router);
    users.register(router);
    settings.register(router);
    backup.register(router);
    operations.register(router);
    tuners.register(router);
    multiplexes.register(router);
    channels.register(router);
    lineup.register(router);
    playlists.register(router);
    guide.register(router);
    epg.register(router);
    streams.register(router);
    metrics.register(router);
    scans.register(router);
    scan_targets.register(router);
    logs.register(router);
}

test {
    _ = auth;
    _ = backup;
    _ = channels;
    _ = epg;
    _ = guide;
    _ = lineup;
    _ = logs;
    _ = metrics;
    _ = multiplexes;
    _ = operations;
    _ = playlists;
    _ = scans;
    _ = scan_targets;
    _ = settings;
    _ = streams;
    _ = tuners;
    _ = users;
}
