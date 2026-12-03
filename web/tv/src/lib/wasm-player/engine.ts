/**
 * The browser backend: plays a live service in an ordinary web page with no
 * help from the server, which only ever sends the untouched transport stream.
 *
 * A worker fetches the stream and runs DVBZig's WebAssembly code on it. SD
 * services (MPEG-2 video, MPEG-1 Layer II audio) come back decoded. HD
 * services come back as framed H.264 access units and raw AAC frames (from
 * LATM or ADTS), which this page decodes with the browser's own hardware
 * decoders (WebCodecs). Either way this page keeps the pictures in step with
 * the audio clock and draws them, deinterlaced, on a canvas, with DVB
 * subtitles on an overlay and audio description mixed in when asked for.
 */
import type { HostPlayer, HostPlayerCapabilities, PlaybackEvent, PlaybackRequest, PlayerAvailability, PlayerBackend, VideoRect } from '../player';
import { AudioOut, deinterleave } from './audio';
import {
	Codec,
	FLAG_PROGRESSIVE,
	FLAG_TOP_FIELD_FIRST,
	TRACK_DESCRIPTION,
	type FromWorker,
	type H264Message,
	type ProgramMessage,
	type SubtitleMessage,
	type ToWorker,
	type VideoFrameMessage,
} from './protocol';
import { Renderer } from './renderer';

const TICKS = 90000;
const WRAP = 2 ** 33;
/** How far ahead of the clock H.264 is handed to the decoder. */
const DECODE_LEAD = TICKS * 0.6;
/** A gap between animation frames this long (ms) means the tab was hidden or stalled. */
const RESUME_GAP_MS = 500;
/** After such a gap, hold the picture at most this long (ms) while the decoder catches up. */
const CATCH_UP_MS = 2000;
/** While catching up, a picture this late is not shown. */
const CATCH_UP_LATE = TICKS * 0.25;

const capabilities: HostPlayerCapabilities = {
	platform: 'Web browser',
	videoPlane: { present: true, positionable: true, background: true },
	pip: true,
	audioTracks: true,
	subtitles: true,
};

export function isWasmPlaybackSupported(): boolean {
	if (typeof window === 'undefined') return false;
	if (typeof WebAssembly !== 'object' || typeof Worker === 'undefined' || typeof AudioContext === 'undefined') return false;
	try {
		return Boolean(document.createElement('canvas').getContext('webgl'));
	} catch {
		return false;
	}
}

/** This page at DVBZig's built-in HTTPS address, once known (see /tls/info). */
let secureUrl: string | null = null;
let lastErrorCode = '';

if (typeof window !== 'undefined' && !window.isSecureContext) {
	void fetch('/tls/info', { cache: 'no-store' })
		.then((response) => (response.ok ? response.json() : null))
		.then((info: { https_port?: number } | null) => {
			if (info?.https_port) secureUrl = `https://${window.location.hostname}:${info.https_port}${window.location.pathname}${window.location.search}`;
		})
		.catch(() => undefined);
}

/**
 * After an HD channel failed only because this page is not secure, move the
 * TV app to DVBZig's HTTPS address. Returns false when that does not apply.
 */
export function switchToSecureAddress(): boolean {
	if (!canSwitchToSecureAddress()) return false;
	window.location.href = secureUrl!;
	return true;
}

/** The last failure was an HD channel on a plain-HTTP page, and HTTPS is on. */
export function canSwitchToSecureAddress(): boolean {
	return lastErrorCode === 'HD_UNAVAILABLE' && secureUrl !== null && !window.isSecureContext;
}

/** HD needs WebCodecs, which browsers only offer to secure (HTTPS or localhost) pages. */
function hdUnavailableMessage(): string {
	if (window.isSecureContext) return 'This browser cannot decode HD (H.264) channels.';
	if (secureUrl) {
		return `HD channels play on DVBZig's secure address, ${new URL(secureUrl).host}. Press SELECT to switch to it; the first time, your browser asks whether to trust DVBZig.`;
	}
	return 'HD channels need DVBZig opened over HTTPS. Browsers only let secure pages use their HD decoder.';
}

