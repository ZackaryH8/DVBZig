//! Tables from ISO/IEC 13818-2 Annex B, transcribed as printed. Codes for
//! signed values are listed without their trailing sign bit; the decoder reads
//! the sign separately.

const vlc = @import("vlc.zig");
const C8 = vlc.Code(u8);

pub const mba_escape: u8 = 34;
pub const mba_stuffing: u8 = 35;

/// Table B.1, macroblock_address_increment.
pub const MacroblockAddressIncrement = vlc.Table(u8, &[_]C8{
    .{ .code = "1", .value = 1 },
    .{ .code = "011", .value = 2 },
    .{ .code = "010", .value = 3 },
    .{ .code = "0011", .value = 4 },
    .{ .code = "0010", .value = 5 },
    .{ .code = "0001 1", .value = 6 },
    .{ .code = "0001 0", .value = 7 },
    .{ .code = "0000 111", .value = 8 },
    .{ .code = "0000 110", .value = 9 },
    .{ .code = "0000 1011", .value = 10 },
    .{ .code = "0000 1010", .value = 11 },
    .{ .code = "0000 1001", .value = 12 },
    .{ .code = "0000 1000", .value = 13 },
    .{ .code = "0000 0111", .value = 14 },
    .{ .code = "0000 0110", .value = 15 },
    .{ .code = "0000 0101 11", .value = 16 },
    .{ .code = "0000 0101 10", .value = 17 },
    .{ .code = "0000 0101 01", .value = 18 },
    .{ .code = "0000 0101 00", .value = 19 },
    .{ .code = "0000 0100 11", .value = 20 },
    .{ .code = "0000 0100 10", .value = 21 },
    .{ .code = "0000 0100 011", .value = 22 },
    .{ .code = "0000 0100 010", .value = 23 },
    .{ .code = "0000 0100 001", .value = 24 },
    .{ .code = "0000 0100 000", .value = 25 },
    .{ .code = "0000 0011 111", .value = 26 },
    .{ .code = "0000 0011 110", .value = 27 },
    .{ .code = "0000 0011 101", .value = 28 },
    .{ .code = "0000 0011 100", .value = 29 },
    .{ .code = "0000 0011 011", .value = 30 },
    .{ .code = "0000 0011 010", .value = 31 },
    .{ .code = "0000 0011 001", .value = 32 },
    .{ .code = "0000 0011 000", .value = 33 },
    .{ .code = "0000 0001 000", .value = mba_escape },
    .{ .code = "0000 0001 111", .value = mba_stuffing },
});

pub const mb_quant: u8 = 1;
pub const mb_forward: u8 = 2;
pub const mb_backward: u8 = 4;
pub const mb_pattern: u8 = 8;
pub const mb_intra: u8 = 16;

/// Table B.2, macroblock_type in I pictures.
pub const MacroblockTypeI = vlc.Table(u8, &[_]C8{
    .{ .code = "1", .value = mb_intra },
    .{ .code = "01", .value = mb_quant | mb_intra },
});

/// Table B.3, macroblock_type in P pictures.
pub const MacroblockTypeP = vlc.Table(u8, &[_]C8{
    .{ .code = "1", .value = mb_forward | mb_pattern },
    .{ .code = "01", .value = mb_pattern },
    .{ .code = "001", .value = mb_forward },
    .{ .code = "0001 1", .value = mb_intra },
    .{ .code = "0001 0", .value = mb_quant | mb_forward | mb_pattern },
    .{ .code = "0000 1", .value = mb_quant | mb_pattern },
    .{ .code = "0000 01", .value = mb_quant | mb_intra },
});

/// Table B.4, macroblock_type in B pictures.
pub const MacroblockTypeB = vlc.Table(u8, &[_]C8{
    .{ .code = "10", .value = mb_forward | mb_backward },
    .{ .code = "11", .value = mb_forward | mb_backward | mb_pattern },
    .{ .code = "010", .value = mb_backward },
    .{ .code = "011", .value = mb_backward | mb_pattern },
    .{ .code = "0010", .value = mb_forward },
    .{ .code = "0011", .value = mb_forward | mb_pattern },
    .{ .code = "0001 1", .value = mb_intra },
    .{ .code = "0001 0", .value = mb_quant | mb_forward | mb_backward | mb_pattern },
    .{ .code = "0000 11", .value = mb_quant | mb_forward | mb_pattern },
    .{ .code = "0000 10", .value = mb_quant | mb_backward | mb_pattern },
    .{ .code = "0000 01", .value = mb_quant | mb_intra },
});

