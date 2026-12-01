//! DVB text fields (EN 300 468 annex A) decoded to bounded UTF-8.

const std = @import("std");
const iso8859_tables = @import("iso8859_tables.zig");
const uk_huffman = @import("uk_huffman.zig");

/// DVB text commonly uses ISO-6937/ASCII, with 0x15 selecting UTF-8. UK
/// Freeview EIT can instead start with 0x1f and a BBC/DTG Huffman-table
/// selector, which is decoded before text reaches these bounded fields.
pub const Text = struct {
    bytes: [128]u8 = @splat(0),
    len: u8 = 0,

    pub fn slice(self: *const Text) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn setDvb(self: *Text, value: []const u8) void {
        var decoded: [128]u8 = undefined;
        const text = decodeDvbText(value, &decoded);
        self.len = @intCast(copyUtf8(text, &self.bytes).len);
        // A name is one line wherever it is published (an M3U entry, say).
        std.mem.replaceScalar(u8, self.bytes[0..self.len], '\n', ' ');
    }
};

/// Decode standard DVB's default ISO/IEC 6937 character table after any UK
/// Huffman decompression. This is used by ITV's ordinary DVB-SI EIT text as
/// well as other non-compressed UK services.
///
/// Whatever happens here, the result is well-formed UTF-8: it is written to the
/// database and published as XMLTV and JSON, and a single stray byte makes a
/// whole document unreadable. A descriptor that cannot be decoded gives up its
/// text rather than the event around it.
pub fn decodeDvbText(value: []const u8, buffer: []u8) []const u8 {
    var huffman: [768]u8 = undefined;
    var source = value;
    if (value.len > 0 and value[0] == 0x1f) {
        // A compressed run that will not decode is a bitstream, not text.
        // Salvaging characters out of it would publish noise.
        source = uk_huffman.decode(value, &huffman) catch return buffer[0..0];
        // UK broadcasters escape non-ASCII characters into the compressed
        // stream as their UTF-8 bytes, so anything that decodes as UTF-8 is
        // already finished text. Putting it through the table below would read
        // the lead byte of "Pokémon" as a circumflex and mangle the word.
        if (std.unicode.utf8ValidateSlice(source)) return decodeUtf8Text(source, buffer);
    }
    if (source.len > 0 and source[0] < 0x20) return decodeSelectedText(source, buffer);
    return decodeIso6937Text(source, buffer) catch copyUtf8(source, buffer);
}

/// Text that begins with a character table selector (EN 300 468 A.2).
fn decodeSelectedText(source: []const u8, buffer: []u8) []const u8 {
    switch (source[0]) {
        // Table A.3: 0x01-0x0b are ISO/IEC 8859-5 to 8859-15.
        0x01...0x07, 0x09...0x0b => |selector| return decodeIso8859Text(selector + 4, source[1..], buffer),
        // Table A.4: the next two bytes name the ISO/IEC 8859 part.
        0x10 => {
            if (source.len < 3) return buffer[0..0];
            if (source[1] == 0) if (iso8859_tables.table(source[2]) != null) return decodeIso8859Text(source[2], source[3..], buffer);
            return salvageAscii(source[3..], buffer);
        },
        0x11 => return decodeUcs2Text(source[1..], buffer),
        // Declaring UTF-8 is not the same as sending it; this checks.
        0x15 => return decodeUtf8Text(source[1..], buffer),
        // Korean, Chinese and reserved tables. Losing the name of a service
        // would lose the service, so keep whatever is plain ASCII.
        else => return salvageAscii(source[1..], buffer),
    }
}

/// EN 300 468 A.1: of the control codes, only the line break has a meaning
/// in stored text. Emphasis marks and the rest are dropped.
fn controlCode(code: u8) ?u21 {
    return if (code == 0x8a) '\n' else null;
}

fn decodeIso8859Text(part: u8, source: []const u8, buffer: []u8) []const u8 {
    const table = iso8859_tables.table(part) orelse return salvageAscii(source, buffer);
    var length: usize = 0;
    for (source) |byte| {
        const codepoint: ?u21 = switch (byte) {
            0x80...0x9f => controlCode(byte),
            0xa0...0xff => if (table[byte - 0xa0] == 0) null else table[byte - 0xa0],
            else => byte,
        };
        appendCodepoint(buffer, &length, codepoint orelse continue) catch break;
    }
    return buffer[0..length];
}

/// ISO/IEC 10646 BMP: two bytes a character, most significant first.
fn decodeUcs2Text(source: []const u8, buffer: []u8) []const u8 {
    var length: usize = 0;
    var index: usize = 0;
    while (index + 2 <= source.len) : (index += 2) {
        const codepoint = textCodepoint(std.mem.readInt(u16, source[index..][0..2], .big)) orelse continue;
        // Surrogates are not characters of the BMP.
        if (codepoint >= 0xd800 and codepoint <= 0xdfff) continue;
        appendCodepoint(buffer, &length, codepoint) catch break;
    }
    return buffer[0..length];
}

