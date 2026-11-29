//! DVBZig's log output, installed as `std_options.logFn` in main.zig.
//!
//! Every module logs through `std.log.scoped(.<scope>)`, so each line says
//! which part of the server wrote it. What gets written is decided at run time
//! from two environment variables, read once by `configure` before anything
//! else starts:
//!
//!   DVBZIG_LOG_LEVEL   error | warn | info (default) | debug, optionally with
//!                      per-scope overrides: "info,http=debug,dvb=debug"
//!   DVBZIG_LOG_FORMAT  auto (default) | text | json | journal
//!
//! Every level is compiled in (`std_options.log_level = .debug`), so a release
//! build can be switched to debug output without rebuilding.
//!
//! Text lines look like this:
//!
//!   2026-11-28 19:22:01.123 +00:00 INFO  stream   started "BBC ONE East" for 192.168.0.20 ...
//!
//! Timestamps are local time (the `TZ` variable / /etc/localtime), with the
//! UTC offset written out so lines either side of a clock change still sort.
//! JSON lines use UTC. Under systemd, `auto` picks the journal format: no
//! timestamp (journald records its own) and a `<N>` priority prefix, so
//! `journalctl -p warning` filters correctly.

const std = @import("std");

pub const Level = std.log.Level;

/// Every scope DVBZIG_LOG_LEVEL may name: DVBZig's own, then the libraries
/// that log. A scope missing from this list still logs, at the default
/// level, but cannot be given an override, so add new scopes here.
pub const scopes = [_][]const u8{
    "default", // bare std.log calls, including some in vendored httpz
    "main", // startup and shutdown
    "config", // environment validation
    "http", // the access log, slow and failed requests
    "tls", // the built-in HTTPS listener and its certificates
    "httpz", // the vendored HTTP server library
    "auth", // sign-ins, sign-outs, password changes
    "stream", // live-stream sessions
    "mux", // multiplex tuning, warm pins and the shared MUX readers
    "dvb", // the hardware: adapters, frontends, demux
    "devices", // tuner hot-plug and signal telemetry
    "scan", // channel scans
    "epg", // guide collection and its schedule
    "discovery", // HDHomeRun UDP discovery
    "db", // SQLite
    "app", // application state that has no better home
    "websocket", // vendored, unused by DVBZig itself
};

pub const Format = enum { text, json, journal };

/// A level for every scope, as DVBZIG_LOG_LEVEL describes it: a default,
/// and an optional override per entry of `scopes`.
pub const Levels = struct {
    default: Level = .info,
    scopes: [scopes.len]?Level = @splat(null),

    pub fn eql(a: Levels, b: Levels) bool {
        if (a.default != b.default) return false;
        for (a.scopes, b.scopes) |x, y| if (x != y) return false;
        return true;
    }

    /// The DVBZIG_LOG_LEVEL value that produces these levels, such as
    /// `info,http=debug`.
    pub fn format(self: Levels, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.writeAll(specName(self.default));
        for (self.scopes, scopes) |level, name| {
            if (level) |value| try writer.print(",{s}={s}", .{ name, specName(value) });
        }
    }
};

const State = struct {
    levels: Levels = .{},
    format: Format = .text,
};

// The levels in force. Every thread reads them on every log call and the
// console can change them at any time, so each one is a separate atomic; a
// reader seeing a change part-applied only logs one line by the old rule.
const inherit: u8 = 0xff;
var default_level: std.atomic.Value(u8) = .init(@intFromEnum(Level.info));
var scope_levels: [scopes.len]std.atomic.Value(u8) = @splat(.init(inherit));

/// Written once by `configure` before any other thread exists, read without
/// a lock afterwards.
var output_format: Format = .text;
var startup_levels: Levels = .{};

extern "c" fn tzset() void;
extern "c" fn localtime_r(timer: *const i64, result: *Tm) ?*Tm;

/// glibc's `struct tm`, including its BSD `tm_gmtoff` extension.
const Tm = extern struct {
    tm_sec: c_int,
    tm_min: c_int,
    tm_hour: c_int,
    tm_mday: c_int,
    tm_mon: c_int,
    tm_year: c_int,
    tm_wday: c_int,
    tm_yday: c_int,
    tm_isdst: c_int,
    tm_gmtoff: c_long,
    tm_zone: ?[*:0]const u8,
};