/// Table B.9, coded_block_pattern (4:2:0).
pub const CodedBlockPattern = vlc.Table(u8, &[_]C8{
    .{ .code = "111", .value = 60 },
    .{ .code = "1101", .value = 4 },
    .{ .code = "1100", .value = 8 },
    .{ .code = "1011", .value = 16 },
    .{ .code = "1010", .value = 32 },
    .{ .code = "1001 1", .value = 12 },
    .{ .code = "1001 0", .value = 48 },
    .{ .code = "1000 1", .value = 20 },
    .{ .code = "1000 0", .value = 40 },
    .{ .code = "0111 1", .value = 28 },
    .{ .code = "0111 0", .value = 44 },
    .{ .code = "0110 1", .value = 52 },
    .{ .code = "0110 0", .value = 56 },
    .{ .code = "0101 1", .value = 1 },
    .{ .code = "0101 0", .value = 61 },
    .{ .code = "0100 1", .value = 2 },
    .{ .code = "0100 0", .value = 62 },
    .{ .code = "0011 11", .value = 24 },
    .{ .code = "0011 10", .value = 36 },
    .{ .code = "0011 01", .value = 3 },
    .{ .code = "0011 00", .value = 63 },
    .{ .code = "0010 111", .value = 5 },
    .{ .code = "0010 110", .value = 9 },
    .{ .code = "0010 101", .value = 17 },
    .{ .code = "0010 100", .value = 33 },
    .{ .code = "0010 011", .value = 6 },
    .{ .code = "0010 010", .value = 10 },
    .{ .code = "0010 001", .value = 18 },
    .{ .code = "0010 000", .value = 34 },
    .{ .code = "0001 1111", .value = 7 },
    .{ .code = "0001 1110", .value = 11 },
    .{ .code = "0001 1101", .value = 19 },
    .{ .code = "0001 1100", .value = 35 },
    .{ .code = "0001 1011", .value = 13 },
    .{ .code = "0001 1010", .value = 49 },
    .{ .code = "0001 1001", .value = 21 },
    .{ .code = "0001 1000", .value = 41 },
    .{ .code = "0001 0111", .value = 14 },
    .{ .code = "0001 0110", .value = 50 },
    .{ .code = "0001 0101", .value = 22 },
    .{ .code = "0001 0100", .value = 42 },
    .{ .code = "0001 0011", .value = 15 },
    .{ .code = "0001 0010", .value = 51 },
    .{ .code = "0001 0001", .value = 23 },
    .{ .code = "0001 0000", .value = 43 },
    .{ .code = "0000 1111", .value = 25 },
    .{ .code = "0000 1110", .value = 37 },
    .{ .code = "0000 1101", .value = 26 },
    .{ .code = "0000 1100", .value = 38 },
    .{ .code = "0000 1011", .value = 29 },
    .{ .code = "0000 1010", .value = 45 },
    .{ .code = "0000 1001", .value = 53 },
    .{ .code = "0000 1000", .value = 57 },
    .{ .code = "0000 0111", .value = 30 },
    .{ .code = "0000 0110", .value = 46 },
    .{ .code = "0000 0101", .value = 54 },
    .{ .code = "0000 0100", .value = 58 },
    .{ .code = "0000 0011 1", .value = 31 },
    .{ .code = "0000 0011 0", .value = 47 },
    .{ .code = "0000 0010 1", .value = 55 },
    .{ .code = "0000 0010 0", .value = 59 },
    .{ .code = "0000 0001 1", .value = 27 },
    .{ .code = "0000 0001 0", .value = 39 },
    .{ .code = "0000 0000 1", .value = 0 },
});

