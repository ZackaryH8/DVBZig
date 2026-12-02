const std = @import("std");

const log = std.log.scoped(.config);
const cidr = @import("cidr.zig");

pub const version = "0.4.0";

pub const Settings = struct {
    /// Deployment-time seed for `app_settings.instance_name`, not a live
    /// setting. It is null when the environment does not name the instance, so
    /// a restart can never overwrite a name the operator chose in the UI.
    /// `db.seedInstanceName` decides whether it is applied.
    instance_name: ?[]u8,
    trusted_networks: []u8,
    /// Extra names the server answers to besides addresses and local names
    /// (see http/host_check.zig): `tv.example.com`, `.example.com` or `*`.
    allowed_hosts: []u8,
    http_port: u16,
    /// The address the HTTP listener binds, as the operator wrote it, and
    /// parsed with `http_port`. `0.0.0.0` (every IPv4 interface) by default.
    bind_host: []u8,
    bind_address: std.Io.net.IpAddress,
    data_dir: []u8,
    /// Port of the built-in HTTPS listener, or 0 when it is turned off.
    /// Browsers give their HD video decoder only to secure pages, so the TV
    /// app needs HTTPS to play HD channels.
    https_port: u16,
    /// An operator-supplied certificate chain and key (PEM). When unset,
    /// DVBZig makes and renews its own (see tls.zig).
    tls_cert: ?[]u8,
    tls_key: ?[]u8,
    /// Where the built web console lives (`index.html`, `app.js`, `app.css`
    /// and `tv/`). A source checkout's `web/dist` is still tried after it.
    web_dir: []u8,
    /// Set only when DVBZig itself is reached through HTTPS. Forwarded headers
    /// are deliberately not trusted unless a future proxy allow-list is added.
    cookie_secure: bool,
    /// Seconds an on-demand multiplex stays tuned after its last viewer
    /// leaves, so a client reopening a channel does not wait for a retune.
    tuner_linger_seconds: u32 = default_tuner_linger_seconds,
    /// Seconds of recent multiplex each tuned hub keeps, and so roughly how
    /// much video a new viewer is started with. More gets Plex players that
    /// wait for several segments (the Nvidia Shield) going sooner; less
    /// starts closer to live, which suits Plex Web's DASH player.
    fast_start_seconds: u32 = default_fast_start_seconds,
    /// How this copy was installed, so the console can say how to update it.
    install: Install = .other,

    pub fn deinit(self: Settings, allocator: std.mem.Allocator) void {
        if (self.instance_name) |value| allocator.free(value);
        allocator.free(self.trusted_networks);
        allocator.free(self.allowed_hosts);
        allocator.free(self.bind_host);
        allocator.free(self.data_dir);
        if (self.tls_cert) |value| allocator.free(value);
        if (self.tls_key) |value| allocator.free(value);
        allocator.free(self.web_dir);
    }
};

/// A container cannot replace its own image, and a source install is
/// rebuilt; the console shows the steps that fit.
pub const Install = enum {
    docker,
    systemd,
    other,

    pub fn name(self: Install) []const u8 {
        return @tagName(self);
    }
};

/// `DVBZIG_INSTALL` wins (the image sets it); otherwise Docker's marker file,
/// then the variable systemd gives every service it starts.
pub fn detectInstall(environment: *const std.process.Environ.Map, dockerenv_exists: bool) Install {
    if (nonEmpty(environment.get("DVBZIG_INSTALL"))) |value| {
        if (std.meta.stringToEnum(Install, value)) |install| return install;
    }
    if (dockerenv_exists) return .docker;
    if (nonEmpty(environment.get("INVOCATION_ID")) != null) return .systemd;
    return .other;
}

fn dockerenvExists() bool {
    return std.os.linux.errno(std.os.linux.faccessat(std.os.linux.AT.FDCWD, "/.dockerenv", std.os.linux.F_OK, 0)) == .SUCCESS;
}

/// Every private and loopback range. "Local-only" means not reachable from the
/// internet, and a home LAN is any of these: 192.168/16 alone refused a Plex
/// server in a Docker bridge network (172.17/16) or on a 10.x LAN with a bare
/// 403. Operators who want a narrower boundary set DVBZIG_TRUSTED_NETWORKS.
pub const default_trusted_networks = "127.0.0.0/8,::1/128,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,169.254.0.0/16,fc00::/7,fe80::/10";
pub const default_tuner_linger_seconds: u32 = 30;
pub const default_fast_start_seconds: u32 = 5;
/// A viewer's queue holds about this much of a UK HD service, so a longer
/// history could not be delivered as a backlog anyway.
pub const max_fast_start_seconds: u32 = 5;