/** Counters for diagnostics, readable as `window.dvbzigPlayerStats`. */
export const stats = { framesReceived: 0, framesShown: 0, framesDropped: 0, audioChunks: 0, avOffsetMs: 0, hdUnits: 0, descriptionChunks: 0, captionsDrawn: 0 };

/** A picture waiting to be shown, from either decoder. */
interface Picture {
	/** Stream time (90 kHz, relative to the first timestamp). */
	time: number;
	frameTicks: number;
	interlaced: boolean;
	topFirst: boolean;
	upload(renderer: Renderer): void;
	release(): void;
}

/** A subtitle display set waiting for its time, or on screen. */
interface Caption {
	time: number;
	/** Seconds it stays up unless replaced; 0 for no limit. */
	timeout: number;
	image: ImageData | null;
	x: number;
	y: number;
	displayWidth: number;
	displayHeight: number;
}

interface AudioDecoderEntry {
	decoder: AudioDecoder | null;
	key: string;
	/** The AD fade level that goes with the frames being decoded. */
	fade: number;
}

interface PendingUnit {
	message: H264Message;
	time: number;
	dts: number;
}

const micros = (ticks: number) => Math.round((ticks * 1000) / 90);

export class WasmBrowserPlayer implements HostPlayer {
	readonly backend: PlayerBackend = 'browser';
	readonly availability: PlayerAvailability = 'available';
	readonly capabilities = capabilities;

	private listeners = new Set<(event: PlaybackEvent) => void>();
	private worker: Worker | null = null;
	private audio = new AudioOut();
	private renderer: Renderer | null = null;
	private generation = 0;
	private request: PlaybackRequest | null = null;
	private state: PlaybackEvent['state'] = 'idle';

	private origin: number | null = null;
	private queue: Picture[] = [];
	private shown: Picture | null = null;
	private shownAt = 0;
	private tunedAt = 0;
	private wall: { time: number; at: number } | null = null;
	private lastVideoTime: number | null = null;
	private hasVideo = true;
	private heardAudio = false;
	private frame = 0;
	/** When `present` last ran, to notice a hidden tab coming back; 0 before it has. */
	private presentedAt = 0;
	/** Late pictures are held back until this time; 0 when not catching up. */
	private catchUpUntil = 0;

	// HD (WebCodecs)
	private avc: { decoder: VideoDecoder; codec: string; width: number; height: number } | null = null;
	private pending: PendingUnit[] = [];
	private waitingForKey = true;
	/** Units were dropped ahead of `pending[0]`, a key: restart the decoder there. */
	private restartAvc = false;
	private lastAvcTime: number | null = null;
	/**
	 * How each H.264 picture is to be shown, by chunk timestamp: frames come
	 * out in display order, and BBC HD switches between interlaced and
	 * progressive (pic_struct 0) coding from one sequence to the next.
	 */
	private avcScans = new Map<number, { interlaced: boolean; topFirst: boolean }>();
	private lastAvcScan = { interlaced: true, topFirst: true };
	/** WebCodecs decoders for AAC and AC-3, one per audio track. */
	private audioDecoders = new Map<number, AudioDecoderEntry>();

	// Audio description and subtitles
	private description = false;
	private adCompleteMix = false;
	private lastDescriptionAt = 0;
	private subtitlesOn = false;
	private captions: Caption[] = [];
	private caption: Caption | null = null;
	private overlay: HTMLCanvasElement | null = null;
	private overlayDrawn = '';
	private scratch: HTMLCanvasElement | null = null;

	constructor() {
		// Browsers start audio only after the viewer interacts with the page.
		const wake = () => void this.audio.resume();
		window.addEventListener('keydown', wake, true);
		window.addEventListener('pointerdown', wake, true);
		(window as unknown as { dvbzigPlayerStats: typeof stats }).dvbzigPlayerStats = stats;
	}