/// Table B.10, motion_code magnitude (the sign bit follows a non-zero code).
pub const MotionCode = vlc.Table(u8, &[_]C8{
    .{ .code = "1", .value = 0 },
    .{ .code = "01", .value = 1 },
    .{ .code = "001", .value = 2 },
    .{ .code = "0001", .value = 3 },
    .{ .code = "0000 11", .value = 4 },
    .{ .code = "0000 101", .value = 5 },
    .{ .code = "0000 100", .value = 6 },
    .{ .code = "0000 011", .value = 7 },
    .{ .code = "0000 0101 1", .value = 8 },
    .{ .code = "0000 0101 0", .value = 9 },
    .{ .code = "0000 0100 1", .value = 10 },
    .{ .code = "0000 0100 01", .value = 11 },
    .{ .code = "0000 0100 00", .value = 12 },
    .{ .code = "0000 0011 11", .value = 13 },
    .{ .code = "0000 0011 10", .value = 14 },
    .{ .code = "0000 0011 01", .value = 15 },
    .{ .code = "0000 0011 00", .value = 16 },
});

/// Table B.12, dct_dc_size_luminance.
pub const DcSizeLuma = vlc.Table(u8, &[_]C8{
    .{ .code = "100", .value = 0 },
    .{ .code = "00", .value = 1 },
    .{ .code = "01", .value = 2 },
    .{ .code = "101", .value = 3 },
    .{ .code = "110", .value = 4 },
    .{ .code = "1110", .value = 5 },
    .{ .code = "1111 0", .value = 6 },
    .{ .code = "1111 10", .value = 7 },
    .{ .code = "1111 110", .value = 8 },
    .{ .code = "1111 1110", .value = 9 },
    .{ .code = "1111 1111 0", .value = 10 },
    .{ .code = "1111 1111 1", .value = 11 },
});

/// Table B.13, dct_dc_size_chrominance.
pub const DcSizeChroma = vlc.Table(u8, &[_]C8{
    .{ .code = "00", .value = 0 },
    .{ .code = "01", .value = 1 },
    .{ .code = "10", .value = 2 },
    .{ .code = "110", .value = 3 },
    .{ .code = "1110", .value = 4 },
    .{ .code = "1111 0", .value = 5 },
    .{ .code = "1111 10", .value = 6 },
    .{ .code = "1111 110", .value = 7 },
    .{ .code = "1111 1110", .value = 8 },
    .{ .code = "1111 1111 0", .value = 9 },
    .{ .code = "1111 1111 10", .value = 10 },
    .{ .code = "1111 1111 11", .value = 11 },
});

pub const Coeff = struct { run: u8, level: u8 };
pub const coeff_eob: u8 = 0xfe;
pub const coeff_escape: u8 = 0xff;
const CC = vlc.Code(Coeff);

fn rl(comptime code: []const u8, comptime run: u8, comptime level: u8) CC {
    return .{ .code = code, .value = .{ .run = run, .level = level } };
}

