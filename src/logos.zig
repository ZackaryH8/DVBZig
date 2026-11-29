const std = @import("std");

/// Channel logos.
///
/// Broadcast DVB-T carries no logos, so they come from two places under the
/// data directory, checked in this order:
///   1. `logos/<channel id>.<ext>`: one an operator uploaded for that service.
///   2. `picons/<name>.<ext>`: a folder of picon-style files the operator
///      fills, matched by the channel's published name and then its broadcast
///      name. Names are folded the way picon sets name their files: lowercase,
///      `&` as "and", `+` as "plus", everything else that is not a letter or a
///      digit dropped. "BBC TWO HD" finds `bbctwohd.png`.
///
/// Only PNG, JPEG and WebP are accepted. SVG is refused, because it can carry
/// script and the logo route is same-origin with the console.
pub const max_upload_bytes = 512 * 1024;

pub const uploads_dir = "logos";
pub const picons_dir = "picons";

pub const Format = enum {
    png,
    jpeg,
    webp,

    pub fn extension(self: Format) []const u8 {
        return switch (self) {
            .png => "png",
            .jpeg => "jpg",
            .webp => "webp",
        };
    }

    pub fn contentType(self: Format) []const u8 {
        return switch (self) {
            .png => "image/png",
            .jpeg => "image/jpeg",
            .webp => "image/webp",
        };
    }
};

const formats = [_]Format{ .png, .webp, .jpeg };

/// The image format `bytes` hold, judged by their signature rather than by
/// anything the uploader claims.
pub fn detect(bytes: []const u8) ?Format {
    if (std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) return .png;
    if (std.mem.startsWith(u8, bytes, "\xff\xd8\xff")) return .jpeg;
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) return .webp;
    return null;
}

pub const UploadError = error{ EmptyUpload, UploadTooLarge, UnsupportedImage };

/// Checks an upload before anything is written.
pub fn validate(bytes: []const u8) UploadError!Format {
    if (bytes.len == 0) return error.EmptyUpload;
    if (bytes.len > max_upload_bytes) return error.UploadTooLarge;
    return detect(bytes) orelse error.UnsupportedImage;
}

/// Channel ids are `service-<onid>-<tsid>-<sid>`. Anything else is refused
/// before it becomes part of a path.
pub fn validChannelId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id) |byte| switch (byte) {
        'a'...'z', '0'...'9', '-' => {},
        else => return false,
    };
    return true;
}

pub const max_name_len = 96;

/// Fold a channel name into its picon file stem. The result borrows `buffer`
/// and may be empty.
pub fn piconName(buffer: *[max_name_len]u8, name: []const u8) []const u8 {
    var len: usize = 0;
    for (name) |byte| {
        const piece: []const u8 = switch (byte) {
            'a'...'z', '0'...'9' => &.{byte},
            'A'...'Z' => &.{std.ascii.toLower(byte)},
            '&' => "and",
            '+' => "plus",
            else => "",
        };
        if (len + piece.len > buffer.len) break;
        @memcpy(buffer[len..][0..piece.len], piece);
        len += piece.len;
    }
    return buffer[0..len];
}

pub const Found = struct {
    path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    path_len: usize = 0,
    format: Format = .png,
    uploaded: bool = false,

    pub fn path(self: *const Found) []const u8 {
        return self.path_buffer[0..self.path_len];
    }
};

/// The logo file for a channel, if there is one. `names` are tried in order
/// against the picon folder once no upload exists.
pub fn locate(io: std.Io, data_dir: []const u8, channel_id: []const u8, names: []const []const u8) ?Found {
    var found: Found = .{};
    if (validChannelId(channel_id)) {
        for (formats) |format| {
            if (exists(io, &found, data_dir, uploads_dir, channel_id, format)) {
                found.uploaded = true;
                return found;
            }
        }
    }
    for (names) |name| {
        var name_buffer: [max_name_len]u8 = undefined;
        const stem = piconName(&name_buffer, name);
        if (stem.len == 0) continue;
        for (formats) |format| {
            if (exists(io, &found, data_dir, picons_dir, stem, format)) return found;
        }
    }
    return null;
}

fn exists(io: std.Io, found: *Found, data_dir: []const u8, folder: []const u8, stem: []const u8, format: Format) bool {
    const path = std.fmt.bufPrint(&found.path_buffer, "{s}/{s}/{s}.{s}", .{ data_dir, folder, stem, format.extension() }) catch return false;
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    if (stat.kind != .file and stat.kind != .sym_link) return false;
    found.path_len = path.len;
    found.format = format;
    return true;
}

pub const Logo = struct {
    bytes: []u8,
    format: Format,
};

/// Read the logo `locate` finds. The caller owns `bytes`.
pub fn read(io: std.Io, allocator: std.mem.Allocator, data_dir: []const u8, channel_id: []const u8, names: []const []const u8) !?Logo {
    const found = locate(io, data_dir, channel_id, names) orelse return null;
    // Picons are operator files of any size; refuse to serve anything far
    // past what an upload may be rather than reading it whole.
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, found.path(), allocator, .limited(4 * max_upload_bytes)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return .{ .bytes = bytes, .format = found.format };
}