/// Read the logging variables. Like the rest of the configuration, a value
/// that cannot be understood stops startup with a message naming it: a typo
/// in DVBZIG_LOG_LEVEL that silently kept the default would leave someone
/// chasing a fault waiting for debug lines that never come.
pub fn configure(environment: *const std.process.Environ.Map) !void {
    tzset();
    var next: State = .{};
    if (nonEmpty(environment.get("DVBZIG_LOG_LEVEL"))) |text| {
        parseLevels(text, &next.levels) catch |err| {
            std.log.scoped(.config).err("DVBZIG_LOG_LEVEL \"{s}\" is not valid: use error, warn, info or debug, optionally followed by scope=level pairs such as \"info,http=debug\". Scopes: {s}", .{ text, scope_list });
            return err;
        };
    }
    const format_text = nonEmpty(environment.get("DVBZIG_LOG_FORMAT")) orelse "auto";
    if (std.ascii.eqlIgnoreCase(format_text, "auto")) {
        next.format = if (stderrIsJournal(environment.get("JOURNAL_STREAM"))) .journal else .text;
    } else {
        next.format = std.meta.stringToEnum(Format, format_text) orelse {
            std.log.scoped(.config).err("DVBZIG_LOG_FORMAT must be auto, text, json or journal, not \"{s}\"", .{format_text});
            return error.InvalidLogFormat;
        };
    }
    output_format = next.format;
    startup_levels = next.levels;
    setLevels(next.levels);
}

/// A one-line description of the active settings, for the startup banner.
pub fn describe(buffer: []u8) []const u8 {
    return std.fmt.bufPrint(buffer, "level {f}, format {t}", .{ currentLevels(), output_format }) catch buffer;
}

/// The levels in force now.
pub fn currentLevels() Levels {
    var levels: Levels = .{ .default = @enumFromInt(default_level.load(.monotonic)) };
    for (&levels.scopes, &scope_levels) |*level, *slot| {
        const value = slot.load(.monotonic);
        level.* = if (value == inherit) null else @enumFromInt(value);
    }
    return levels;
}

/// The levels DVBZIG_LOG_LEVEL asked for, which a restart returns to.
pub fn startupLevels() Levels {
    return startup_levels;
}

pub fn outputFormat() Format {
    return output_format;
}

/// Change the levels in force until the process exits.
pub fn setLevels(levels: Levels) void {
    default_level.store(@intFromEnum(levels.default), .monotonic);
    for (&scope_levels, levels.scopes) |*slot, level| {
        slot.store(if (level) |value| @intFromEnum(value) else inherit, .monotonic);
    }
}

const scope_list = blk: {
    var text: []const u8 = "";
    for (scopes, 0..) |scope, index| text = text ++ (if (index == 0) "" else ", ") ++ scope;
    break :blk text;
};

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    const trimmed = std.mem.trim(u8, text, " \t");
    return if (trimmed.len == 0) null else trimmed;
}

/// A level as DVBZIG_LOG_LEVEL spells it.
pub fn specName(level: Level) []const u8 {
    return switch (level) {
        .err => "error",
        .warn => "warn",
        .info => "info",
        .debug => "debug",
    };
}

pub fn parseLevel(text: []const u8) ?Level {
    const names = [_]struct { []const u8, Level }{
        .{ "error", .err },   .{ "err", .err },
        .{ "warn", .warn },   .{ "warning", .warn },
        .{ "info", .info },   .{ "debug", .debug },
        .{ "trace", .debug },
    };
    for (names) |entry| if (std.ascii.eqlIgnoreCase(text, entry[0])) return entry[1];
    return null;
}

/// The index of `name` in `scopes`, ignoring case.
pub fn scopeIndex(name: []const u8) ?usize {
    for (scopes, 0..) |scope, index| if (std.ascii.eqlIgnoreCase(name, scope)) return index;
    return null;
}

/// A repeated scope takes the last value given, as people expect when they
/// append an override to an existing setting.
fn parseLevels(text: []const u8, into: *Levels) !void {
    var items = std.mem.tokenizeAny(u8, text, ", ");
    while (items.next()) |item| {
        if (std.mem.indexOfScalar(u8, item, '=')) |equals| {
            const index = scopeIndex(item[0..equals]) orelse return error.UnknownLogScope;
            into.scopes[index] = parseLevel(item[equals + 1 ..]) orelse return error.InvalidLogLevel;
        } else {
            into.default = parseLevel(item) orelse return error.InvalidLogLevel;
        }
    }
}

