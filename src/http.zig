//! HTTP is split by responsibility under `src/http/`.  Keep this facade so
//! callers have one stable import while routes remain small and focused.

pub const App = @import("http/app.zig").App;

pub fn serve(app: *App) !void {
    return @import("http/server.zig").serve(app);
}

pub const installSignalHandling = @import("http/server.zig").installSignalHandling;

test {
    _ = @import("http/app.zig");
    _ = @import("http/server.zig");
    _ = @import("http/response.zig");
    _ = @import("http/compression.zig");
    _ = @import("http/middleware.zig");
    _ = @import("http/trusted_network.zig");
    _ = @import("http/host_check.zig");
    _ = @import("http/stream_session.zig");
    _ = @import("http/json.zig");
    _ = @import("http/routes.zig");
}
