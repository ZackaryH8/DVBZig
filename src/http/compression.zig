//! gzip for responses that are large and compress well: the web bundles and
//! the XMLTV guide (4.6 MB of XML is about 0.7 MB gzipped). Static files are
//! compressed once and kept, keyed by their size and modification time, so a
//! rebuilt bundle is picked up without a restart and never served stale.

const std = @import("std");
const httpz = @import("httpz");
const flate = std.compress.flate;

/// Whether the client takes a gzip body. Only an explicit `gzip;q=0` refuses.
pub fn acceptsGzip(req: *const httpz.Request) bool {
    const header = req.header("accept-encoding") orelse return false;
    return acceptsGzipHeader(header);
}

fn acceptsGzipHeader(header: []const u8) bool {
    var codings = std.mem.splitScalar(u8, header, ',');
    while (codings.next()) |raw| {
        const coding = std.mem.trim(u8, raw, " \t");
        var parts = std.mem.splitScalar(u8, coding, ';');
        const name = std.mem.trim(u8, parts.first(), " \t");
        if (!std.ascii.eqlIgnoreCase(name, "gzip") and !std.mem.eql(u8, name, "*")) continue;
        while (parts.next()) |param| {
            const p = std.mem.trim(u8, param, " \t");
            if (std.mem.startsWith(u8, p, "q=") and std.fmt.parseFloat(f32, p[2..]) catch 1 == 0) return false;
        }
        return true;
    }
    return false;
}

/// Worth compressing: text formats and WebAssembly. Images and fonts are
/// already compressed.
pub fn compressible(content_type: []const u8) bool {
    const prefixes = [_][]const u8{ "text/", "application/javascript", "application/json", "application/xml", "application/wasm", "application/manifest+json", "image/svg+xml" };
    for (prefixes) |prefix| if (std.mem.startsWith(u8, content_type, prefix)) return true;
    return false;
}

pub fn gzip(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = try .initCapacity(allocator, data.len / 4 + 64);
    errdefer out.deinit();
    const window = try allocator.alloc(u8, flate.max_window_len);
    defer allocator.free(window);
    var compressor = try flate.Compress.init(&out.writer, window, .gzip, .default);
    try compressor.writer.writeAll(data);
    try compressor.finish();
    return out.toOwnedSlice();
}

/// Mark a response body as gzip. Callers that choose between encodings must
/// also send `Vary: Accept-Encoding`, which `vary` does.
pub fn markGzip(res: *httpz.Response) void {
    res.header("Content-Encoding", "gzip");
}

pub fn vary(res: *httpz.Response) void {
    res.header("Vary", "Accept-Encoding");
}

/// Compressed copies of static files, owned by the cache.
pub const AssetCache = struct {
    mutex: std.Io.Mutex = .init,
    entries: [16]Entry = @splat(.{}),
    next_victim: usize = 0,

    const Entry = struct {
        name: [128]u8 = undefined,
        name_len: usize = 0,
        size: u64 = 0,
        mtime_ns: i96 = 0,
        body: ?[]u8 = null,
    };

    pub fn deinit(self: *AssetCache, allocator: std.mem.Allocator) void {
        for (&self.entries) |*entry| if (entry.body) |body| allocator.free(body);
        self.* = .{};
    }

    /// The gzip copy of `data`, as `name` was at `size` and `mtime_ns`,
    /// copied into `arena`. Compresses and remembers it on a miss; a name
    /// too long to key is compressed every time.
    pub fn get(self: *AssetCache, io: std.Io, allocator: std.mem.Allocator, arena: std.mem.Allocator, name: []const u8, size: u64, mtime_ns: i96, data: []const u8) ![]const u8 {
        if (name.len <= 128) {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.find(name)) |entry| if (entry.size == size and entry.mtime_ns == mtime_ns) {
                if (entry.body) |body| return arena.dupe(u8, body);
            };
        }
        const compressed = try gzip(allocator, data);
        if (name.len > 128) {
            defer allocator.free(compressed);
            return arena.dupe(u8, compressed);
        }
        const copy = try arena.dupe(u8, compressed);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const entry = self.find(name) orelse self.free() orelse blk: {
            self.next_victim = (self.next_victim + 1) % self.entries.len;
            break :blk &self.entries[self.next_victim];
        };
        if (entry.body) |old| allocator.free(old);
        @memcpy(entry.name[0..name.len], name);
        entry.* = .{ .name = entry.name, .name_len = name.len, .size = size, .mtime_ns = mtime_ns, .body = compressed };
        return copy;
    }

    fn find(self: *AssetCache, name: []const u8) ?*Entry {
        for (&self.entries) |*entry| {
            if (entry.body != null and std.mem.eql(u8, entry.name[0..entry.name_len], name)) return entry;
        }
        return null;
    }

    fn free(self: *AssetCache) ?*Entry {
        for (&self.entries) |*entry| if (entry.body == null) return entry;
        return null;
    }
};

test "gzip round-trips" {
    const allocator = std.testing.allocator;
    const text = "<tv><programme>News</programme><programme>News</programme></tv>\n" ** 200;
    const packed_body = try gzip(allocator, text);
    defer allocator.free(packed_body);
    try std.testing.expect(packed_body.len < text.len / 10);

    var input: std.Io.Reader = .fixed(packed_body);
    var window: [flate.max_window_len]u8 = undefined;
    var decompress: flate.Decompress = .init(&input, .gzip, &window);
    const unpacked = try decompress.reader.allocRemaining(allocator, .unlimited);
    defer allocator.free(unpacked);
    try std.testing.expectEqualStrings(text, unpacked);
}

test "accept-encoding parsing" {
    try std.testing.expect(acceptsGzipHeader("gzip, deflate, br"));
    try std.testing.expect(acceptsGzipHeader("br;q=1.0, GZIP;q=0.5"));
    try std.testing.expect(acceptsGzipHeader("*"));
    try std.testing.expect(!acceptsGzipHeader("gzip;q=0"));
    try std.testing.expect(!acceptsGzipHeader("identity"));
    try std.testing.expect(!acceptsGzipHeader("deflate, br"));
}

test "a cached asset is recompressed when the file changes" {
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cache: AssetCache = .{};
    defer cache.deinit(allocator);
    const io = std.testing.io;

    const first = try cache.get(io, allocator, arena, "app.js", 3, 1, "one");
    const again = try cache.get(io, allocator, arena, "app.js", 3, 1, "XXX"); // stale data, same key: cached
    try std.testing.expectEqualSlices(u8, first, again);
    const changed = try cache.get(io, allocator, arena, "app.js", 3, 2, "two");
    try std.testing.expect(!std.mem.eql(u8, first, changed));
}