/// Tables A.1 and A.2: in Unicode text the control codes are U+0080-U+009F,
/// or U+E080-U+E09F from a two-byte table.
fn textCodepoint(codepoint: u21) ?u21 {
    return switch (codepoint) {
        0x80...0x9f => controlCode(@intCast(codepoint)),
        0xe080...0xe09f => controlCode(@intCast(codepoint - 0xe000)),
        else => codepoint,
    };
}

fn decodeUtf8Text(source: []const u8, buffer: []u8) []const u8 {
    var length: usize = 0;
    var index: usize = 0;
    while (index < source.len) {
        // Anything malformed costs one byte, so good text after it survives.
        const size = std.unicode.utf8ByteSequenceLength(source[index]) catch 0;
        const decoded: ?u21 = if (size == 0 or index + size > source.len) null else std.unicode.utf8Decode(source[index..][0..size]) catch null;
        const codepoint = decoded orelse {
            index += 1;
            continue;
        };
        index += size;
        appendCodepoint(buffer, &length, textCodepoint(codepoint) orelse continue) catch break;
    }
    return buffer[0..length];
}

fn salvageAscii(source: []const u8, buffer: []u8) []const u8 {
    var length: usize = 0;
    for (source) |byte| {
        if (byte < 0x20 or byte > 0x7e) continue;
        if (length == buffer.len) break;
        buffer[length] = byte;
        length += 1;
    }
    return buffer[0..length];
}

/// Copy text into a bounded output, keeping only well-formed UTF-8 and stopping
/// on the last character that fits whole. Used both to enforce that guarantee
/// on text this module did not construct itself, and to fill the fixed-size
/// fields below without splitting a multi-byte character across the end.
fn copyUtf8(source: []const u8, destination: []u8) []const u8 {
    var output_length: usize = 0;
    var index: usize = 0;
    while (index < source.len) {
        const length = std.unicode.utf8ByteSequenceLength(source[index]) catch {
            index += 1;
            continue;
        };
        // A corrupt lead byte can claim more bytes than remain. Skip just that
        // byte: abandoning the rest would discard good text after it.
        if (index + length > source.len) {
            index += 1;
            continue;
        }
        const sequence = source[index..][0..length];
        _ = std.unicode.utf8Decode(sequence) catch {
            index += 1;
            continue;
        };
        index += length;
        if (output_length + length > destination.len) break;
        @memcpy(destination[output_length..][0..length], sequence);
        output_length += length;
    }
    return destination[0..output_length];
}

/// Append to a fixed-size field, separating it from anything already there.
/// Shared by the event fields, which are assembled from several descriptors.
pub fn appendBounded(bytes: []u8, length: u16, text: []const u8) u16 {
    const used: usize = length;
    const separator: usize = if (used > 0) 1 else 0;
    if (used + separator >= bytes.len) return length;
    const copied = copyUtf8(text, bytes[used + separator ..]);
    if (copied.len == 0) return length;
    if (separator == 1) bytes[used] = ' ';
    return @intCast(used + separator + copied.len);
}

const TextDecodeError = error{OutputTooSmall};

/// ETSI EN 300 468 defaults unmarked DVB text to ISO/IEC 6937. Its diacritics
/// are non-spacing bytes transmitted before the letter they modify, so they
/// must be rearranged while producing Unicode. Emitting the Unicode combining
/// forms is lossless and avoids a large, incomplete pre-composed lookup table.
fn decodeIso6937Text(input: []const u8, destination: []u8) TextDecodeError![]const u8 {
    var output_length: usize = 0;
    var index: usize = 0;
    while (index < input.len) {
        const byte = input[index];
        index += 1;
        if (iso6937CombiningMark(byte)) |mark| {
            if (index == input.len) return error.OutputTooSmall;
            const base = input[index];
            index += 1;
            try appendIso6937Byte(destination, &output_length, base);
            try appendCodepoint(destination, &output_length, mark);
        } else {
            try appendIso6937Byte(destination, &output_length, byte);
        }
    }
    return destination[0..output_length];
}

fn iso6937CombiningMark(byte: u8) ?u21 {
    return switch (byte) {
        0xc1 => 0x0300, // grave
        0xc2 => 0x0301, // acute
        0xc3 => 0x0302, // circumflex
        0xc4 => 0x0303, // tilde
        0xc5 => 0x0304, // macron
        0xc6 => 0x0306, // breve
        0xc7 => 0x0307, // dot above
        0xc8 => 0x0308, // diaeresis
        0xca => 0x030a, // ring above
        0xcb => 0x0327, // cedilla
        0xcd => 0x030b, // double acute
        0xce => 0x0328, // ogonek
        0xcf => 0x030c, // caron
        else => null,
    };
}