	attachCanvas(canvas: HTMLCanvasElement | null, overlay: HTMLCanvasElement | null = null) {
		this.overlay = overlay;
		this.overlayDrawn = '';
		this.renderer = null;
		if (!canvas) return;
		try {
			this.renderer = new Renderer(canvas);
			this.shown?.upload(this.renderer);
		} catch (error) {
			this.fail('WEBGL', `This browser could not draw the picture: ${(error as Error).message}`);
		}
	}

	async play(request: PlaybackRequest): Promise<void> {
		lastErrorCode = '';
		const generation = ++this.generation;
		this.request = request;
		this.resetStream();
		this.tunedAt = performance.now();
		this.emit({ state: 'tuning', request });
		this.audio.ensure();
		this.post({
			type: 'start',
			generation,
			description: this.description,
			url: request.streamUrl,
			wasmUrl: new URL(`${import.meta.env.BASE_URL}dvbzig-decoder.wasm`, window.location.href).href,
		});
		this.loop();
	}

	async stop(): Promise<void> {
		this.generation += 1;
		this.post({ type: 'stop', generation: this.generation });
		this.request = null;
		this.resetStream();
		cancelAnimationFrame(this.frame);
		this.renderer?.clear();
		this.emit({ state: 'idle' });
	}

	async setVideoRect(_: VideoRect): Promise<void> {
		// The canvas is laid out by BrowserVideo.svelte.
	}

	async setSubtitles(enabled: boolean): Promise<void> {
		this.subtitlesOn = enabled;
		this.overlayDrawn = '';
	}

	/** Mix in (or play) the audio description track when a programme has one. */
	async setAudioDescription(enabled: boolean): Promise<void> {
		if (enabled === this.description) return;
		this.description = enabled;
		this.post({ type: 'description', enabled });
		const entry = this.audioDecoders.get(TRACK_DESCRIPTION);
		if (entry?.decoder && entry.decoder.state !== 'closed') entry.decoder.close();
		this.audioDecoders.delete(TRACK_DESCRIPTION);
	}

	subscribe(listener: (event: PlaybackEvent) => void): () => void {
		this.listeners.add(listener);
		return () => this.listeners.delete(listener);
	}

	// ---- worker ------------------------------------------------------------

	private post(message: ToWorker, transfer: Transferable[] = []) {
		if (!this.worker) {
			this.worker = new Worker(new URL('./decoder-worker.ts', import.meta.url), { type: 'module' });
			this.worker.onmessage = (event: MessageEvent<FromWorker>) => this.receive(event.data);
			this.worker.onerror = () => this.fail('DECODER_CRASH', 'The TV decoder stopped unexpectedly.');
		}
		this.worker.postMessage(message, transfer);
	}

	private receive(message: FromWorker) {
		if (message.generation !== this.generation || !this.request) {
			if (message.type === 'video') this.recycle(message.buffer);
			return;
		}
		switch (message.type) {
			case 'program':
				this.program(message);
				break;
			case 'video':
				this.receivePicture(message);
				break;
			case 'audio': {
				const time = this.relative(message.pts);
				if (time === null || !this.audio.running) break;
				this.route(message.track, deinterleave(message.pcm, message.channels), message.rate, time, message.fade);
				break;
			}
			case 'ac3': {
				const time = this.relative(message.pts);
				if (time === null) break;
				const codec = message.enhanced ? 'ec-3' : 'ac-3';
				this.decodeAudio(message.track, `${codec}:${message.sampleRate}:${message.channels}`, [{ codec, sampleRate: message.sampleRate, numberOfChannels: message.channels }], message.frame, time, message.fade);
				break;
			}
			case 'subtitle':
				this.receiveSubtitle(message);
				break;
			case 'h264':
				this.receiveH264(message);
				break;
			case 'aac': {
				const time = this.relative(message.pts);
				if (time === null) break;
				const base = { sampleRate: message.sampleRate, numberOfChannels: message.channels, description: message.config };
				// Some browsers want HE-AAC described as plain AAC, with SBR/PS
				// signalled only in the AudioSpecificConfig.
				const configs = [{ codec: `mp4a.40.${message.objectType}`, ...base }, { codec: 'mp4a.40.2', ...base }];
				this.decodeAudio(message.track, `aac:${message.objectType}:${Array.from(message.config).join(',')}`, configs, message.frame, time, message.fade);
				break;
			}
			case 'error':
				this.fail(message.code, message.message);
				break;
			case 'ended':
				this.fail('STREAM_ENDED', 'The live stream ended.');
				break;
		}
	}