/// The initial deployment is deliberately local-first. HDHomeRun endpoints will
/// only be exposed to these CIDRs; the authenticated UI has a separate policy.
pub const default_data_dir = "/var/lib/dvbzig";
pub const default_web_dir = "/usr/share/dvbzig/web";
pub const default_http_port: u16 = 6565;
pub const default_https_port: u16 = 6443;

pub fn load(allocator: std.mem.Allocator, environment: *const std.process.Environ.Map) !Settings {
    const http_port = readPort(environment, "DVBZIG_HTTP_PORT", default_http_port) catch |err| {
        log.err("DVBZIG_HTTP_PORT must be a port number between 1 and 65535, not \"{s}\"", .{environment.get("DVBZIG_HTTP_PORT") orelse ""});
        return err;
    };
    const https_port: u16 = if (nonEmpty(environment.get("DVBZIG_HTTPS_PORT"))) |text|
        std.fmt.parseInt(u16, text, 10) catch {
            log.err("DVBZIG_HTTPS_PORT must be a port number between 1 and 65535, or 0 to turn HTTPS off, not \"{s}\"", .{text});
            return error.InvalidHttpPort;
        }
    else
        default_https_port;
    if (https_port != 0 and https_port == http_port) {
        log.err("DVBZIG_HTTPS_PORT and DVBZIG_HTTP_PORT must be different ports (both are {d})", .{http_port});
        return error.InvalidHttpPort;
    }
    const bind_text = nonEmpty(environment.get("DVBZIG_BIND_ADDRESS")) orelse "0.0.0.0";
    const bind_address = std.Io.net.IpAddress.parse(bind_text, http_port) catch {
        log.err("DVBZIG_BIND_ADDRESS must be an IP address such as 0.0.0.0, 192.168.1.20 or ::, not \"{s}\"", .{bind_text});
        return error.InvalidBindAddress;
    };
    const trusted_text = nonEmpty(environment.get("DVBZIG_TRUSTED_NETWORKS")) orelse default_trusted_networks;
    // A typo here would otherwise refuse Plex with a bare 403 and nothing in
    // the log to say why, so it stops startup and names the entry instead.
    if (cidr.firstInvalid(trusted_text)) |entry| {
        log.err("DVBZIG_TRUSTED_NETWORKS entry \"{s}\" is not a network in CIDR form such as 192.168.1.0/24 or 10.0.0.5/32", .{entry});
        return error.InvalidTrustedNetworks;
    }
    const cookie_secure = readBool(environment, "DVBZIG_COOKIE_SECURE", false) catch |err| {
        log.err("DVBZIG_COOKIE_SECURE must be 1 or 0 (or true/false, yes/no, on/off), not \"{s}\"", .{environment.get("DVBZIG_COOKIE_SECURE") orelse ""});
        return err;
    };
    const tuner_linger_seconds = readSeconds(environment, "DVBZIG_TUNER_LINGER_SECONDS", default_tuner_linger_seconds, 3600) catch |err| {
        log.err("DVBZIG_TUNER_LINGER_SECONDS must be a whole number of seconds between 0 and 3600", .{});
        return err;
    };

    const fast_start_seconds = readSeconds(environment, "DVBZIG_FAST_START_SECONDS", default_fast_start_seconds, max_fast_start_seconds) catch 0;
    // Zero would also disable silent-audio detection, which needs history,
    // and bring back Plex's 7-second probe, so it is refused.
    if (fast_start_seconds == 0) {
        log.err("DVBZIG_FAST_START_SECONDS must be a whole number of seconds between 1 and {d}", .{max_fast_start_seconds});
        return error.InvalidDuration;
    }

    const instance_name = try readEnvOptional(allocator, environment, "DVBZIG_INSTANCE_NAME");
    errdefer if (instance_name) |value| allocator.free(value);
    const trusted_networks = try allocator.dupe(u8, trusted_text);
    errdefer allocator.free(trusted_networks);
    const allowed_hosts = try allocator.dupe(u8, nonEmpty(environment.get("DVBZIG_ALLOWED_HOSTS")) orelse "");
    errdefer allocator.free(allowed_hosts);
    const bind_host = try allocator.dupe(u8, bind_text);
    errdefer allocator.free(bind_host);
    const data_dir = try readEnvOrDefault(allocator, environment, "DVBZIG_DATA_DIR", default_data_dir);
    errdefer allocator.free(data_dir);
    const web_dir = try readEnvOrDefault(allocator, environment, "DVBZIG_WEB_DIR", default_web_dir);
    errdefer allocator.free(web_dir);
    const tls_cert = try readEnvOptional(allocator, environment, "DVBZIG_TLS_CERT");
    errdefer if (tls_cert) |value| allocator.free(value);
    const tls_key = try readEnvOptional(allocator, environment, "DVBZIG_TLS_KEY");
    errdefer if (tls_key) |value| allocator.free(value);
    if ((tls_cert == null) != (tls_key == null)) {
        log.err("DVBZIG_TLS_CERT and DVBZIG_TLS_KEY must be set together (a certificate needs its key)", .{});
        return error.InvalidTlsFiles;
    }
    return .{
        .instance_name = instance_name,
        .trusted_networks = trusted_networks,
        .allowed_hosts = allowed_hosts,
        .http_port = http_port,
        .bind_host = bind_host,
        .bind_address = bind_address,
        .data_dir = data_dir,
        .https_port = https_port,
        .tls_cert = tls_cert,
        .tls_key = tls_key,
        .web_dir = web_dir,
        .cookie_secure = cookie_secure,
        .tuner_linger_seconds = tuner_linger_seconds,
        .fast_start_seconds = fast_start_seconds,
        .install = detectInstall(environment, dockerenvExists()),
    };
}

