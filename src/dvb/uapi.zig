//! Constants and structures from the Linux DVB UAPI (`linux/dvb/frontend.h`
//! and `linux/dvb/dmx.h`). Names follow the kernel headers.

const std = @import("std");

pub const max_delivery_systems = 8;
pub const dtv_property_size = 76;
pub const dtv_enum_delsys: u32 = 44;
pub const dtv_api_version: u32 = 35;
pub const dtv_stat_signal_strength: u32 = 62;
pub const dtv_stat_cnr: u32 = 63;
pub const dtv_stat_pre_error_bit_count: u32 = 64;
pub const dtv_stat_pre_total_bit_count: u32 = 65;
pub const dtv_stat_post_error_bit_count: u32 = 66;
pub const dtv_stat_post_total_bit_count: u32 = 67;
pub const dtv_stat_error_block_count: u32 = 68;
pub const dtv_clear: u32 = 2;
pub const dtv_frequency: u32 = 3;
pub const dtv_modulation: u32 = 4;
pub const dtv_bandwidth_hz: u32 = 5;
pub const dtv_inversion: u32 = 6;
pub const dtv_delivery_system: u32 = 17;
pub const dtv_code_rate_hp: u32 = 36;
pub const dtv_code_rate_lp: u32 = 37;
pub const dtv_guard_interval: u32 = 38;
pub const dtv_transmission_mode: u32 = 39;
pub const dtv_hierarchy: u32 = 40;
pub const dtv_stream_id: u32 = 42;
pub const dtv_tune: u32 = 1;
pub const sys_dvbt: u8 = 3;
pub const sys_dvbt2: u8 = 16;
pub const fe_has_lock: u32 = 0x10;
pub const inversion_auto: u32 = 2;
pub const fec_none: u32 = 0;
pub const fec_auto: u32 = 9;
pub const qam_auto: u32 = 6;
pub const transmission_mode_auto: u32 = 2;
pub const guard_interval_auto: u32 = 4;
const fec_2_3: u32 = 2;
const fec_3_4: u32 = 3;
const qpsk: u32 = 0;
const qam_64: u32 = 3;
const qam_256: u32 = 5;
const transmission_mode_8k: u32 = 1;
const transmission_mode_32k: u32 = 6;
const guard_interval_1_32: u32 = 0;
const guard_interval_1_128: u32 = 5;
pub const hierarchy_none: u32 = 0;

pub const FrontendInfo = extern struct {
    name: [128]u8,
    legacy_type: u32,
    frequency_min_hz: u32,
    frequency_max_hz: u32,
    frequency_step_hz: u32,
    frequency_tolerance: u32,
    symbol_rate_min: u32,
    symbol_rate_max: u32,
    symbol_rate_tolerance: u32,
    notifier_delay: u32,
    caps: u32,
};

pub const DtvProperties = extern struct {
    num: u32,
    props: *[dtv_property_size]u8,
};

// Linux UAPI: _IOR('o', request, type). `dtv_properties` contains a pointer,
// so calculate its request number from the target ABI instead of assuming
// 64-bit Linux.
fn readIoctl(comptime request: u8, comptime T: type) u32 {
    return 0x80000000 | (@as(u32, @intCast(@sizeOf(T))) << 16) | (@as(u32, 'o') << 8) | request;
}

fn writeIoctl(comptime request: u8, comptime T: type) u32 {
    return 0x40000000 | (@as(u32, @intCast(@sizeOf(T))) << 16) | (@as(u32, 'o') << 8) | request;
}

pub const fe_get_info = readIoctl(61, FrontendInfo);
pub const fe_get_property = readIoctl(83, DtvProperties);
pub const fe_set_property = writeIoctl(82, DtvProperties);
pub const fe_read_status = readIoctl(69, u32);
pub const fe_read_ber = readIoctl(70, u32);
pub const fe_read_signal_strength = readIoctl(71, u16);
pub const fe_read_snr = readIoctl(72, u16);
pub const fe_read_uncorrected_blocks = readIoctl(73, u32);
pub const fe_scale_not_available: u8 = 0;
pub const fe_scale_decibel: u8 = 1;
pub const fe_scale_relative: u8 = 2;
pub const fe_scale_counter: u8 = 3;

pub const DmxPesFilterParams = extern struct {
    pid: u16,
    input: u32,
    output: u32,
    pes_type: u32,
    flags: u32,
};

pub const dmx_set_pes_filter = writeIoctl(44, DmxPesFilterParams);

// DMX_SET_BUFFER_SIZE is _IO('o', 45): the byte count is passed directly as
// the ioctl argument rather than through a pointed-to struct.
pub const dmx_set_buffer_size: u32 = (@as(u32, 'o') << 8) | 45;

pub const dmx_in_frontend: u32 = 0;
pub const dmx_out_ts_tap: u32 = 2;
pub const dmx_pes_other: u32 = 20;
pub const dmx_immediate_start: u32 = 4;

// Linux's DVB demux wildcard.  It is not accepted by every USB-driver stack,
// so MuxSource always probes it and falls back to per-PID taps on failure.
pub const dmx_pid_all: u16 = 0x2000;

test "frontend info matches the Linux DVB UAPI layout" {
    try std.testing.expectEqual(@as(usize, 168), @sizeOf(FrontendInfo));
}