fn levelFor(comptime scope: []const u8) Level {
    const index = comptime scopeIndex(scope);
    if (index) |slot| {
        const value = scope_levels[slot].load(.monotonic);
        if (value != inherit) return @enumFromInt(value);
    }
    return @enumFromInt(default_level.load(.monotonic));
}

/// Whether a message at `level` under `scope` would be written. For callers
/// that would otherwise do real work just to build a debug message.
pub fn enabled(comptime level: Level, comptime scope: @EnumLiteral()) bool {
    return @intFromEnum(level) <= @intFromEnum(levelFor(@tagName(scope)));
}

// ---- recent lines, for the web console ------------------------------------

/// How many of the newest lines are kept for Settings → Logs. Only lines
/// that pass the level filter are kept: what the console shows is what the
/// log itself shows.
pub const ring_capacity = 4096;
const ring_message_bytes = 384;

pub const Entry = struct {
    seq: u64 = 0,
    time_ms: i64 = 0,
    level: Level = .info,
    scope_bytes: [16]u8 = undefined,
    scope_len: u8 = 0,
    message_bytes: [ring_message_bytes]u8 = undefined,
    message_len: u16 = 0,
    /// Shortened to fit here; the stdout log has the whole line.
    truncated: bool = false,

    pub fn scope(self: *const Entry) []const u8 {
        return self.scope_bytes[0..self.scope_len];
    }

    pub fn message(self: *const Entry) []const u8 {
        return self.message_bytes[0..self.message_len];
    }
};

var ring: [ring_capacity]Entry = @splat(.{});
/// The sequence number the next line gets. Sequence numbers start at 1 and
/// never repeat, so a client can ask for "everything after N".
var ring_next: u64 = 1;
var ring_mutex: std.Io.Mutex = .init;

fn remember(line: Line) void {
    const io = std.Options.debug_io;
    ring_mutex.lockUncancelable(io);
    defer ring_mutex.unlock(io);
    const entry = &ring[ring_next % ring_capacity];
    entry.seq = ring_next;
    entry.time_ms = line.now_ms;
    entry.level = line.level;
    const scope_len = @min(line.scope.len, entry.scope_bytes.len);
    @memcpy(entry.scope_bytes[0..scope_len], line.scope[0..scope_len]);
    entry.scope_len = @intCast(scope_len);
    var length = @min(line.message.len, ring_message_bytes);
    if (length < line.message.len) {
        while (length > 0 and line.message[length] & 0xc0 == 0x80) length -= 1;
    }
    @memcpy(entry.message_bytes[0..length], line.message[0..length]);
    entry.message_len = @intCast(length);
    entry.truncated = line.truncated or length < line.message.len;
    ring_next += 1;
}

pub const Filter = struct {
    /// Only lines with a higher sequence number.
    after: u64 = 0,
    /// The least severe level to include.
    min_level: Level = .debug,
    scope: ?[]const u8 = null,
    /// Case-insensitive text the message must contain.
    contains: []const u8 = "",
    limit: usize = 500,
};

pub const Page = struct {
    /// Oldest first.
    entries: []Entry,
    /// The newest sequence number written so far, matching or not. Poll
    /// with `after` set to this.
    latest: u64,
    /// Lines after `after` were lost: they had already left the buffer, or
    /// more matched than `limit` allowed.
    missed: bool,
    storage: []Entry,

    pub fn deinit(self: Page, allocator: std.mem.Allocator) void {
        allocator.free(self.storage);
    }
};