test "the install method comes from DVBZIG_INSTALL, then Docker's marker, then systemd" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try std.testing.expectEqual(Install.other, detectInstall(&environment, false));
    try std.testing.expectEqual(Install.docker, detectInstall(&environment, true));
    try environment.put("INVOCATION_ID", "5d1c0f");
    try std.testing.expectEqual(Install.systemd, detectInstall(&environment, false));
    try environment.put("DVBZIG_INSTALL", "docker");
    try std.testing.expectEqual(Install.docker, detectInstall(&environment, false));
    try environment.put("DVBZIG_INSTALL", "nonsense");
    try std.testing.expectEqual(Install.systemd, detectInstall(&environment, false));
}

/// Compose files turn an unset `${VAR}` into an empty string, so empty means
/// "not configured" for every variable rather than "configured as blank".
fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}

fn readEnvOrDefault(allocator: std.mem.Allocator, environment: *const std.process.Environ.Map, name: []const u8, fallback: []const u8) ![]u8 {
    return allocator.dupe(u8, nonEmpty(environment.get(name)) orelse fallback);
}

/// An absent variable stays absent rather than becoming a default value, so a
/// caller can tell "the operator asked for this" from "nothing was configured".
fn readEnvOptional(allocator: std.mem.Allocator, environment: *const std.process.Environ.Map, name: []const u8) !?[]u8 {
    const value = environment.get(name) orelse return null;
    if (value.len == 0) return null;
    return try allocator.dupe(u8, value);
}

/// A misconfigured port is refused rather than quietly replaced by the default:
/// serving on an unexpected port looks identical to the process being dead, and
/// the operator would have nothing to go on. `load` reports which value failed.
fn readPort(environment: *const std.process.Environ.Map, name: []const u8, fallback: u16) !u16 {
    const text = environment.get(name) orelse return fallback;
    if (text.len == 0) return fallback;
    const port = std.fmt.parseInt(u16, text, 10) catch return error.InvalidHttpPort;
    if (port == 0) return error.InvalidHttpPort;
    return port;
}

fn readBool(environment: *const std.process.Environ.Map, name: []const u8, fallback: bool) !bool {
    const text = nonEmpty(environment.get(name)) orelse return fallback;
    const truthy = [_][]const u8{ "1", "true", "yes", "on" };
    const falsy = [_][]const u8{ "0", "false", "no", "off" };
    for (truthy) |word| if (std.ascii.eqlIgnoreCase(text, word)) return true;
    for (falsy) |word| if (std.ascii.eqlIgnoreCase(text, word)) return false;
    return error.InvalidBoolean;
}

fn readSeconds(environment: *const std.process.Environ.Map, name: []const u8, fallback: u32, maximum: u32) !u32 {
    const text = environment.get(name) orelse return fallback;
    if (text.len == 0) return fallback;
    const value = std.fmt.parseInt(u32, text, 10) catch return error.InvalidDuration;
    if (value > maximum) return error.InvalidDuration;
    return value;
}

test "linger seconds are bounded and default when unset" {
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    try std.testing.expectEqual(default_tuner_linger_seconds, try readSeconds(&environment, "X", default_tuner_linger_seconds, 3600));
    try environment.put("X", "0");
    try std.testing.expectEqual(@as(u32, 0), try readSeconds(&environment, "X", 30, 3600));
    try environment.put("X", "4000");
    try std.testing.expectError(error.InvalidDuration, readSeconds(&environment, "X", 30, 3600));
}

