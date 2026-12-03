/// <reference lib="webworker" />
/**
 * Fetches one live service's MPEG transport stream and runs it through the
 * DVBZig WebAssembly decoder (src/wasm), off the page's main thread. SD
 * pictures and PCM come back decoded; HD H.264 access units and AAC frames
 * come back framed and described, for the page to give to WebCodecs. All are
 * posted as transferable buffers.
 */
import type { FromWorker, ToWorker } from './protocol';

declare const self: DedicatedWorkerGlobalScope;

interface DecoderExports {
	memory: WebAssembly.Memory;
	dz_input(): number;
	dz_input_capacity(): number;
	dz_reset(): boolean;
	dz_push(len: number): void;
	dz_flush(): void;
	dz_set_description(enabled: boolean): void;
}

let decoder: DecoderExports | null = null;
let loading: Promise<DecoderExports> | null = null;
let generation = 0;
let abort: AbortController | null = null;
let description = false;
const spare: ArrayBuffer[] = [];

function post(message: FromWorker, transfer: Transferable[] = []) {
	self.postMessage(message, transfer);
}

function frameBuffer(size: number): ArrayBuffer {
	while (spare.length) {
		const buffer = spare.pop()!;
		if (buffer.byteLength === size) return buffer;
	}
	return new ArrayBuffer(size);
}

const imports = {
	env: {
		dz_video(y: number, cb: number, cr: number, width: number, height: number, stride: number, pts: number, flags: number, darNum: number, darDen: number, frameTicks: number) {
			const memory = new Uint8Array(decoder!.memory.buffer);
			const lumaSize = width * height;
			const cw = width >> 1;
			const ch = height >> 1;
			const buffer = frameBuffer(lumaSize + 2 * cw * ch);
			const out = new Uint8Array(buffer);
			for (let row = 0; row < height; row++) out.set(memory.subarray(y + row * stride, y + row * stride + width), row * width);
			const cs = stride >> 1;
			for (let row = 0; row < ch; row++) {
				out.set(memory.subarray(cb + row * cs, cb + row * cs + cw), lumaSize + row * cw);
				out.set(memory.subarray(cr + row * cs, cr + row * cs + cw), lumaSize + cw * ch + row * cw);
			}
			post({ type: 'video', generation, buffer, width, height, pts, flags, darNum, darDen, frameTicks }, [buffer]);
		},
		dz_audio(track: number, pointer: number, frames: number, channels: number, rate: number, pts: number, fade: number) {
			const pcm = new Float32Array(decoder!.memory.buffer, pointer, frames * channels).slice();
			post({ type: 'audio', generation, track, fade, pcm, channels, rate, pts }, [pcm.buffer]);
		},
		dz_program(video: number, audio: number, ad: number, adCompleteMix: number, subtitles: number) {
			post({ type: 'program', generation, video, audio, ad, adCompleteMix: adCompleteMix !== 0, subtitles: subtitles !== 0 });
		},
		dz_ac3(track: number, frame: number, len: number, pts: number, enhanced: number, sampleRate: number, channels: number, fade: number) {
			const bytes = new Uint8Array(decoder!.memory.buffer, frame, len).slice();
			post({ type: 'ac3', generation, track, fade, frame: bytes.buffer, pts, enhanced: enhanced !== 0, sampleRate, channels }, [bytes.buffer]);
		},
		dz_subtitle(rgba: number, x: number, y: number, width: number, height: number, displayWidth: number, displayHeight: number, pts: number, timeout: number) {
			const bytes = new Uint8Array(decoder!.memory.buffer, rgba, width * height * 4).slice();
			post({ type: 'subtitle', generation, rgba: bytes.buffer, x, y, width, height, displayWidth, displayHeight, pts, timeout }, [bytes.buffer]);
		},
		dz_h264(data: number, len: number, pts: number, dts: number, key: number, profile: number, constraints: number, level: number, width: number, height: number, scan: number, sarNum: number, sarDen: number) {
			const bytes = new Uint8Array(decoder!.memory.buffer, data, len).slice();
			const hex = (v: number) => v.toString(16).padStart(2, '0');
			post(
				{ type: 'h264', generation, data: bytes.buffer, pts, dts, key: key !== 0, codec: `avc1.${hex(profile)}${hex(constraints)}${hex(level)}`, width, height, interlaced: scan !== 0,
					topFirst: scan !== 2, sarNum, sarDen },
				[bytes.buffer],
			);
		},
		dz_aac(track: number, config: number, configLen: number, frame: number, frameLen: number, pts: number, objectType: number, sampleRate: number, channels: number, fade: number) {
			const memory = decoder!.memory.buffer;
			const bytes = new Uint8Array(memory, frame, frameLen).slice();
			post(
				{ type: 'aac', generation, track, fade, config: new Uint8Array(memory, config, configLen).slice(), frame: bytes.buffer, pts, objectType, sampleRate, channels },
				[bytes.buffer],
			);
		},
	},
};