/// The newest lines that match `filter`, copied out so the caller can format
/// them without holding up other threads' logging.
pub fn recent(allocator: std.mem.Allocator, filter: Filter) !Page {
    const limit = @min(filter.limit, ring_capacity);
    const found = try allocator.alloc(Entry, limit);
    errdefer allocator.free(found);
    const io = std.Options.debug_io;
    ring_mutex.lockUncancelable(io);
    defer ring_mutex.unlock(io);
    const latest = ring_next - 1;
    const oldest = if (ring_next > ring_capacity) ring_next - ring_capacity else 1;
    const first = @max(oldest, filter.after + 1);
    var count: usize = 0;
    var seq = latest;
    var missed = filter.after > 0 and filter.after + 1 < oldest;
    while (seq >= first and seq > 0) : (seq -= 1) {
        const entry = &ring[seq % ring_capacity];
        if (@intFromEnum(entry.level) > @intFromEnum(filter.min_level)) continue;
        if (filter.scope) |wanted| if (!std.mem.eql(u8, entry.scope(), wanted)) continue;
        if (filter.contains.len > 0 and std.ascii.indexOfIgnoreCase(entry.message(), filter.contains) == null) continue;
        if (count == limit) {
            missed = missed or filter.after > 0;
            break;
        }
        found[count] = entry.*;
        count += 1;
    }
    std.mem.reverse(Entry, found[0..count]);
    return .{ .entries = found[0..count], .latest = latest, .missed = missed, .storage = found };
}

/// systemd sets JOURNAL_STREAM to the device and inode of the journal socket
/// it connected stdout/stderr to. The variable is inherited by everything the
/// service starts (and by terminals some desktops launch), so it only counts
/// when it really describes this process's stderr.
fn stderrIsJournal(journal_stream: ?[]const u8) bool {
    const text = journal_stream orelse return false;
    const colon = std.mem.indexOfScalar(u8, text, ':') orelse return false;
    const want_dev = std.fmt.parseInt(u64, text[0..colon], 10) catch return false;
    const want_ino = std.fmt.parseInt(u64, text[colon + 1 ..], 10) catch return false;
    const linux = std.os.linux;
    var info: linux.Statx = undefined;
    const rc = linux.statx(2, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &info);
    if (linux.errno(rc) != .SUCCESS) return false;
    return info.ino == want_ino and makedev(info.dev_major, info.dev_minor) == want_dev;
}

/// glibc's encoding of `st_dev`, which is what systemd writes.
fn makedev(major: u32, minor: u32) u64 {
    const ma: u64 = major;
    const mi: u64 = minor;
    return ((ma & 0x00000fff) << 8) | ((ma & 0xfffff000) << 32) | (mi & 0x000000ff) | ((mi & 0xffffff00) << 12);
}

// ---- output -------------------------------------------------------------

const message_capacity = 8 * 1024;
const truncated_marker = " ...(truncated)";

pub fn logFn(
    comptime level: Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    if (!enabled(level, scope)) return;

    // The message is formatted before the stderr lock is taken, so a slow
    // formatter on one thread never holds up every other thread's logging.
    var message_buffer: [message_capacity]u8 = undefined;
    var message_writer: std.Io.Writer = .fixed(&message_buffer);
    var truncated = false;
    message_writer.print(format, args) catch {
        truncated = true;
    };
    const message = std.mem.trimEnd(u8, message_writer.buffered(), "\n");
    const now_ms = std.Io.Clock.real.now(std.Options.debug_io).toMilliseconds();

    const io = std.Options.debug_io;
    const previous = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(previous);
    const line: Line = .{
        .level = level,
        .scope = @tagName(scope),
        .message = message,
        .truncated = truncated,
        .now_ms = now_ms,
        .thread_id = std.Thread.getCurrentId(),
    };
    remember(line);
    var buffer: [1024]u8 = undefined;
    const terminal = std.debug.lockStderr(&buffer).terminal();
    defer std.debug.unlockStderr();
    const written = switch (output_format) {
        .text => writeText(line, terminal),
        .json => writeJson(line, terminal.writer),
        .journal => writeJournal(line, terminal.writer),
    };
    written catch {};
}

const Line = struct {
    level: Level,
    scope: []const u8,
    message: []const u8,
    truncated: bool,
    now_ms: i64,
    thread_id: std.Thread.Id,
};

fn levelName(level: Level) []const u8 {
    return switch (level) {
        .err => "error",
        .warn => "warning",
        .info => "info",
        .debug => "debug",
    };
}

fn levelLabel(level: Level) []const u8 {
    return switch (level) {
        .err => "ERROR",
        .warn => "WARN ",
        .info => "INFO ",
        .debug => "DEBUG",
    };
}

