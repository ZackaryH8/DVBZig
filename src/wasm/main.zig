//! WebAssembly entry points for the browser TV player.
//!
//! The host writes transport stream bytes into the buffer at `dz_input()` and
//! calls `dz_push(len)`. Decoding happens synchronously inside that call and
//! results come back through the imported `env.dz_*` functions; their pointers
//! are only valid until the import returns, so the host copies what it needs.

const std = @import("std");
const player = @import("player.zig");

extern "env" fn dz_video(y: [*]const u8, cb: [*]const u8, cr: [*]const u8, width: u32, height: u32, stride: u32, pts: f64, flags: u32, dar_num: u32, dar_den: u32, frame_ticks: f64) void;
extern "env" fn dz_audio(track: u32, pcm: [*]const f32, frames: u32, channels: u32, rate: u32, pts: f64, fade: u32) void;
extern "env" fn dz_program(video: u32, audio: u32, ad: u32, ad_complete_mix: u32, subtitles: u32) void;
extern "env" fn dz_h264(data: [*]const u8, len: u32, pts: f64, dts: f64, key: u32, profile: u32, constraints: u32, level: u32, width: u32, height: u32, interlaced: u32, sar_num: u32, sar_den: u32) void;
extern "env" fn dz_aac(track: u32, config: [*]const u8, config_len: u32, frame: [*]const u8, frame_len: u32, pts: f64, object_type: u32, sample_rate: u32, channels: u32, fade: u32) void;
extern "env" fn dz_ac3(track: u32, frame: [*]const u8, len: u32, pts: f64, enhanced: u32, sample_rate: u32, channels: u32, fade: u32) void;
extern "env" fn dz_subtitle(rgba: [*]const u8, x: u32, y: u32, width: u32, height: u32, display_width: u32, display_height: u32, pts: f64, timeout: u32) void;

const allocator = std.heap.wasm_allocator;
const input_capacity = 256 * 1024;

var input: [input_capacity]u8 = undefined;
var instance: ?*player.Player = null;
var dummy: u8 = 0;

/// Frame flags passed to `dz_video`.
const flag_progressive = 1;
const flag_top_field_first = 2;
const flag_repeat_first_field = 4;

fn onFrame(_: *anyopaque, f: *const player.mpeg2.Frame, seq: *const player.mpeg2.Sequence) void {
    var flags: u32 = 0;
    if (f.progressive_frame or seq.progressive_sequence) flags |= flag_progressive;
    if (f.top_field_first) flags |= flag_top_field_first;
    if (f.repeat_first_field) flags |= flag_repeat_first_field;
    const dar = seq.displayAspect();
    dz_video(f.y.ptr, f.cb.ptr, f.cr.ptr, seq.width, seq.height, seq.stride, f.pts, flags, dar[0], dar[1], seq.frameTicks());
}

fn onAudio(_: *anyopaque, track: player.Track, pcm: []const f32, frames: u32, channels: u32, rate: u32, pts: f64, fade: u8) void {
    dz_audio(@intFromEnum(track), pcm.ptr, frames, channels, rate, pts, fade);
}

fn onProgram(_: *anyopaque, p: *const player.ts.Program) void {
    dz_program(@intFromEnum(p.video), @intFromEnum(p.audio), @intFromEnum(p.ad), @intFromBool(p.ad_complete_mix), @intFromBool(p.subtitles));
}

fn onAc3(_: *anyopaque, track: player.Track, f: *const player.ac3.Frame, fade: u8) void {
    dz_ac3(@intFromEnum(track), f.data.ptr, @intCast(f.data.len), f.pts, @intFromBool(f.enhanced), f.sample_rate, f.channels, fade);
}

fn onSubtitle(_: *anyopaque, b: *const player.dvbsub.Bitmap) void {
    dz_subtitle(b.rgba.ptr, b.x, b.y, b.width, b.height, b.display_width, b.display_height, b.pts, b.timeout);
}

fn onH264(_: *anyopaque, u: *const player.h264.Unit) void {
    const s = u.sps;
    dz_h264(u.data.ptr, @intCast(u.data.len), u.pts, u.dts, @intFromBool(u.key), s.profile, s.constraints, s.level, s.width, s.height, @intFromBool(s.interlaced), s.sar_num, s.sar_den);
}

fn onAac(_: *anyopaque, track: player.Track, c: *const player.aac.Config, frame: []const u8, pts: f64, fade: u8) void {
    dz_aac(@intFromEnum(track), &c.asc, c.asc_len, frame.ptr, @intCast(frame.len), pts, c.object_type, c.sample_rate, c.channels, fade);
}

export fn dz_input() [*]u8 {
    return &input;
}

export fn dz_input_capacity() u32 {
    return input_capacity;
}

/// Start a fresh stream, dropping any decoder state. Returns false when out of memory.
export fn dz_reset() bool {
    if (instance) |p| p.destroy();
    instance = player.Player.create(allocator, .{ .ctx = &dummy, .frame = onFrame, .audio = onAudio, .program = onProgram, .h264 = onH264, .aac = onAac, .ac3 = onAc3, .subtitle = onSubtitle }) catch null;
    return instance != null;
}

export fn dz_push(len: u32) void {
    const p = instance orelse return;
    p.push(input[0..@min(len, input_capacity)]);
}

/// Decode the audio description track (when the service has one) or not.
export fn dz_set_description(enabled: bool) void {
    if (instance) |p| p.setDescription(enabled);
}

export fn dz_flush() void {
    if (instance) |p| p.flush();
}

/// Diagnostics: 0 frames, 1 corrupt slices, 2 audio frames, 3 audio errors,
/// 4 TS continuity errors, 5 H.264 units, 6 AAC frames, 7 subtitle displays.
export fn dz_stat(which: u32) u32 {
    const p = instance orelse return 0;
    return switch (which) {
        0 => p.video.frames_out,
        1 => p.video.corrupt_slices,
        2 => p.main_audio.mpa.frames_out,
        3 => p.main_audio.mpa.errors,
        4 => p.demux.continuity_errors,
        5 => p.avc.units_out,
        6 => p.main_audio.aac.frames_out,
        7 => p.subtitles.displays_out,
        else => 0,
    };
}