async function load(wasmUrl: string): Promise<DecoderExports> {
	if (decoder) return decoder;
	loading ??= (async () => {
		const response = await fetch(wasmUrl);
		if (!response.ok) throw new Error(`decoder download failed (HTTP ${response.status})`);
		const { instance } = await WebAssembly.instantiate(await response.arrayBuffer(), imports);
		decoder = instance.exports as unknown as DecoderExports;
		return decoder;
	})();
	return loading;
}

async function start(gen: number, url: string, wasmUrl: string) {
	stop();
	generation = gen;
	const controller = new AbortController();
	abort = controller;
	let wasm: DecoderExports;
	try {
		wasm = await load(wasmUrl);
	} catch (error) {
		if (gen === generation) post({ type: 'error', generation: gen, code: 'DECODER_LOAD', message: `The TV decoder could not be loaded: ${(error as Error).message}` });
		return;
	}
	if (gen !== generation) return;
	if (!wasm.dz_reset()) {
		post({ type: 'error', generation: gen, code: 'DECODER_MEMORY', message: 'The TV decoder ran out of memory.' });
		return;
	}
	wasm.dz_set_description(description);

	let response: Response;
	try {
		response = await fetch(url, { credentials: 'same-origin', cache: 'no-store', signal: controller.signal });
	} catch (error) {
		if (gen === generation && !controller.signal.aborted) {
			post({ type: 'error', generation: gen, code: 'NETWORK_ERROR', message: 'Unable to connect to the live stream.' });
		}
		return;
	}
	if (!response.ok || !response.body) {
		if (gen !== generation) return;
		const message =
			response.status === 503
				? 'No tuner is available to play this channel right now.'
				: response.status === 401 || response.status === 403
					? 'You are not signed in to play this channel.'
					: `The live stream could not be opened (HTTP ${response.status}).`;
		post({ type: 'error', generation: gen, code: `HTTP_${response.status}`, message });
		return;
	}

	const reader = response.body.getReader();
	const capacity = wasm.dz_input_capacity();
	try {
		for (;;) {
			const { done, value } = await reader.read();
			if (gen !== generation) return;
			if (done) break;
			for (let offset = 0; offset < value.length; offset += capacity) {
				const piece = value.subarray(offset, Math.min(offset + capacity, value.length));
				new Uint8Array(wasm.memory.buffer, wasm.dz_input(), capacity).set(piece);
				wasm.dz_push(piece.length);
			}
		}
	} catch {
		if (gen !== generation || controller.signal.aborted) return;
		post({ type: 'error', generation: gen, code: 'NETWORK_EOF', message: 'The live stream connection was lost.' });
		return;
	}
	wasm.dz_flush();
	post({ type: 'ended', generation: gen });
}

function stop() {
	abort?.abort();
	abort = null;
}

self.onmessage = (event: MessageEvent<ToWorker>) => {
	const message = event.data;
	switch (message.type) {
		case 'start':
			description = message.description;
			void start(message.generation, message.url, message.wasmUrl);
			break;
		case 'description':
			description = message.enabled;
			decoder?.dz_set_description(description);
			break;
		case 'stop':
			if (message.generation >= generation) {
				generation = message.generation;
				stop();
			}
			break;
		case 'recycle':
			if (spare.length < 8) spare.push(message.buffer);
			break;
	}
};