	private program(message: ProgramMessage) {
		const { video, audio } = message;
		if (video === Codec.h264) {
			if (typeof VideoDecoder === 'undefined') {
				this.fail('HD_UNAVAILABLE', hdUnavailableMessage());
				return;
			}
		} else if (video === Codec.hevc) {
			this.fail('CODEC_UNSUPPORTED', 'This channel uses HEVC video, which the browser player cannot decode yet.');
			return;
		}
		this.hasVideo = video === Codec.mpeg2Video || video === Codec.h264;
		this.adCompleteMix = message.adCompleteMix;
		const compressed = audio === Codec.aacLatm || audio === Codec.aacAdts || audio === Codec.ac3 || audio === Codec.eac3;
		if (!this.hasVideo) {
			if (compressed && typeof AudioDecoder === 'undefined') this.fail('HD_UNAVAILABLE', hdUnavailableMessage());
			else if (audio !== Codec.mpegAudio && !compressed) this.fail('CODEC_UNSUPPORTED', 'This channel uses a sound format the browser player cannot decode yet.');
		}
	}

	/**
	 * Decoded sound from either track. Audio description is mixed over the
	 * main sound, or replaces it when the broadcaster sends a complete mix.
	 */
	private route(track: number, channels: Float32Array[], rate: number, time: number, fade: number) {
		const description = track === TRACK_DESCRIPTION;
		if (description) {
			if (!this.description) return;
			this.lastDescriptionAt = performance.now();
			stats.descriptionChunks += 1;
			if (!this.adCompleteMix) {
				this.audio.pushDescription(channels, rate, time, fade);
				return;
			}
		} else if (this.description && this.adCompleteMix && performance.now() - this.lastDescriptionAt < 1500) {
			return; // the complete mix is playing instead
		}
		this.audio.push(channels, rate, time);
		this.heardAudio = true;
		stats.audioChunks += 1;
		this.audioArrived();
	}

	private fail(code: string, message: string) {
		lastErrorCode = code;
		const request = this.request;
		this.generation += 1;
		this.post({ type: 'stop', generation: this.generation });
		this.request = null;
		this.resetStream();
		this.emit({ state: 'error', request: request ?? undefined, error: { code, message } });
	}

	private audioArrived() {
		if (!this.hasVideo && this.state !== 'playing' && this.request) this.emit({ state: 'playing', request: this.request });
	}

	// ---- SD pictures (decoded in WebAssembly) ------------------------------

	private receivePicture(message: VideoFrameMessage) {
		if (!this.hasVideo) {
			this.recycle(message.buffer);
			return;
		}
		const previous = this.queue.length ? this.queue[this.queue.length - 1].time : this.lastVideoTime;
		const time = this.relative(message.pts) ?? (previous ?? 0) + message.frameTicks;
		this.lastVideoTime = time;
		stats.framesReceived += 1;
		const data = new Uint8Array(message.buffer);
		this.enqueue({
			time,
			frameTicks: message.frameTicks,
			interlaced: (message.flags & FLAG_PROGRESSIVE) === 0,
			topFirst: (message.flags & FLAG_TOP_FIELD_FIRST) !== 0,
			upload: (renderer) => renderer.upload({ data, width: message.width, height: message.height, darNum: message.darNum, darDen: message.darDen }),
			release: () => this.recycle(message.buffer),
		});
	}

	private enqueue(picture: Picture) {
		this.queue.push(picture);
		// A stalled tab or a burst from the server: keep about four seconds.
		while (this.queue.length > 100) {
			this.queue.shift()!.release();
			stats.framesDropped += 1;
		}
	}

