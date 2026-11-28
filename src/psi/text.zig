//! DVB text fields (EN 300 468 annex A) decoded to bounded UTF-8.

const std = @import("std");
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
        if (std.unicode.utf8ValidateSlice(source)) return copyUtf8(source, buffer);
    }
    return decodeIso6937Text(source, buffer) catch copyUtf8(source, buffer);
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
fn decodeIso6937Text(source: []const u8, destination: []u8) TextDecodeError![]const u8 {
    var input = source;
    if (input.len > 0 and input[0] == 0x15) { // UTF-8 selector
        // Declaring UTF-8 is not the same as sending it, so this is checked
        // rather than trusted.
        return copyUtf8(input[1..], destination);
    }
    // Other DVB character-table selectors need their own tables. Do not
    // incorrectly treat their selector byte as ISO-6937 text.
    if (input.len > 0 and input[0] < 0x20) return error.OutputTooSmall;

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