/// Entries common to Tables B.14 and B.15 (everything from 13 bits up, plus
/// the mid-length codes the two tables share).
const shared_coefficients = [_]CC{
    rl("0000 0001 1100", 3, 3),
    rl("0000 0001 0010", 4, 3),
    rl("0000 0001 1110", 6, 2),
    rl("0000 0001 0101", 7, 2),
    rl("0000 0001 0001", 8, 2),
    rl("0000 0001 1111", 17, 1),
    rl("0000 0001 1010", 18, 1),
    rl("0000 0001 1001", 19, 1),
    rl("0000 0001 0111", 20, 1),
    rl("0000 0001 0110", 21, 1),
    rl("0000 0000 1011 0", 1, 6),
    rl("0000 0000 1010 1", 1, 7),
    rl("0000 0000 1010 0", 2, 5),
    rl("0000 0000 1001 1", 3, 4),
    rl("0000 0000 1001 0", 5, 3),
    rl("0000 0000 1000 1", 9, 2),
    rl("0000 0000 1000 0", 10, 2),
    rl("0000 0000 1111 1", 22, 1),
    rl("0000 0000 1111 0", 23, 1),
    rl("0000 0000 1110 1", 24, 1),
    rl("0000 0000 1110 0", 25, 1),
    rl("0000 0000 1101 1", 26, 1),
    rl("0000 0000 0111 11", 0, 16),
    rl("0000 0000 0111 10", 0, 17),
    rl("0000 0000 0111 01", 0, 18),
    rl("0000 0000 0111 00", 0, 19),
    rl("0000 0000 0110 11", 0, 20),
    rl("0000 0000 0110 10", 0, 21),
    rl("0000 0000 0110 01", 0, 22),
    rl("0000 0000 0110 00", 0, 23),
    rl("0000 0000 0101 11", 0, 24),
    rl("0000 0000 0101 10", 0, 25),
    rl("0000 0000 0101 01", 0, 26),
    rl("0000 0000 0101 00", 0, 27),
    rl("0000 0000 0100 11", 0, 28),
    rl("0000 0000 0100 10", 0, 29),
    rl("0000 0000 0100 01", 0, 30),
    rl("0000 0000 0100 00", 0, 31),
    rl("0000 0000 0011 000", 0, 32),
    rl("0000 0000 0010 111", 0, 33),
    rl("0000 0000 0010 110", 0, 34),
    rl("0000 0000 0010 101", 0, 35),
    rl("0000 0000 0010 100", 0, 36),
    rl("0000 0000 0010 011", 0, 37),
    rl("0000 0000 0010 010", 0, 38),
    rl("0000 0000 0010 001", 0, 39),
    rl("0000 0000 0010 000", 0, 40),
    rl("0000 0000 0011 111", 1, 8),
    rl("0000 0000 0011 110", 1, 9),
    rl("0000 0000 0011 101", 1, 10),
    rl("0000 0000 0011 100", 1, 11),
    rl("0000 0000 0011 011", 1, 12),
    rl("0000 0000 0011 010", 1, 13),
    rl("0000 0000 0011 001", 1, 14),
    rl("0000 0000 0001 0011", 1, 15),
    rl("0000 0000 0001 0010", 1, 16),
    rl("0000 0000 0001 0001", 1, 17),
    rl("0000 0000 0001 0000", 1, 18),
    rl("0000 0000 0001 0100", 6, 3),
    rl("0000 0000 0001 1010", 11, 2),
    rl("0000 0000 0001 1001", 12, 2),
    rl("0000 0000 0001 1000", 13, 2),
    rl("0000 0000 0001 0111", 14, 2),
    rl("0000 0000 0001 0110", 15, 2),
    rl("0000 0000 0001 0101", 16, 2),
    rl("0000 0000 0001 1111", 27, 1),
    rl("0000 0000 0001 1110", 28, 1),
    rl("0000 0000 0001 1101", 29, 1),
    rl("0000 0000 0001 1100", 30, 1),
    rl("0000 0000 0001 1011", 31, 1),
    rl("0000 01", coeff_escape, 0),
};

/// Table B.14, DCT coefficients table zero. The "1s" form for the first
/// coefficient of a non-intra block is handled by the decoder; this is the
/// table for every other position, where "10" is end of block.
pub const DctTableZero = vlc.Table(Coeff, &([_]CC{
    rl("10", coeff_eob, 0),
    rl("11", 0, 1),
    rl("011", 1, 1),
    rl("0100", 0, 2),
    rl("0101", 2, 1),
    rl("0010 1", 0, 3),
    rl("0011 1", 3, 1),
    rl("0011 0", 4, 1),
    rl("0001 10", 1, 2),
    rl("0001 11", 5, 1),
    rl("0001 01", 6, 1),
    rl("0001 00", 7, 1),
    rl("0000 110", 0, 4),
    rl("0000 100", 2, 2),
    rl("0000 111", 8, 1),
    rl("0000 101", 9, 1),
    rl("0010 0110", 0, 5),
    rl("0010 0001", 0, 6),
    rl("0010 0101", 1, 3),
    rl("0010 0100", 3, 2),
    rl("0010 0111", 10, 1),
    rl("0010 0011", 11, 1),
    rl("0010 0010", 12, 1),
    rl("0010 0000", 13, 1),
    rl("0000 0010 10", 0, 7),
    rl("0000 0011 00", 1, 4),
    rl("0000 0010 11", 2, 3),
    rl("0000 0011 11", 4, 2),
    rl("0000 0010 01", 5, 2),
    rl("0000 0011 10", 14, 1),
    rl("0000 0011 01", 15, 1),
    rl("0000 0010 00", 16, 1),
    rl("0000 0001 1101", 0, 8),
    rl("0000 0001 1000", 0, 9),
    rl("0000 0001 0011", 0, 10),
    rl("0000 0001 0000", 0, 11),
    rl("0000 0001 1011", 1, 5),
    rl("0000 0001 0100", 2, 4),
    rl("0000 0000 1101 0", 0, 12),
    rl("0000 0000 1100 1", 0, 13),
    rl("0000 0000 1100 0", 0, 14),
    rl("0000 0000 1011 1", 0, 15),
} ++ shared_coefficients));

