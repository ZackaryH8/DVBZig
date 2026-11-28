const tables = @import("uk_huffman_tables.zig");

const start: u8 = 0;
const stop: u8 = 0;
const escape: u8 = 1;

pub const Error = error{ InvalidEncoding, OutputTooSmall };

/// Decode the BBC/DTG static Huffman text form used by UK Freeview EIT.
/// The wire form is `0x1f`, a selector (1 or 2), then an MSB-first bitstream.
pub fn decode(source: []const u8, destination: []u8) Error![]const u8 {
    if (source.len < 3 or source[0] != 0x1f) return error.InvalidEncoding;
    const codebook = switch (source[1]) {
        1 => Codebook{ .entries = &tables.entries_1, .indexes = &tables.indexes_1 },
        2 => Codebook{ .entries = &tables.entries_2, .indexes = &tables.indexes_2 },
        else => return error.InvalidEncoding,
    };

    var bit_offset: usize = 0;
    var previous: u8 = start;
    var output_length: usize = 0;
    const payload = source[2..];
    while (bit_offset < payload.len * 8) {
        var symbol: u8 = undefined;
        if (previous == escape) {
            if (bit_offset + 8 > payload.len * 8) return error.InvalidEncoding;
            symbol = readByte(payload, bit_offset);
            bit_offset += 8;
            // An escaped 0x00 terminates the string just as a coded stop
            // symbol does. Most sub-tables have no stop code of their own --
            // 59 of the 128 in table 1 and 81 in table 2 -- so an encoder
            // reaching the end after one of those characters has no other way
            // to say so. Treating it as an ordinary control byte instead lets
            // the decoder run on into the final byte's padding bits, which
            // decode to a few plausible-looking characters of nonsense.
            if (symbol == stop) return destination[0..output_length];
            if (symbol < 0x80) previous = symbol;
            // A high-bit literal represents part of UTF-8 or an extended DVB
            // character and leaves the decoder in literal mode.
            if (symbol < 0x20 and symbol != '\n') continue;
        } else {
            const match = codebook.match(previous, peek32(payload, bit_offset)) orelse return error.InvalidEncoding;
            if (bit_offset + match.bits > payload.len * 8) return error.InvalidEncoding;
            bit_offset += match.bits;
            symbol = match.output;
            previous = symbol;
        }
        if (symbol == stop) return destination[0..output_length];
        if (symbol == escape) continue;
        if (output_length == destination.len) return error.OutputTooSmall;
        destination[output_length] = symbol;
        output_length += 1;
    }
    return error.InvalidEncoding;
}

const Codebook = struct {
    entries: []const tables.Entry,
    indexes: []const u16,

    fn match(self: Codebook, previous: u8, value: u32) ?tables.Entry {
        const first: usize = self.indexes[previous];
        const end: usize = self.indexes[previous + 1];
        for (self.entries[first..end]) |entry| {
            const shift: u5 = @intCast(@as(u6, 32) - @as(u6, entry.bits));
            if ((value >> shift) == (entry.value >> shift)) return entry;
        }
        return null;
    }
};

fn readByte(source: []const u8, bit_offset: usize) u8 {
    const byte_offset = bit_offset / 8;
    const bit_in_byte: u3 = @intCast(bit_offset % 8);
    if (bit_in_byte == 0) return source[byte_offset];
    const high = source[byte_offset] << bit_in_byte;
    const remaining: u4 = 8 - @as(u4, bit_in_byte);
    const low = if (byte_offset + 1 < source.len) source[byte_offset + 1] >> @as(u3, @intCast(remaining)) else 0;
    return high | low;
}

fn peek32(source: []const u8, bit_offset: usize) u32 {
    var result: u32 = 0;
    var index: usize = 0;
    while (index < 32) : (index += 1) {
        result <<= 1;
        const source_bit = bit_offset + index;
        if (source_bit >= source.len * 8) continue;
        if (source[source_bit / 8] & (@as(u8, 0x80) >> @intCast(source_bit % 8)) != 0) result |= 1;
    }
    return result;
}

test "BBC/DTG selector one EIT text decodes" {
    var output: [16]u8 = undefined;
    const result = try decode(&.{ 0x1f, 0x01, 0x48, 0xd7, 0xdb, 0x00 }, &output);
    try @import("std").testing.expectEqualStrings("BBC One", result);
}

test "BBC/DTG selector two EIT text decodes" {
    var output: [16]u8 = undefined;
    const result = try decode(&.{ 0x1f, 0x02, 0xc7, 0x38, 0x17, 0xeb, 0xbf, 0x00 }, &output);
    try @import("std").testing.expectEqualStrings("BBC One", result);
}

test "an escaped stop byte ends the string" {
    // Captured off the air: '+' has no stop code, so the encoder escapes one.
    // Without that, the trailing padding bits decode to a stray "The".
    var output: [64]u8 = undefined;
    const result = try decode(&.{
        0x1f, 0x01, 0xbc, 0x7c, 0x75, 0xcf, 0x89, 0xc0, 0xa0, 0xa0, 0xa9, 0x00, 0x00,
    }, &output);
    try @import("std").testing.expectEqualStrings("Global Arabic +", result);
}

test "high-bit escape literals carry UTF-8 through the compressed stream" {
    var output: [64]u8 = undefined;
    const result = try decode(&.{
        0x1f, 0x01, 0xef, 0xef, 0xba, 0x33, 0x0e, 0xa5, 0xb7,
        0x1a, 0xb0, 0x33, 0xdf, 0x64, 0x5b, 0x23, 0xf3, 0x5f,
        0x8c,
    }, &output);
    try @import("std").testing.expectEqualStrings("Pokémon Horizons: The Series", result);
}
