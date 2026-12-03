/** Messages between the WebAssembly decoder worker and the page. */

/** Codec numbers reported by the decoder (src/wasm/ts.zig `Codec`). */
export const Codec = {
	none: 0,
	mpeg2Video: 1,
	h264: 2,
	hevc: 3,
	mpegAudio: 10,
	aacAdts: 11,
	aacLatm: 12,
	ac3: 13,
	eac3: 14,
} as const;

/** Frame flags (src/wasm/main.zig). */
export const FLAG_PROGRESSIVE = 1;
export const FLAG_TOP_FIELD_FIRST = 2;
export const FLAG_REPEAT_FIRST_FIELD = 4;

/** Audio tracks: the main sound, and the audio description track. */
export const TRACK_MAIN = 0;
export const TRACK_DESCRIPTION = 1;

export type ToWorker =
	| { type: 'start'; generation: number; url: string; wasmUrl: string; description: boolean }
	| { type: 'description'; enabled: boolean }
	| { type: 'stop'; generation: number }
	| { type: 'recycle'; buffer: ArrayBuffer };

export interface VideoFrameMessage {
	type: 'video';
	generation: number;
	/** Y, then Cb, then Cr, cropped to width x height (4:2:0). */
	buffer: ArrayBuffer;
	width: number;
	height: number;
	/** 90 kHz presentation time; negative when unknown. */
	pts: number;
	flags: number;
	darNum: number;
	darDen: number;
	/** One frame period in 90 kHz ticks. */
	frameTicks: number;
}

export interface AudioMessage {
	type: 'audio';
	generation: number;
	track: number;
	/** For the description track: how far to lower the main sound (0-255). */
	fade: number;
	/** Interleaved samples. */
	pcm: Float32Array;
	channels: number;
	rate: number;
	pts: number;
}

/** One H.264 access unit for the browser's own decoder (WebCodecs). */
export interface H264Message {
	type: 'h264';
	generation: number;
	/** Annex B bytes. */
	data: ArrayBuffer;
	pts: number;
	dts: number;
	key: boolean;
	/** WebCodecs codec string, e.g. avc1.640028. */
	codec: string;
	width: number;
	height: number;
	/** Shown as fields (pic_struct, else the SPS); false for progressive frames. */
	interlaced: boolean;
	topFirst: boolean;
	sarNum: number;
	sarDen: number;
}

/** One raw AAC frame for the browser's own decoder (WebCodecs). */
export interface AacMessage {
	type: 'aac';
	generation: number;
	track: number;
	fade: number;
	/** AudioSpecificConfig. */
	config: Uint8Array;
	frame: ArrayBuffer;
	pts: number;
	/** 2 (AAC-LC), 5 (HE-AAC) or 29 (HE-AAC v2). */
	objectType: number;
	sampleRate: number;
	channels: number;
}

/** One AC-3 or E-AC-3 sync frame for the browser's own decoder. */
export interface Ac3Message {
	type: 'ac3';
	generation: number;
	track: number;
	fade: number;
	frame: ArrayBuffer;
	pts: number;
	enhanced: boolean;
	sampleRate: number;
	channels: number;
}

/** A DVB subtitle display set; width 0 clears the screen. */
export interface SubtitleMessage {
	type: 'subtitle';
	generation: number;
	/** Straight RGBA, width x height. */
	rgba: ArrayBuffer;
	x: number;
	y: number;
	width: number;
	height: number;
	displayWidth: number;
	displayHeight: number;
	pts: number;
	/** Seconds the page stays up unless replaced. */
	timeout: number;
}

export interface ProgramMessage {
	type: 'program';
	generation: number;
	video: number;
	audio: number;
	/** The audio description track's codec, or 0. */
	ad: number;
	/** The AD track is a complete mix to play instead of the main sound. */
	adCompleteMix: boolean;
	subtitles: boolean;
}

export type FromWorker =
	| VideoFrameMessage
	| Ac3Message
	| SubtitleMessage
	| ProgramMessage
	| AudioMessage
	| H264Message
	| AacMessage
	| { type: 'error'; generation: number; code: string; message: string }
	| { type: 'ended'; generation: number };