	private recycle(buffer: ArrayBuffer) {
		if (buffer.byteLength) this.post({ type: 'recycle', buffer }, [buffer]);
	}

	// ---- HD pictures (WebCodecs H.264) -------------------------------------

	private receiveH264(message: H264Message) {
		if (!this.hasVideo || typeof VideoDecoder === 'undefined') return;
		const time = this.relative(message.pts);
		if (time === null) return;
		const dts = this.relative(message.dts) ?? time;
		stats.hdUnits += 1;
		if (this.waitingForKey) {
			if (!message.key) return;
			this.waitingForKey = false;
		}
		const avc = this.avc;
		if (!avc || avc.codec !== message.codec || avc.width !== message.width || avc.height !== message.height) {
			if (!message.key) {
				this.waitingForKey = true;
				return;
			}
			this.configureAvc(message);
			if (!this.avc) return;
		}
		this.pending.push({ message, time, dts });
		// Far behind (a hidden tab): keep only what follows the newest key.
		if (this.pending.length > 400 && !this.skipToKey(Infinity)) {
			this.pending = [];
			this.waitingForKey = true;
			this.restartAvc = true;
		}
	}

	/** Drop the units before the newest key due by `clock`; false if there are none to drop. */
	private skipToKey(clock: number): boolean {
		for (let index = this.pending.length - 1; index > 0; index--) {
			const unit = this.pending[index];
			if (!unit.message.key || unit.dts > clock) continue;
			this.pending.splice(0, index);
			this.restartAvc = true;
			return true;
		}
		return false;
	}

	private configureAvc(message: H264Message) {
		this.closeAvc();
		const generation = this.generation;
		const aspect = (message.width * message.sarNum) / (message.height * message.sarDen) || 16 / 9;
		const decoder = new VideoDecoder({
			output: (frame) => {
				if (generation !== this.generation) {
					frame.close();
					return;
				}
				const time = (frame.timestamp * 90) / 1000;
				const frameTicks = this.lastAvcTime !== null ? Math.min(7200, Math.max(1800, time - this.lastAvcTime)) : 3600;
				this.lastAvcTime = time;
				const scan = this.avcScans.get(frame.timestamp) ?? this.lastAvcScan;
				this.avcScans.delete(frame.timestamp);
				this.lastAvcScan = scan;
				stats.framesReceived += 1;
				this.enqueue({
					time,
					frameTicks,
					interlaced: scan.interlaced,
					topFirst: scan.topFirst,
					upload: (renderer) => renderer.uploadFrame(frame, aspect),
					release: () => frame.close(),
				});
			},
			error: (error) => {
				if (generation === this.generation) this.fail('HD_DECODE', `The browser could not decode this HD channel: ${error.message}`);
			},
		});
		try {
			decoder.configure({ codec: message.codec, codedWidth: message.width, codedHeight: message.height });
		} catch (error) {
			decoder.close();
			this.fail('HD_UNAVAILABLE', `${hdUnavailableMessage()} (${(error as Error).message})`);
			return;
		}
		this.avc = { decoder, codec: message.codec, width: message.width, height: message.height };
	}

	/** Hand the decoder the access units due soon, in decode order. */
	private feedAvc(clock: number | null) {
		const avc = this.avc;
		if (!avc || avc.decoder.state !== 'configured') return;
		while (this.pending.length && avc.decoder.decodeQueueSize < 6) {
			const next = this.pending[0];
			const due = clock === null ? this.queue.length < 4 : next.dts <= clock + DECODE_LEAD;
			if (!due) break;
			this.pending.shift();
			try {
				if (this.restartAvc) {
					// Its reference pictures are from before the gap: start clean,
					// exactly as when tuning.
					this.restartAvc = false;
					this.lastAvcTime = null;
					avc.decoder.reset();
					avc.decoder.configure({ codec: avc.codec, codedWidth: avc.width, codedHeight: avc.height });
				}
				const timestamp = micros(next.time);
				// Second fields of PAFF pairs never come out on their own: bound the map.
				if (this.avcScans.size > 64) this.avcScans.delete(this.avcScans.keys().next().value!);
				this.avcScans.set(timestamp, { interlaced: next.message.interlaced, topFirst: next.message.topFirst });
				avc.decoder.decode(new EncodedVideoChunk({ type: next.message.key ? 'key' : 'delta', timestamp, data: next.message.data }));
			} catch {
				this.waitingForKey = true;
				this.pending = [];
				break;
			}
		}
	}

