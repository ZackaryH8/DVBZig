//! Recognising random-access points (key frames) in video packets.

const std = @import("std");
const psi = @import("../psi.zig");

pub const VideoCodec = enum { unknown, mpeg2, h264, hevc };

pub fn videoCodecFor(stream_type: u8) VideoCodec {
    return switch (stream_type) {
        0x01, 0x02 => .mpeg2,
        0x1b => .h264,
        0x24 => .hevc,
        else => .unknown,
    };
}

/// Whether a video packet begins a point a decoder can start from. DVB
/// (TS 101 154) requires the random_access_indicator on such packets, but not
/// every encoder sets it, so the start of the PES payload is also checked for
/// the parameter sets that precede a key frame: an MPEG-2 sequence header, an
/// H.264 SPS or IDR slice, or HEVC VPS/SPS/IRAP NAL units.
pub fn isRandomAccessPoint(packet: []const u8, codec: VideoCodec) bool {
    if (packet.len != psi.packet_size or packet[0] != 0x47 or packet[1] & 0x40 == 0) return false;
    const adaptation = (packet[3] >> 4) & 0x03;
    var offset: usize = 4;
    if (adaptation == 2 or adaptation == 3) {
        const length: usize = packet[4];
        if (length > 0 and 5 < packet.len and packet[5] & 0x40 != 0) return true;
        offset += 1 + length;
        if (adaptation == 2) return false;
    }
    if (offset + 9 > packet.len) return false;
    const payload = packet[offset..];
    // PES header: start code, stream id, length, flags, header length.
    if (payload[0] != 0 or payload[1] != 0 or payload[2] != 1) return false;
    const header_length: usize = payload[8];
    const es_start = 9 + header_length;
    if (es_start >= payload.len) return false;
    const es = payload[es_start..];
    var index: usize = 0;
    while (index + 3 < es.len) : (index += 1) {
        if (es[index] != 0 or es[index + 1] != 0 or es[index + 2] != 1) continue;
        const code = es[index + 3];
        switch (codec) {
            .mpeg2 => if (code == 0xb3) return true,
            .h264 => {
                const nal = code & 0x1f;
                if (nal == 7 or nal == 5) return true;
            },
            .hevc => {
                const nal = (code >> 1) & 0x3f;
                if (nal == 32 or nal == 33 or (nal >= 16 and nal <= 21)) return true;
            },
            .unknown => return false,
        }
    }
    return false;
}

test "key frames are recognised by the random-access flag or by their parameter sets" {
    var flagged: [psi.packet_size]u8 = @splat(0xff);
    flagged[0] = 0x47;
    flagged[1] = 0x41;
    flagged[2] = 0x01;
    flagged[3] = 0x30;
    flagged[4] = 1;
    flagged[5] = 0x40;
    try std.testing.expect(isRandomAccessPoint(&flagged, .h264));

    var sps: [psi.packet_size]u8 = @splat(0xff);
    sps[0] = 0x47;
    sps[1] = 0x41;
    sps[2] = 0x01;
    sps[3] = 0x10;
    const pes = [_]u8{ 0, 0, 1, 0xe0, 0, 0, 0x80, 0x00, 0x00, 0, 0, 0, 1, 0x67 };
    @memcpy(sps[4 .. 4 + pes.len], &pes);
    try std.testing.expect(isRandomAccessPoint(&sps, .h264));
    // A non-IDR slice (NAL type 1) is not a start point.
    sps[4 + pes.len - 1] = 0x41;
    try std.testing.expect(!isRandomAccessPoint(&sps, .h264));
    // Without PUSI there is no PES header to inspect.
    flagged[1] = 0x01;
    try std.testing.expect(!isRandomAccessPoint(&flagged, .h264));
}