test "an unset port falls back to the documented default" {
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    try std.testing.expectEqual(@as(u16, 6565), try readPort(&environment, "DVBZIG_HTTP_PORT", 6565));
}

test "a configured port is parsed rather than stored as text" {
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("DVBZIG_HTTP_PORT", "8080");
    try std.testing.expectEqual(@as(u16, 8080), try readPort(&environment, "DVBZIG_HTTP_PORT", 6565));
}

test "a malformed port stops startup instead of silently using the default" {
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("DVBZIG_HTTP_PORT", "not-a-port");
    try std.testing.expectError(error.InvalidHttpPort, readPort(&environment, "DVBZIG_HTTP_PORT", 6565));

    try environment.put("DVBZIG_HTTP_PORT", "0");
    try std.testing.expectError(error.InvalidHttpPort, readPort(&environment, "DVBZIG_HTTP_PORT", 6565));

    // Out of range for a TCP port; u16 parsing rejects it for us.
    try environment.put("DVBZIG_HTTP_PORT", "70000");
    try std.testing.expectError(error.InvalidHttpPort, readPort(&environment, "DVBZIG_HTTP_PORT", 6565));
}

test "an unnamed instance stays unnamed so the stored name survives a restart" {
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    try std.testing.expect(try readEnvOptional(std.testing.allocator, &environment, "DVBZIG_INSTANCE_NAME") == null);

    // An empty value is treated as unset rather than as a request for a blank name.
    try environment.put("DVBZIG_INSTANCE_NAME", "");
    try std.testing.expect(try readEnvOptional(std.testing.allocator, &environment, "DVBZIG_INSTANCE_NAME") == null);

    try environment.put("DVBZIG_INSTANCE_NAME", "Loft tuner");
    const name = try readEnvOptional(std.testing.allocator, &environment, "DVBZIG_INSTANCE_NAME");
    defer std.testing.allocator.free(name.?);
    try std.testing.expectEqualStrings("Loft tuner", name.?);
}

test "boolean settings accept the usual spellings and refuse anything else" {
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    try std.testing.expectEqual(false, try readBool(&environment, "X", false));
    try environment.put("X", "");
    try std.testing.expectEqual(false, try readBool(&environment, "X", false));
    try environment.put("X", "TRUE");
    try std.testing.expectEqual(true, try readBool(&environment, "X", false));
    try environment.put("X", "off");
    try std.testing.expectEqual(false, try readBool(&environment, "X", true));
    try environment.put("X", "enabled");
    try std.testing.expectError(error.InvalidBoolean, readBool(&environment, "X", false));
}

test "load applies defaults, honours overrides and refuses bad values" {
    const allocator = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(allocator);
    defer environment.deinit();

    const defaults = try load(allocator, &environment);
    defer defaults.deinit(allocator);
    try std.testing.expectEqual(default_http_port, defaults.http_port);
    try std.testing.expectEqualStrings("0.0.0.0", defaults.bind_host);
    try std.testing.expectEqualStrings(default_data_dir, defaults.data_dir);
    try std.testing.expectEqualStrings(default_web_dir, defaults.web_dir);
    try std.testing.expectEqualStrings(default_trusted_networks, defaults.trusted_networks);
    try std.testing.expectEqual(default_fast_start_seconds, defaults.fast_start_seconds);

    // Docker Compose passes an unset `${VAR}` through as an empty string.
    try environment.put("DVBZIG_TRUSTED_NETWORKS", "");
    try environment.put("DVBZIG_DATA_DIR", "");
    try environment.put("DVBZIG_HTTP_PORT", "1000");
    try environment.put("DVBZIG_BIND_ADDRESS", "192.168.1.20");
    try environment.put("DVBZIG_WEB_DIR", "/opt/dvbzig/web");
    try environment.put("DVBZIG_FAST_START_SECONDS", "2");
    const custom = try load(allocator, &environment);
    defer custom.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 1000), custom.http_port);
    try std.testing.expectEqual(@as(u16, 1000), custom.bind_address.getPort());
    try std.testing.expectEqualStrings(default_trusted_networks, custom.trusted_networks);
    try std.testing.expectEqualStrings(default_data_dir, custom.data_dir);
    try std.testing.expectEqualStrings("/opt/dvbzig/web", custom.web_dir);
    try std.testing.expectEqual(@as(u32, 2), custom.fast_start_seconds);
    // The refusal paths log an error, which fails a Zig test, so they are
    // covered through what `load` calls: cidr.firstInvalid and this parse.
    if (std.Io.net.IpAddress.parse("lan0", 1000)) |_| return error.TestUnexpectedResult else |_| {}
}