	private closeAvc() {
		if (this.avc && this.avc.decoder.state !== 'closed') this.avc.decoder.close();
		this.avc = null;
		this.lastAvcTime = null;
		this.avcScans.clear();
		this.restartAvc = false;
	}

	// ---- AAC and AC-3 (WebCodecs) ------------------------------------------

	/**
	 * Decode one compressed audio frame for `track`, (re)creating its decoder
	 * when the stream's description changes. `configs` are tried in order;
	 * a track no config works for stays silent rather than retrying each frame.
	 */
	private decodeAudio(track: number, key: string, configs: AudioDecoderConfig[], frame: ArrayBuffer, time: number, fade: number) {
		if (typeof AudioDecoder === 'undefined' || !this.audio.running) return;
		if (track === TRACK_DESCRIPTION && !this.description) return;
		let entry = this.audioDecoders.get(track);
		if (!entry || entry.key !== key) {
			entry = this.makeAudioDecoder(track, key, configs, 0);
		}
		entry.fade = fade;
		const decoder = entry.decoder;
		if (!decoder || decoder.state !== 'configured') return;
		try {
			decoder.decode(new EncodedAudioChunk({ type: 'key', timestamp: micros(time), data: frame }));
		} catch {
			// A frame the decoder rejects is skipped; the next one carries on.
		}
	}

	private makeAudioDecoder(track: number, key: string, configs: AudioDecoderConfig[], index: number): AudioDecoderEntry {
		const old = this.audioDecoders.get(track);
		if (old?.decoder && old.decoder.state !== 'closed') old.decoder.close();
		const entry: AudioDecoderEntry = { decoder: null, key, fade: 0 };
		this.audioDecoders.set(track, entry);
		if (index >= configs.length) return entry; // nothing this browser can decode
		const generation = this.generation;
		const decoder = new AudioDecoder({
			output: (data) => {
				if (generation === this.generation && this.audioDecoders.get(track) === entry) {
					this.route(track, downmix(data), data.sampleRate, (data.timestamp * 90) / 1000, entry.fade);
				}
				data.close();
			},
			error: () => {
				if (generation === this.generation && this.audioDecoders.get(track) === entry) this.makeAudioDecoder(track, key, configs, index + 1);
			},
		});
		try {
			decoder.configure(configs[index]);
		} catch {
			decoder.close();
			return this.makeAudioDecoder(track, key, configs, index + 1);
		}
		entry.decoder = decoder;
		return entry;
	}

	private closeAudioDecoders() {
		for (const entry of this.audioDecoders.values()) {
			if (entry.decoder && entry.decoder.state !== 'closed') entry.decoder.close();
		}
		this.audioDecoders.clear();
	}

	// ---- subtitles -----------------------------------------------------------

	private receiveSubtitle(message: SubtitleMessage) {
		const time = this.relative(message.pts);
		if (time === null) return;
		const image = message.width > 0 ? new ImageData(new Uint8ClampedArray(message.rgba), message.width, message.height) : null;
		this.captions.push({ time, timeout: message.timeout, image, x: message.x, y: message.y, displayWidth: message.displayWidth, displayHeight: message.displayHeight });
		if (this.captions.length > 50) this.captions.shift();
	}