fn writeText(line: Line, terminal: std.Io.Terminal) !void {
    const out = terminal.writer;
    terminal.setColor(.dim) catch {};
    try writeLocalTimestamp(out, line.now_ms);
    terminal.setColor(.reset) catch {};
    try out.writeByte(' ');
    terminal.setColor(switch (line.level) {
        .err => .bright_red,
        .warn => .yellow,
        .info => .green,
        .debug => .cyan,
    }) catch {};
    if (line.level == .err) terminal.setColor(.bold) catch {};
    try out.writeAll(levelLabel(line.level));
    terminal.setColor(.reset) catch {};
    try out.writeByte(' ');
    terminal.setColor(.bold) catch {};
    try out.print("{s:<9} ", .{line.scope});
    terminal.setColor(.reset) catch {};
    // Continuation lines are indented so a multi-line message still reads as
    // one entry and a `grep` on the timestamp column still finds its start.
    try writeIndented(out, line.message, "\n" ++ " " ** 4);
    if (line.truncated) try out.writeAll(truncated_marker);
    try out.writeByte('\n');
}

fn writeJournal(line: Line, out: *std.Io.Writer) !void {
    const priority: u8 = switch (line.level) {
        .err => '3',
        .warn => '4',
        .info => '6',
        .debug => '7',
    };
    const prefix = [_]u8{ '<', priority, '>' };
    try out.writeAll(&prefix);
    try out.print("{s}: ", .{line.scope});
    // journald splits on newlines; carry the priority onto every piece so a
    // continuation line is not filed as an info message.
    try writeIndented(out, line.message, "\n" ++ prefix ++ "    ");
    if (line.truncated) try out.writeAll(truncated_marker);
    try out.writeByte('\n');
}

fn writeJson(line: Line, out: *std.Io.Writer) !void {
    try out.writeAll("{\"time\":\"");
    try writeUtcTimestamp(out, line.now_ms);
    try out.print("\",\"level\":\"{s}\",\"scope\":\"{s}\",\"thread\":{d},\"msg\":", .{ levelName(line.level), line.scope, line.thread_id });
    try std.json.Stringify.encodeJsonString(line.message, .{}, out);
    if (line.truncated) try out.writeAll(",\"truncated\":true");
    try out.writeAll("}\n");
}

fn writeIndented(out: *std.Io.Writer, message: []const u8, separator: []const u8) !void {
    var pieces = std.mem.splitScalar(u8, message, '\n');
    var first = true;
    while (pieces.next()) |piece| {
        if (!first) try out.writeAll(separator);
        first = false;
        try out.writeAll(std.mem.trimEnd(u8, piece, "\r"));
    }
}

/// `2026-11-28 19:22:01.123 +00:00`, in local time.
fn writeLocalTimestamp(out: *std.Io.Writer, now_ms: i64) !void {
    const seconds = @divFloor(now_ms, 1000);
    const millis: u64 = @intCast(@mod(now_ms, 1000));
    var tm: Tm = undefined;
    if (localtime_r(&seconds, &tm) == null) return writeUtcTimestamp(out, now_ms);
    const offset_minutes = @divTrunc(tm.tm_gmtoff, 60);
    const magnitude: u64 = @abs(offset_minutes);
    try out.print("{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}.{d:0>3} {c}{d:0>2}:{d:0>2}", .{
        @as(u32, @intCast(tm.tm_year + 1900)),
        @as(u32, @intCast(tm.tm_mon + 1)),
        @as(u32, @intCast(tm.tm_mday)),
        @as(u32, @intCast(tm.tm_hour)),
        @as(u32, @intCast(tm.tm_min)),
        @as(u32, @intCast(tm.tm_sec)),
        millis,
        @as(u8, if (offset_minutes < 0) '-' else '+'),
        magnitude / 60,
        magnitude % 60,
    });
}

/// RFC 3339 in UTC: `2026-11-28T19:22:01.123Z`.
fn writeUtcTimestamp(out: *std.Io.Writer, now_ms: i64) !void {
    const seconds: u64 = @intCast(@max(0, @divFloor(now_ms, 1000)));
    const millis: u64 = @intCast(@mod(now_ms, 1000));
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = seconds };
    const day = epoch.getEpochDay().calculateYearDay();
    const month_day = day.calculateMonthDay();
    const clock = epoch.getDaySeconds();
    try out.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        clock.getHoursIntoDay(),
        clock.getMinutesIntoHour(),
        clock.getSecondsIntoMinute(),
        millis,
    });
}