/// Store an uploaded logo for a channel, replacing any earlier one. The file
/// is written beside its final name and renamed into place, so a reader never
/// sees half an image.
pub fn store(io: std.Io, data_dir: []const u8, channel_id: []const u8, bytes: []const u8) !Format {
    if (!validChannelId(channel_id)) return error.InvalidChannelId;
    const format = try validate(bytes);
    const cwd = std.Io.Dir.cwd();
    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = try std.fmt.bufPrint(&dir_buffer, "{s}/{s}", .{ data_dir, uploads_dir });
    try cwd.createDirPath(io, dir_path);
    var directory = try cwd.openDir(io, dir_path, .{});
    defer directory.close(io);

    var temp_buffer: [96]u8 = undefined;
    const temp_name = try std.fmt.bufPrint(&temp_buffer, ".{s}.upload", .{channel_id});
    var final_buffer: [96]u8 = undefined;
    const final_name = try std.fmt.bufPrint(&final_buffer, "{s}.{s}", .{ channel_id, format.extension() });
    try directory.writeFile(io, .{ .sub_path = temp_name, .data = bytes });
    errdefer directory.deleteFile(io, temp_name) catch {};
    try directory.rename(temp_name, directory, final_name, io);
    // An upload in another format would otherwise shadow this one.
    for (formats) |other| {
        if (other == format) continue;
        var other_buffer: [96]u8 = undefined;
        const other_name = try std.fmt.bufPrint(&other_buffer, "{s}.{s}", .{ channel_id, other.extension() });
        directory.deleteFile(io, other_name) catch {};
    }
    return format;
}

/// Remove a channel's uploaded logo. Picons are the operator's own files and
/// are never deleted. Returns whether there was an upload.
pub fn remove(io: std.Io, data_dir: []const u8, channel_id: []const u8) !bool {
    if (!validChannelId(channel_id)) return false;
    var removed = false;
    for (formats) |format| {
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}/{s}.{s}", .{ data_dir, uploads_dir, channel_id, format.extension() });
        std.Io.Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        removed = true;
    }
    return removed;
}

// ---- tests -----------------------------------------------------------------

const png_bytes = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR";
const jpeg_bytes = "\xff\xd8\xff\xe0\x00\x10JFIF";

test "picon names fold the way picon sets name their files" {
    var buffer: [max_name_len]u8 = undefined;
    try std.testing.expectEqualStrings("bbctwohd", piconName(&buffer, "BBC TWO HD"));
    try std.testing.expectEqualStrings("e4plus1", piconName(&buffer, "E4+1"));
    try std.testing.expectEqualStrings("bbconeykandli", piconName(&buffer, "BBC ONE Yk&Li"));
    try std.testing.expectEqualStrings("", piconName(&buffer, " -- "));
}

test "uploads are judged by their bytes" {
    try std.testing.expectEqual(Format.png, try validate(png_bytes));
    try std.testing.expectEqual(Format.jpeg, try validate(jpeg_bytes));
    try std.testing.expectEqual(Format.webp, try validate("RIFF\x10\x00\x00\x00WEBPVP8 "));
    try std.testing.expectError(error.UnsupportedImage, validate("<svg xmlns=\"http://www.w3.org/2000/svg\"/>"));
    try std.testing.expectError(error.EmptyUpload, validate(""));
    const big = try std.testing.allocator.alloc(u8, max_upload_bytes + 1);
    defer std.testing.allocator.free(big);
    @memcpy(big[0..png_bytes.len], png_bytes);
    try std.testing.expectError(error.UploadTooLarge, validate(big));
}

test "channel ids that could escape the logo folder are refused" {
    try std.testing.expect(validChannelId("service-9018-4175-4287"));
    try std.testing.expect(!validChannelId("../etc/passwd"));
    try std.testing.expect(!validChannelId("service/1"));
    try std.testing.expect(!validChannelId(""));
}

test "an upload beats a picon and removing it falls back to the picon" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const data_dir = path_buffer[0..try tmp.dir.realPath(std.testing.io, &path_buffer)];
    const io = std.testing.io;
    const id = "service-9018-4175-4287";
    const names = [_][]const u8{ "My Two", "BBC TWO" };

    try std.testing.expect(locate(io, data_dir, id, &names) == null);
    try tmp.dir.createDirPath(io, picons_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = picons_dir ++ "/bbctwo.png", .data = png_bytes });
    const picon = locate(io, data_dir, id, &names).?;
    try std.testing.expect(!picon.uploaded);

    try std.testing.expectEqual(Format.png, try store(io, data_dir, id, png_bytes));
    // A later upload in another format replaces the first rather than
    // sitting beside it.
    try std.testing.expectEqual(Format.jpeg, try store(io, data_dir, id, jpeg_bytes));
    const uploaded = locate(io, data_dir, id, &names).?;
    try std.testing.expect(uploaded.uploaded);
    try std.testing.expectEqual(Format.jpeg, uploaded.format);
    const logo = (try read(io, std.testing.allocator, data_dir, id, &names)).?;
    defer std.testing.allocator.free(logo.bytes);
    try std.testing.expectEqualStrings(jpeg_bytes, logo.bytes);

    try std.testing.expect(try remove(io, data_dir, id));
    try std.testing.expect(!try remove(io, data_dir, id));
    try std.testing.expect(!locate(io, data_dir, id, &names).?.uploaded);
    try std.testing.expectError(error.UnsupportedImage, store(io, data_dir, id, "GIF89a"));
}