	/** Bring the subtitle overlay up to date for stream time `clock`. */
	private presentSubtitles(clock: number | null) {
		if (clock !== null) {
			while (this.captions.length && this.captions[0].time <= clock) this.caption = this.captions.shift()!;
			const c = this.caption;
			if (c && c.timeout > 0 && clock - c.time > c.timeout * TICKS) this.caption = null;
		}
		const overlay = this.overlay;
		if (!overlay) return;
		const ratio = Math.min(window.devicePixelRatio || 1, 2);
		const width = Math.max(1, Math.round(overlay.clientWidth * ratio));
		const height = Math.max(1, Math.round(overlay.clientHeight * ratio));
		const area = this.renderer?.pictureArea() ?? { x: 0, y: 0, width: 1, height: 1 };
		const caption = this.subtitlesOn ? this.caption : null;
		const state = `${width}x${height}:${area.x},${area.y},${area.width},${area.height}:${caption ? captionId(caption) : 'none'}`;
		if (state === this.overlayDrawn) return;
		this.overlayDrawn = state;
		if (overlay.width !== width || overlay.height !== height) {
			overlay.width = width;
			overlay.height = height;
		}
		const context = overlay.getContext('2d');
		if (!context) return;
		context.clearRect(0, 0, width, height);
		if (!caption?.image) return;
		this.scratch ??= document.createElement('canvas');
		const scratch = this.scratch;
		scratch.width = caption.image.width;
		scratch.height = caption.image.height;
		scratch.getContext('2d')?.putImageData(caption.image, 0, 0);
		// Subtitle coordinates are in the display's own size, laid over the picture.
		const sx = (area.width * width) / caption.displayWidth;
		const sy = (area.height * height) / caption.displayHeight;
		context.imageSmoothingEnabled = true;
		stats.captionsDrawn += 1;
		context.drawImage(scratch, area.x * width + caption.x * sx, area.y * height + caption.y * sy, caption.image.width * sx, caption.image.height * sy);
	}

	// ---- presentation ------------------------------------------------------

	private resetStream() {
		for (const picture of this.queue) picture.release();
		this.queue = [];
		this.shown?.release();
		this.shown = null;
		this.origin = null;
		this.wall = null;
		this.lastVideoTime = null;
		this.hasVideo = true;
		this.heardAudio = false;
		this.pending = [];
		this.waitingForKey = true;
		this.presentedAt = 0;
		this.catchUpUntil = 0;
		this.closeAvc();
		this.closeAudioDecoders();
		this.audio.reset();
		this.captions = [];
		this.caption = null;
		this.overlayDrawn = '';
		this.overlay?.getContext('2d')?.clearRect(0, 0, this.overlay.width, this.overlay.height);
		this.adCompleteMix = false;
	}

	/** Map a 33-bit PTS onto a continuous timeline starting near zero. */
	private relative(pts: number): number | null {
		if (pts < 0) return null;
		if (this.origin === null) this.origin = pts;
		let delta = (pts - this.origin) % WRAP;
		if (delta < 0) delta += WRAP;
		if (delta > WRAP / 2) delta -= WRAP;
		return delta;
	}

	/** The time on the stream's timeline that should be on screen now. */
	private clock(now: number): number | null {
		const audio = this.heardAudio ? this.audio.clock() : null;
		if (audio !== null) {
			this.wall = { time: audio, at: now };
			return audio;
		}
		if (!this.wall) {
			const first = this.queue[0];
			if (!first) return null;
			this.wall = { time: first.time, at: now };
		}
		let time = this.wall.time + ((now - this.wall.at) * TICKS) / 1000;
		// Without audio, stay close to live: skip ahead if the queue runs long.
		const newest = this.queue[this.queue.length - 1];
		if (newest && newest.time - time > TICKS * 1.5) {
			this.wall = { time: newest.time - TICKS * 0.5, at: now };
			time = this.wall.time;
		}
		return time;
	}

	private loop() {
		cancelAnimationFrame(this.frame);
		const tick = (now: number) => {
			if (!this.request) return;
			this.present(now);
			this.frame = requestAnimationFrame(tick);
		};
		this.frame = requestAnimationFrame(tick);
	}