// ---- small helpers for log messages -------------------------------------

/// Formats a byte count as `512 B`, `3.4 MiB` or `1.20 GiB`.
pub fn bytes(count: u64) Bytes {
    return .{ .count = count };
}

pub const Bytes = struct {
    count: u64,

    pub fn format(self: Bytes, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const value: f64 = @floatFromInt(self.count);
        if (self.count < 1024) return writer.print("{d} B", .{self.count});
        if (self.count < 1024 * 1024) return writer.print("{d:.1} KiB", .{value / 1024.0});
        if (self.count < 1024 * 1024 * 1024) return writer.print("{d:.1} MiB", .{value / (1024.0 * 1024.0)});
        return writer.print("{d:.2} GiB", .{value / (1024.0 * 1024.0 * 1024.0)});
    }
};

/// Formats a millisecond duration as `850 ms`, `12.3 s` or `1h02m05s`.
pub fn duration(milliseconds: i64) Duration {
    return .{ .ms = @max(0, milliseconds) };
}

pub const Duration = struct {
    ms: i64,

    pub fn format(self: Duration, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const ms: u64 = @intCast(self.ms);
        if (ms < 1000) return writer.print("{d} ms", .{ms});
        if (ms < 60_000) return writer.print("{d:.1} s", .{@as(f64, @floatFromInt(ms)) / 1000.0});
        const total = ms / 1000;
        const hours = total / 3600;
        const minutes = (total % 3600) / 60;
        const seconds = total % 60;
        if (hours == 0) return writer.print("{d}m{d:0>2}s", .{ minutes, seconds });
        return writer.print("{d}h{d:0>2}m{d:0>2}s", .{ hours, minutes, seconds });
    }
};

/// Formats a frequency in Hz as `474.0 MHz`.
pub fn mhz(hz: u32) Mhz {
    return .{ .hz = hz };
}

pub const Mhz = struct {
    hz: u32,

    pub fn format(self: Mhz, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{d}.{d} MHz", .{ self.hz / 1_000_000, (self.hz % 1_000_000) / 100_000 });
    }
};

// ---- tests --------------------------------------------------------------

test "level lists parse a default with per-scope overrides" {
    var parsed: Levels = .{};
    try parseLevels("warn, http=debug,DVB=Debug,http=info", &parsed);
    try std.testing.expectEqual(Level.warn, parsed.default);
    try std.testing.expectEqual(@as(?Level, .info), parsed.scopes[scopeIndex("http").?]);
    try std.testing.expectEqual(@as(?Level, .debug), parsed.scopes[scopeIndex("dvb").?]);
    try std.testing.expectEqual(@as(?Level, null), parsed.scopes[scopeIndex("auth").?]);
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("warn,http=info,dvb=debug", try std.fmt.bufPrint(&buffer, "{f}", .{parsed}));
}

test "level lists refuse unknown levels and scopes" {
    var parsed: Levels = .{};
    try std.testing.expectError(error.InvalidLogLevel, parseLevels("verbose", &parsed));
    try std.testing.expectError(error.UnknownLogScope, parseLevels("info,htp=debug", &parsed));
    try std.testing.expectError(error.InvalidLogLevel, parseLevels("http=", &parsed));
}

test "every scope can be given its own level" {
    var parsed: Levels = .{};
    const text = comptime blk: {
        var all: []const u8 = "";
        for (scopes) |scope| all = all ++ scope ++ "=debug,";
        break :blk all;
    };
    try parseLevels(text, &parsed);
    for (parsed.scopes) |level| try std.testing.expectEqual(@as(?Level, .debug), level);
}

test "runtime levels apply per scope and fall back to the default" {
    const saved = currentLevels();
    defer setLevels(saved);
    var levels: Levels = .{ .default = .warn };
    levels.scopes[scopeIndex("stream").?] = .debug;
    setLevels(levels);
    try std.testing.expect(enabled(.debug, .stream));
    try std.testing.expect(!enabled(.info, .http));
    try std.testing.expect(enabled(.warn, .http));
    // A scope outside the list (a library's) follows the default.
    try std.testing.expect(!enabled(.info, .SomeLibrary));
    try std.testing.expect(currentLevels().eql(levels));
}

