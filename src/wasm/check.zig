//! Native check tool for the browser decoder: decodes a transport stream file
//! with the same code the WebAssembly build runs and writes raw output that
//! can be compared with a reference decoder.
//!
//!   zig build decoder-check -- capture.ts out-prefix
//!
//! writes out-prefix.yuv (yuv420p, cropped to the picture size, display
//! order), out-prefix.f32 (interleaved float PCM) and prints a summary. HD
//! services instead give out-prefix.h264 (the access units handed to the
//! browser, as Annex B) and out-prefix.aac (the AAC frames, re-wrapped as
//! ADTS), which ffmpeg can decode to check the framing.

const std = @import("std");
const player = @import("player.zig");

const State = struct {
    io: std.Io,
    yuv: std.Io.File,
    pcm: std.Io.File,
    avc: std.Io.File,
    adts: std.Io.File,
    ad_pcm: std.Io.File,
    prefix: []const u8,
    subtitles: u32 = 0,
    subtitle_clears: u32 = 0,
    ad_frames: u32 = 0,
    max_fade: u8 = 0,
    ac3_frames: u32 = 0,
    units: u32 = 0,
    /// Units shown progressive, top field first, bottom field first.
    scans: [3]u32 = .{ 0, 0, 0 },
    keys: u32 = 0,
    first_key: i64 = -1,
    aac_frames: u32 = 0,
    sps: ?player.h264.Sps = null,
    aac_config: ?player.aac.Config = null,
    frames: u32 = 0,
    audio_frames: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    channels: u32 = 0,
    first_pts: f64 = -1,
    first_audio_pts: f64 = -1,
    scratch: []u8,
};

fn write(s: *State, file: std.Io.File, bytes: []const u8) void {
    file.writeStreamingAll(s.io, bytes) catch @panic("write failed");
}

fn onFrame(ctx: *anyopaque, f: *const player.mpeg2.Frame, seq: *const player.mpeg2.Sequence) void {
    const s: *State = @ptrCast(@alignCast(ctx));
    if (s.frames == 0) s.first_pts = f.pts;
    s.frames += 1;
    s.width = seq.width;
    s.height = seq.height;
    for (0..seq.height) |y| write(s, s.yuv, f.y[y * seq.stride ..][0..seq.width]);
    const cw = seq.width / 2;
    for (0..seq.height / 2) |y| write(s, s.yuv, f.cb[y * seq.stride / 2 ..][0..cw]);
    for (0..seq.height / 2) |y| write(s, s.yuv, f.cr[y * seq.stride / 2 ..][0..cw]);
}

fn onAudio(ctx: *anyopaque, track: player.Track, pcm: []const f32, _: u32, channels: u32, _: u32, pts: f64, fade: u8) void {
    const s: *State = @ptrCast(@alignCast(ctx));
    if (track == .description) {
        s.ad_frames += 1;
        s.max_fade = @max(s.max_fade, fade);
        write(s, s.ad_pcm, std.mem.sliceAsBytes(pcm));
        return;
    }
    if (s.audio_frames == 0) s.first_audio_pts = pts;
    s.audio_frames += 1;
    s.channels = channels;
    write(s, s.pcm, std.mem.sliceAsBytes(pcm));
}

fn onH264(ctx: *anyopaque, u: *const player.h264.Unit) void {
    const s: *State = @ptrCast(@alignCast(ctx));
    if (u.key and s.first_key < 0) s.first_key = s.units;
    if (u.key) s.keys += 1;
    s.units += 1;
    s.scans[@intFromEnum(u.scan)] += 1;
    s.sps = u.sps.*;
    write(s, s.avc, u.data);
}

fn onAac(ctx: *anyopaque, track: player.Track, c: *const player.aac.Config, frame: []const u8, _: f64, _: u8) void {
    const s: *State = @ptrCast(@alignCast(ctx));
    if (track == .description) return;
    s.aac_frames += 1;
    s.aac_config = c.*;
    // ADTS header carries the core AAC-LC configuration; SBR/PS stay implicit.
    const rates = [_]u32{ 96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350 };
    var index: u32 = 3;
    for (rates, 0..) |r, i| if (r == c.core_rate) {
        index = @intCast(i);
    };
    const len: u32 = @intCast(frame.len + 7);
    const header = [7]u8{
        0xff,                                                                  0xf1,
        @intCast((1 << 6) | (index << 2) | ((@as(u32, c.channels) >> 2) & 1)), @intCast(((@as(u32, c.channels) & 3) << 6) | (len >> 11)),
        @intCast((len >> 3) & 0xff),                                           @intCast(((len & 7) << 5) | 0x1f),
        0xfc,
    };
    write(s, s.adts, &header);
    write(s, s.adts, frame);
}

fn onProgram(_: *anyopaque, p: *const player.ts.Program) void {
    std.debug.print("program: video={s} audio={s} ad={s} (complete mix {}) subtitles={} pages {d}/{d}\n", .{ @tagName(p.video), @tagName(p.audio), @tagName(p.ad), p.ad_complete_mix, p.subtitles, p.composition_page, p.ancillary_page });
}