fn appendIso6937Byte(destination: []u8, output_length: *usize, byte: u8) TextDecodeError!void {
    if (byte < 0x80) return appendCodepoint(destination, output_length, byte);
    const codepoint: ?u21 = switch (byte) {
        0x80...0x9f => controlCode(byte),
        0xa0...0xa3 => byte,
        0xa4 => 0x20ac, // DVB's ISO-6937 table assigns the euro sign here.
        0xa5 => 0x00a5,
        0xa6 => 0x0023,
        0xa7 => 0x00a7,
        0xa8 => 0x00a4,
        0xa9 => 0x2018,
        0xaa => 0x201c,
        0xab => 0x00ab,
        0xac...0xaf => @as(u21, 0x2190) + @as(u21, byte - 0xac),
        0xb0...0xb3 => byte,
        0xb4 => 0x00d7,
        0xb5...0xb7 => byte,
        0xb8 => 0x00f7,
        0xb9 => 0x2019,
        0xba => 0x201d,
        0xbb...0xbf => byte,
        0xd0 => 0x2014,
        0xd1 => 0x00b9,
        0xd2 => 0x00ae,
        0xd3 => 0x00a9,
        0xd4 => 0x2122,
        0xd5 => 0x266a,
        0xd6 => 0x00ac,
        0xd7 => 0x00a6,
        0xdc => 0x215b,
        0xdd => 0x215c,
        0xde => 0x215d,
        0xdf => 0x215e,
        0xe0 => 0x2126,
        0xe1 => 0x00c6,
        0xe2 => 0x00d0,
        0xe3 => 0x00aa,
        0xe4 => 0x0126,
        0xe6 => 0x0132,
        0xe7 => 0x013f,
        0xe8 => 0x0141,
        0xe9 => 0x00d8,
        0xea => 0x0152,
        0xeb => 0x00ba,
        0xec => 0x00de,
        0xed => 0x0166,
        0xee => 0x014a,
        0xef => 0x0149,
        0xf0 => 0x0138,
        0xf1 => 0x00e6,
        0xf2 => 0x0111,
        0xf3 => 0x00f0,
        0xf4 => 0x0127,
        0xf5 => 0x0131,
        0xf6 => 0x0133,
        0xf7 => 0x0140,
        0xf8 => 0x0142,
        0xf9 => 0x00f8,
        0xfa => 0x0153,
        0xfb => 0x00df,
        0xfc => 0x00fe,
        0xfd => 0x0167,
        0xfe => 0x014b,
        0xff => 0x00ad,
        else => null, // undefined ISO-6937 code positions
    };
    if (codepoint) |value| try appendCodepoint(destination, output_length, value);
}

fn appendCodepoint(destination: []u8, output_length: *usize, codepoint: u21) TextDecodeError!void {
    const encoded = std.unicode.utf8Encode(codepoint, destination[output_length.*..]) catch return error.OutputTooSmall;
    output_length.* += encoded;
}

// ---- tests ----

fn expectDecoded(expected: []const u8, source: []const u8) !void {
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings(expected, decodeDvbText(source, &buffer));
}

test "EN 300 468 A.2: character table selectors" {
    try expectDecoded("Привет", "\x01\xbf\xe0\xd8\xd2\xd5\xe2"); // 8859-5
    try expectDecoded("Γειά", "\x03\xc3\xe5\xe9\xdc"); // 8859-7
    try expectDecoded("Café ş", "\x05Caf\xe9 \xfe"); // 8859-9
    try expectDecoded("Tŷ", "\x0aT\xfe"); // 8859-14, Welsh
    try expectDecoded("€", "\x0b\xa4"); // 8859-15
    try expectDecoded("Café", "\x10\x00\x01Caf\xe9"); // table A.4
    try expectDecoded("ł", "\x10\x00\x02\xb3");
    try expectDecoded("Café €", "\x11\x00C\x00a\x00f\x00\xe9\x00 \x20\xac"); // UCS-2
    try expectDecoded("Café", "\x15Caf\xc3\xa9");
    // Undefined in 8859-7, reserved or unsupported: never noise.
    try expectDecoded("AB", "\x03A\xffB");
    try expectDecoded("ABC", "\x08ABC");
    try expectDecoded("KBS", "\x12KBS\xb0\xa1");
    try expectDecoded("ABC", "\x10\x00\x0cABC");
    try expectDecoded("", "\x10\x00");
    try expectDecoded("", "\x11\x00");
    try expectDecoded("A", "\x11\xd8\x00\x00A");
}

test "EN 300 468 A.1: a line break is kept, other control codes are not" {
    try expectDecoded("A\nB", "A\x8aB");
    try expectDecoded("AB", "\x86A\x87B");
    try expectDecoded("A\nB", "\x05A\x8aB");
    try expectDecoded("A\nB", "\x15A\xc2\x8aB");
    try expectDecoded("A\nB", "\x15A\xee\x82\x8aB");
    try expectDecoded("A\nB", "\x11\x00A\xe0\x8a\x00B");
    var name = Text{};
    name.setDvb("A\x8aB");
    try std.testing.expectEqualStrings("A B", name.slice());
}