test "the recent-lines buffer filters, pages and reports lost lines" {
    // A line before the baseline, so `after` is a real position: a first
    // load (`after` 0) is never reported as having missed anything.
    remember(.{ .level = .info, .scope = "main", .message = "earlier", .truncated = false, .now_ms = 0, .thread_id = 1 });
    const base = ring_next - 1;
    remember(.{ .level = .info, .scope = "stream", .message = "BBC ONE started", .truncated = false, .now_ms = 1, .thread_id = 1 });
    remember(.{ .level = .warn, .scope = "mux", .message = "lost RF lock", .truncated = false, .now_ms = 2, .thread_id = 1 });
    remember(.{ .level = .debug, .scope = "http", .message = "GET /healthz", .truncated = false, .now_ms = 3, .thread_id = 1 });

    const allocator = std.testing.allocator;
    const all = try recent(allocator, .{ .after = base });
    defer all.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), all.entries.len);
    try std.testing.expectEqualStrings("BBC ONE started", all.entries[0].message());
    try std.testing.expectEqual(base + 3, all.latest);
    try std.testing.expect(!all.missed);

    const warnings = try recent(allocator, .{ .after = base, .min_level = .warn });
    defer warnings.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), warnings.entries.len);
    try std.testing.expectEqualStrings("mux", warnings.entries[0].scope());

    const search = try recent(allocator, .{ .after = base, .contains = "bbc one" });
    defer search.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), search.entries.len);

    const newest = try recent(allocator, .{ .after = base, .limit = 1 });
    defer newest.deinit(allocator);
    try std.testing.expectEqualStrings("GET /healthz", newest.entries[0].message());
    try std.testing.expect(newest.missed);
}

test "UTC timestamps are RFC 3339 with milliseconds" {
    var buffer: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeUtcTimestamp(&writer, 1_795_893_721_123);
    try std.testing.expectEqualStrings("2026-11-28T19:22:01.123Z", writer.buffered());
}

test "JSON lines escape the message" {
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeJson(.{ .level = .warn, .scope = "http", .message = "say \"hi\"\nthen go", .truncated = false, .now_ms = 0, .thread_id = 7 }, &writer);
    try std.testing.expectEqualStrings("{\"time\":\"1970-01-01T00:00:00.000Z\",\"level\":\"warning\",\"scope\":\"http\",\"thread\":7,\"msg\":\"say \\\"hi\\\"\\nthen go\"}\n", writer.buffered());
}

test "journal lines carry the priority onto continuation lines" {
    var buffer: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeJournal(.{ .level = .err, .scope = "db", .message = "first\nsecond", .truncated = false, .now_ms = 0, .thread_id = 1 }, &writer);
    try std.testing.expectEqualStrings("<3>db: first\n<3>    second\n", writer.buffered());
}

test "glibc device numbers match systemd's JOURNAL_STREAM encoding" {
    try std.testing.expectEqual(@as(u64, 0x0803), makedev(8, 3));
    try std.testing.expectEqual(@as(u64, 25), makedev(0, 25));
    try std.testing.expect(!stderrIsJournal(null));
    try std.testing.expect(!stderrIsJournal("not-a-stream"));
}

test "human-readable sizes, durations and frequencies" {
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("512 B", try std.fmt.bufPrint(&buffer, "{f}", .{bytes(512)}));
    try std.testing.expectEqualStrings("1.5 MiB", try std.fmt.bufPrint(&buffer, "{f}", .{bytes(1536 * 1024)}));
    try std.testing.expectEqualStrings("850 ms", try std.fmt.bufPrint(&buffer, "{f}", .{duration(850)}));
    try std.testing.expectEqualStrings("12.3 s", try std.fmt.bufPrint(&buffer, "{f}", .{duration(12_340)}));
    try std.testing.expectEqualStrings("1h02m05s", try std.fmt.bufPrint(&buffer, "{f}", .{duration(3_725_000)}));
    try std.testing.expectEqualStrings("474.0 MHz", try std.fmt.bufPrint(&buffer, "{f}", .{mhz(474_000_000)}));
    try std.testing.expectEqualStrings("490.1 MHz", try std.fmt.bufPrint(&buffer, "{f}", .{mhz(490_166_000)}));
}
