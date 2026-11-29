//! One live service: transport stream in; decoded pictures, PCM and subtitle
//! bitmaps out, plus framed HD video and AAC/AC-3 audio for the browser to
//! decode. Shared by the WebAssembly build (`main.zig`) and the native check
//! tool.

const std = @import("std");
pub const ts = @import("ts.zig");
pub const mpeg2 = @import("mpeg2.zig");
pub const mpa = @import("mpa.zig");
pub const h264 = @import("h264.zig");
pub const aac = @import("aac.zig");
pub const ac3 = @import("ac3.zig");
pub const dvbsub = @import("dvbsub.zig");

/// Audio tracks: the main sound, and the audio description track.
pub const Track = enum(u8) { main = 0, description = 1 };

pub const Callbacks = struct {
    ctx: *anyopaque,
    frame: *const fn (ctx: *anyopaque, frame: *const mpeg2.Frame, seq: *const mpeg2.Sequence) void,
    /// Decoded MPEG audio. `fade` is the AD track's ducking level for the
    /// main sound while this description plays (0 for the main track).
    audio: *const fn (ctx: *anyopaque, track: Track, pcm: []const f32, frames: u32, channels: u32, rate: u32, pts: f64, fade: u8) void,
    program: *const fn (ctx: *anyopaque, program: *const ts.Program) void,
    /// HD video and AAC/AC-3 audio are passed through for the browser to decode.
    h264: *const fn (ctx: *anyopaque, unit: *const h264.Unit) void,
    aac: *const fn (ctx: *anyopaque, track: Track, config: *const aac.Config, frame: []const u8, pts: f64, fade: u8) void,
    ac3: *const fn (ctx: *anyopaque, track: Track, frame: *const ac3.Frame, fade: u8) void,
    subtitle: *const fn (ctx: *anyopaque, bitmap: *const dvbsub.Bitmap) void,
};

const AudioTrack = struct {
    player: *Player,
    track: Track,
    codec: ts.Codec = .none,
    mpa: mpa.Decoder = undefined,
    aac: aac.Parser = undefined,
    ac3: ac3.Parser = undefined,

    fn setUp(self: *AudioTrack, player: *Player, track: Track) void {
        self.* = .{ .player = player, .track = track };
        self.mpa = mpa.Decoder.init(.{ .ctx = self, .audio = onAudio });
        self.aac = aac.Parser.init(.latm, .{ .ctx = self, .frame = onAac });
        self.ac3 = ac3.Parser.init(.{ .ctx = self, .frame = onAc3 });
    }

    fn setCodec(self: *AudioTrack, codec: ts.Codec) void {
        if (codec == self.codec) return;
        self.codec = codec;
        self.mpa = mpa.Decoder.init(self.mpa.sink);
        self.aac = aac.Parser.init(if (codec == .aac_adts) .adts else .latm, self.aac.sink);
        self.ac3 = ac3.Parser.init(self.ac3.sink);
    }

    fn push(self: *AudioTrack, bytes: []const u8, pts: ?f64) void {
        switch (self.codec) {
            .mpeg_audio => self.mpa.push(bytes, pts),
            .aac_latm, .aac_adts => self.aac.push(bytes, pts),
            .ac3, .eac3 => self.ac3.push(bytes, pts),
            else => {},
        }
    }

    fn discontinuity(self: *AudioTrack) void {
        self.mpa.synced = false;
        self.aac.discontinuity();
        self.ac3.discontinuity();
    }

    fn fade(self: *const AudioTrack) u8 {
        return if (self.track == .description) self.player.demux.ad_fade else 0;
    }

    fn onAudio(ctx: *anyopaque, pcm: []const f32, frames: u32, channels: u32, rate: u32, pts: f64) void {
        const self: *AudioTrack = @ptrCast(@alignCast(ctx));
        const p = self.player;
        p.callbacks.audio(p.callbacks.ctx, self.track, pcm, frames, channels, rate, pts, self.fade());
    }

    fn onAac(ctx: *anyopaque, config: *const aac.Config, frame: []const u8, pts: f64) void {
        const self: *AudioTrack = @ptrCast(@alignCast(ctx));
        const p = self.player;
        p.callbacks.aac(p.callbacks.ctx, self.track, config, frame, pts, self.fade());
    }

    fn onAc3(ctx: *anyopaque, frame: *const ac3.Frame) void {
        const self: *AudioTrack = @ptrCast(@alignCast(ctx));
        const p = self.player;
        p.callbacks.ac3(p.callbacks.ctx, self.track, frame, self.fade());
    }
};