fn onAc3(ctx: *anyopaque, _: player.Track, _: *const player.ac3.Frame, _: u8) void {
    const s: *State = @ptrCast(@alignCast(ctx));
    s.ac3_frames += 1;
}

/// Each subtitle display set as out-prefix.sub<N>-<x>x<y>-<w>x<h>-of-<display>.rgba.
fn onSubtitle(ctx: *anyopaque, b: *const player.dvbsub.Bitmap) void {
    const s: *State = @ptrCast(@alignCast(ctx));
    if (b.width == 0) {
        s.subtitle_clears += 1;
        return;
    }
    s.subtitles += 1;
    var name: [4096]u8 = undefined;
    const path = std.fmt.bufPrint(&name, "{s}.sub{d}-{d}x{d}-{d}x{d}-of-{d}x{d}.rgba", .{ s.prefix, s.subtitles, b.x, b.y, b.width, b.height, b.display_width, b.display_height }) catch return;
    std.Io.Dir.cwd().writeFile(s.io, .{ .sub_path = path, .data = b.rgba }) catch {};
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) {
        std.debug.print("usage: decoder-check capture.ts out-prefix\n", .{});
        return error.Usage;
    }
    const input = try std.Io.Dir.cwd().readFileAlloc(io, args[1], gpa, .limited(1 << 31));
    defer gpa.free(input);

    var name_buf: [4096]u8 = undefined;
    const yuv = try std.Io.Dir.cwd().createFile(io, try std.fmt.bufPrint(&name_buf, "{s}.yuv", .{args[2]}), .{});
    defer yuv.close(io);
    const pcm = try std.Io.Dir.cwd().createFile(io, try std.fmt.bufPrint(&name_buf, "{s}.f32", .{args[2]}), .{});
    defer pcm.close(io);
    const avc = try std.Io.Dir.cwd().createFile(io, try std.fmt.bufPrint(&name_buf, "{s}.h264", .{args[2]}), .{});
    defer avc.close(io);
    const adts = try std.Io.Dir.cwd().createFile(io, try std.fmt.bufPrint(&name_buf, "{s}.aac", .{args[2]}), .{});
    defer adts.close(io);
    const ad_pcm = try std.Io.Dir.cwd().createFile(io, try std.fmt.bufPrint(&name_buf, "{s}.ad.f32", .{args[2]}), .{});
    defer ad_pcm.close(io);

    var state = State{ .io = io, .yuv = yuv, .pcm = pcm, .avc = avc, .adts = adts, .ad_pcm = ad_pcm, .prefix = args[2], .scratch = &.{} };
    const p = try player.Player.create(gpa, .{ .ctx = &state, .frame = onFrame, .audio = onAudio, .program = onProgram, .h264 = onH264, .aac = onAac, .ac3 = onAc3, .subtitle = onSubtitle });
    defer p.destroy();
    p.setDescription(true);

    const start = std.Io.Clock.awake.now(io).toMilliseconds();
    // Feed in uneven chunks, as a network read would.
    var i: usize = 0;
    var chunk: usize = 1000;
    while (i < input.len) {
        const n = @min(chunk, input.len - i);
        p.push(input[i..][0..n]);
        i += n;
        chunk = if (chunk > 60000) 1000 else chunk * 3 + 7;
    }
    p.flush();
    const elapsed = std.Io.Clock.awake.now(io).toMilliseconds() - start;

    std.debug.print("video: {d} frames {d}x{d}, first pts {d:.0}, corrupt slices {d}\n", .{ state.frames, state.width, state.height, state.first_pts, p.video.corrupt_slices });
    std.debug.print("audio: {d} frames x{d} ch, first pts {d:.0}, errors {d}\n", .{ state.audio_frames, state.channels, state.first_audio_pts, p.main_audio.mpa.errors });
    if (state.sps) |sps| std.debug.print("h264: {d} units, {d} keys (first at unit {d}), profile {d} level {d}, {d}x{d}, interlaced {}, SAR {d}:{d}, pic_struct {}; shown progressive {d}, top first {d}, bottom first {d}\n", .{ state.units, state.keys, state.first_key, sps.profile, sps.level, sps.width, sps.height, sps.interlaced, sps.sar_num, sps.sar_den, sps.pic_struct_present, state.scans[0], state.scans[1], state.scans[2] });
    if (state.aac_config) |c| std.debug.print("aac: {d} frames, object type {d}, {d} Hz (core {d}), {d} ch, config {x}\n", .{ state.aac_frames, c.object_type, c.sample_rate, c.core_rate, c.channels, c.bytes() });
    std.debug.print("audio description: {d} frames, strongest fade 0x{x}; subtitles: {d} shown, {d} cleared; ac3 frames {d}\n", .{ state.ad_frames, state.max_fade, state.subtitles, state.subtitle_clears, state.ac3_frames });
    std.debug.print("ts: {d} packets, {d} continuity errors; decode took {d} ms\n", .{ p.demux.packets, p.demux.continuity_errors, elapsed });
}