	private present(now: number) {
		if (!this.hasVideo) return;
		const clock = this.clock(now);
		// Animation frames stop in a hidden tab while the sound plays on. Coming
		// back, rejoin at the clock rather than fast-forwarding through the backlog.
		if (this.presentedAt > 0 && now - this.presentedAt > RESUME_GAP_MS) {
			this.catchUpUntil = now + CATCH_UP_MS;
			this.shownAt = now;
			if (clock !== null) this.skipToKey(clock);
		}
		this.presentedAt = now;
		this.feedAvc(clock);
		this.presentSubtitles(clock);
		let next: Picture | null = null;
		if (clock !== null) {
			while (this.queue.length && this.queue[0].time <= clock) {
				const picture = this.queue.shift()!;
				if (next) {
					next.release();
					stats.framesDropped += 1;
				}
				next = picture;
			}
			// Far ahead of the clock means a timestamp jump: start again from here.
			if (!next && this.queue.length && this.queue[0].time - clock > TICKS * 5 && !this.heardAudio) this.wall = null;
		}
		if (next && clock !== null && this.catchUpUntil > 0) {
			if (this.shown && now < this.catchUpUntil && clock - next.time > CATCH_UP_LATE) {
				next.release();
				stats.framesDropped += 1;
				next = null;
			} else {
				this.catchUpUntil = 0;
			}
		}
		// Show the first picture straight away, before the clock catches up.
		if (!next && !this.shown && this.queue.length) next = this.queue.shift()!;

		if (next) {
			this.shown?.release();
			this.shown = next;
			this.shownAt = now;
			if (this.renderer) next.upload(this.renderer);
			stats.framesShown += 1;
			if (clock !== null) stats.avOffsetMs = Math.round(((next.time - clock) * 1000) / TICKS);
			if (this.state !== 'playing') this.emit({ state: 'playing', request: this.request! });
		} else if (this.shown && this.state === 'playing' && now - this.shownAt > 1500) {
			this.emit({ state: 'buffering', request: this.request! });
		} else if (!this.shown && this.state === 'tuning' && now - this.tunedAt > 15000) {
			this.fail('NO_PICTURE', 'No picture arrived from this channel.');
			return;
		}

		const shown = this.shown;
		if (!shown || !this.renderer) return;
		let field = 0;
		if (shown.interlaced) {
			const second = clock !== null && clock - shown.time >= shown.frameTicks / 2;
			field = shown.topFirst === !second ? 0 : 1;
		}
		this.renderer.draw(shown.interlaced, field);
	}

	private emit(event: PlaybackEvent) {
		this.state = event.state;
		for (const listener of this.listeners) listener(event);
	}
}

const captionIds = new WeakMap<Caption, number>();
let nextCaptionId = 1;
function captionId(caption: Caption): number {
	let id = captionIds.get(caption);
	if (id === undefined) {
		id = nextCaptionId++;
		captionIds.set(caption, id);
	}
	return id;
}

/** Stereo (or mono) channel arrays from decoded AAC/AC-3, folding down surround. */
function downmix(data: AudioData): Float32Array[] {
	const frames = data.numberOfFrames;
	const count = data.numberOfChannels;
	const plane = (index: number) => {
		const out = new Float32Array(frames);
		data.copyTo(out, { planeIndex: index, format: 'f32-planar' });
		return out;
	};
	if (count <= 2) return Array.from({ length: count }, (_, i) => plane(i));
	// WebCodecs order for 5.1 is L, R, C, LFE, Ls, Rs.
	const [l, r, c] = [plane(0), plane(1), plane(2)];
	const ls = count > 4 ? plane(4) : null;
	const rs = count > 5 ? plane(5) : null;
	for (let i = 0; i < frames; i++) {
		l[i] = 0.5 * (l[i] + 0.707 * c[i] + (ls ? 0.707 * ls[i] : 0));
		r[i] = 0.5 * (r[i] + 0.707 * c[i] + (rs ? 0.707 * rs[i] : 0));
	}
	return [l, r];
}