pub const Player = struct {
    allocator: std.mem.Allocator,
    callbacks: Callbacks,
    demux: ts.Demuxer,
    video: mpeg2.Decoder,
    avc: h264.Assembler,
    main_audio: AudioTrack = undefined,
    description: AudioTrack = undefined,
    subtitles: dvbsub.Decoder,
    video_codec: ts.Codec = .none,
    /// Decode the audio description track (it costs nothing when off).
    description_enabled: bool = false,

    /// Heap-allocated: the decoders keep pointers back to it.
    pub fn create(allocator: std.mem.Allocator, callbacks: Callbacks) !*Player {
        const self = try allocator.create(Player);
        self.* = .{
            .allocator = allocator,
            .callbacks = callbacks,
            .demux = ts.Demuxer.init(.{ .ctx = self, .payload = onPayload, .program = onProgram, .discontinuity = onDiscontinuity }),
            .video = mpeg2.Decoder.init(allocator, .{ .ctx = self, .frame = onFrame }),
            .avc = h264.Assembler.init(allocator, .{ .ctx = self, .unit = onUnit }),
            .subtitles = dvbsub.Decoder.init(allocator, .{ .ctx = self, .bitmap = onSubtitle }),
        };
        self.main_audio.setUp(self, .main);
        self.description.setUp(self, .description);
        return self;
    }

    pub fn destroy(self: *Player) void {
        self.video.deinit();
        self.avc.deinit();
        self.subtitles.deinit();
        self.allocator.destroy(self);
    }

    pub fn push(self: *Player, bytes: []const u8) void {
        self.demux.push(bytes);
    }

    pub fn flush(self: *Player) void {
        self.video.flush();
        self.avc.flush();
    }

    pub fn setDescription(self: *Player, enabled: bool) void {
        if (enabled == self.description_enabled) return;
        self.description_enabled = enabled;
        // Start clean; partial frames from before would be cut off.
        const codec = self.description.codec;
        self.description.codec = .none;
        self.description.setCodec(codec);
    }

    fn onPayload(ctx: *anyopaque, kind: ts.Kind, bytes: []const u8, start: bool, pts: ?f64, dts: ?f64) void {
        const self: *Player = @ptrCast(@alignCast(ctx));
        switch (kind) {
            .video => switch (self.video_codec) {
                .mpeg2_video => self.video.push(bytes, pts) catch {},
                .h264 => self.avc.push(bytes, start, pts, dts),
                else => {},
            },
            .audio => self.main_audio.push(bytes, pts),
            .ad => if (self.description_enabled) self.description.push(bytes, pts),
            .subtitle => self.subtitles.push(bytes, start, pts),
        }
    }

    fn onProgram(ctx: *anyopaque, program: *const ts.Program) void {
        const self: *Player = @ptrCast(@alignCast(ctx));
        self.video_codec = program.video;
        self.main_audio.setCodec(program.audio);
        self.description.setCodec(program.ad);
        self.subtitles.setPages(program.composition_page, program.ancillary_page);
        self.callbacks.program(self.callbacks.ctx, program);
    }

    fn onDiscontinuity(ctx: *anyopaque, kind: ts.Kind) void {
        const self: *Player = @ptrCast(@alignCast(ctx));
        switch (kind) {
            .audio => self.main_audio.discontinuity(),
            .ad => self.description.discontinuity(),
            else => {},
        }
    }

    fn onUnit(ctx: *anyopaque, unit: *const h264.Unit) void {
        const self: *Player = @ptrCast(@alignCast(ctx));
        self.callbacks.h264(self.callbacks.ctx, unit);
    }

    fn onFrame(ctx: *anyopaque, frame: *const mpeg2.Frame, seq: *const mpeg2.Sequence) void {
        const self: *Player = @ptrCast(@alignCast(ctx));
        self.callbacks.frame(self.callbacks.ctx, frame, seq);
    }

    fn onSubtitle(ctx: *anyopaque, bitmap: *const dvbsub.Bitmap) void {
        const self: *Player = @ptrCast(@alignCast(ctx));
        self.callbacks.subtitle(self.callbacks.ctx, bitmap);
    }
};

test {
    _ = @import("bits.zig");
    _ = @import("vlc.zig");
    _ = ts;
    _ = mpeg2;
    _ = mpa;
    _ = h264;
    _ = aac;
    _ = ac3;
    _ = dvbsub;
}