/// Table B.15, DCT coefficients table one (intra blocks with intra_vlc_format).
pub const DctTableOne = vlc.Table(Coeff, &([_]CC{
    rl("0110", coeff_eob, 0),
    rl("10", 0, 1),
    rl("010", 1, 1),
    rl("110", 0, 2),
    rl("0010 1", 2, 1),
    rl("0111", 0, 3),
    rl("0011 1", 3, 1),
    rl("0001 10", 4, 1),
    rl("0011 0", 1, 2),
    rl("0001 11", 5, 1),
    rl("0000 110", 6, 1),
    rl("0000 100", 7, 1),
    rl("1110 0", 0, 4),
    rl("0000 111", 2, 2),
    rl("0000 101", 8, 1),
    rl("1111 000", 9, 1),
    rl("1110 1", 0, 5),
    rl("0001 01", 0, 6),
    rl("1111 001", 1, 3),
    rl("0010 0110", 3, 2),
    rl("1111 010", 10, 1),
    rl("0010 0001", 11, 1),
    rl("0010 0101", 12, 1),
    rl("0010 0100", 13, 1),
    rl("0001 00", 0, 7),
    rl("0010 0111", 1, 4),
    rl("1111 1100", 2, 3),
    rl("1111 1101", 4, 2),
    rl("0000 0010 0", 5, 2),
    rl("0000 0010 1", 14, 1),
    rl("0000 0011 1", 15, 1),
    rl("0000 0011 01", 16, 1),
    rl("1111 011", 0, 8),
    rl("1111 100", 0, 9),
    rl("0010 0011", 0, 10),
    rl("0010 0010", 0, 11),
    rl("0010 0000", 1, 5),
    rl("0000 0011 00", 2, 4),
    rl("1111 1010", 0, 12),
    rl("1111 1011", 0, 13),
    rl("1111 1110", 0, 14),
    rl("1111 1111", 0, 15),
} ++ shared_coefficients));

/// Scan position -> raster index (Figure 7-2, zigzag).
pub const zigzag = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10, 17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
};

/// Scan position -> raster index (Figure 7-3, alternate).
pub const alternate = [64]u8{
    0,  8,  16, 24, 1,  9,  2,  10, 17, 25, 32, 40, 48, 56, 57, 49,
    41, 33, 26, 18, 3,  11, 4,  12, 19, 27, 34, 42, 50, 58, 35, 43,
    51, 59, 20, 28, 5,  13, 6,  14, 21, 29, 36, 44, 52, 60, 37, 45,
    53, 61, 22, 30, 7,  15, 23, 31, 38, 46, 54, 62, 39, 47, 55, 63,
};

/// Default intra quantiser matrix in raster order (6.3.11).
pub const default_intra_matrix = [64]u8{
    8,  16, 19, 22, 26, 27, 29, 34,
    16, 16, 22, 24, 27, 29, 34, 37,
    19, 22, 26, 27, 29, 34, 34, 38,
    22, 22, 26, 27, 29, 34, 37, 40,
    22, 26, 27, 29, 32, 35, 40, 48,
    26, 27, 29, 32, 35, 40, 48, 58,
    26, 27, 29, 34, 38, 46, 56, 69,
    27, 29, 35, 38, 46, 56, 69, 83,
};

/// Table 7-6, quantiser_scale for q_scale_type 1.
pub const non_linear_quantiser_scale = [32]u8{
    0,  1,  2,  3,  4,  5,  6,  7,  8,  10, 12, 14, 16, 18, 20,  22,
    24, 28, 32, 36, 40, 44, 48, 52, 56, 64, 72, 80, 88, 96, 104, 112,
};
