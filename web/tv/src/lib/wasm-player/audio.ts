/**
 * Audio output and the playback clock. Each decoded chunk becomes an
 * AudioBuffer scheduled at the moment its PTS falls due, so reception gaps
 * become silence and timing never drifts. The schedule (audio-context time
 * against stream time) is the master clock the pictures follow while sound
 * is playing.
 *
 * Audio description is scheduled on the same timeline and mixed over the
 * main sound, which dips by the broadcaster's fade level while it speaks.
 *
 * Scheduled buffer sources work on plain-HTTP origins, unlike AudioWorklet,
 * which browsers only offer to secure (HTTPS or localhost) pages; DVBZig is
 * usually opened as http://<address>:6565 on the LAN.
 */

const TICKS = 90000;
/** How far ahead playback starts, so later chunks arrive in time. */
const LEAD_SECONDS = 0.3;
/** Never let sound fall further than this behind live. */
const MAX_AHEAD_SECONDS = 2;

export class AudioOut {
	private context: AudioContext | null = null;
	/** The main sound goes through this, so audio description can duck it. */
	private mainGain: GainNode | null = null;
	/** Context time at which the last description chunk ends. */
	private descriptionEnd = 0;
	/** Stream time `pts` plays at context time `at`. */
	private anchor: { pts: number; at: number } | null = null;
	/** Context time at which the last scheduled chunk ends. */
	private scheduledEnd = 0;
	private sources = new Set<AudioBufferSourceNode>();

	/** Create the audio context. Call from a user gesture where possible. */
	ensure() {
		if (!this.context) {
			this.context = new AudioContext({ latencyHint: 'playback' });
			this.mainGain = this.context.createGain();
			this.mainGain.connect(this.context.destination);
		}
		void this.resume();
	}

	resume(): Promise<void> {
		return this.context && this.context.state !== 'running' ? this.context.resume().catch(() => undefined) : Promise.resolve();
	}

	/** Audio is actually coming out (the browser allowed it to start). */
	get running(): boolean {
		return this.context?.state === 'running';
	}

	/** Play `channels` (one array per channel, same length) at `rate` from stream time `pts`. */
	push(channels: Float32Array[], rate: number, pts: number) {
		const context = this.context;
		if (!context || context.state !== 'running' || channels.length === 0) return;
		const frames = channels[0].length;
		if (frames === 0) return;
		const now = context.currentTime;

		let at = this.anchor ? this.anchor.at + (pts - this.anchor.pts) / TICKS : -1;
		if (!this.anchor || at < now + 0.02 || at > now + MAX_AHEAD_SECONDS) {
			// First chunk, ran dry, or far too much queued (the server sent a
			// burst): start a fresh schedule a little ahead of now.
			this.stopSources();
			at = now + LEAD_SECONDS;
			this.anchor = { pts, at };
			this.scheduledEnd = at;
		}
		// A late or repeated chunk would overlap what is already queued.
		if (at < this.scheduledEnd - 0.04) return;

		this.play(context, channels, rate, at, this.mainGain!);
		this.scheduledEnd = Math.max(this.scheduledEnd, at + frames / rate);
	}

	/**
	 * Mix an audio description chunk over the main sound at its PTS, lowering
	 * the main sound by the broadcaster's fade value (TS 101 154 annex E:
	 * 0 = unchanged, 0xff = silent, roughly 0.3 dB a step) while it plays.
	 */
	pushDescription(channels: Float32Array[], rate: number, pts: number, fade: number) {
		const context = this.context;
		if (!context || context.state !== 'running' || !this.anchor || channels.length === 0) return;
		const frames = channels[0].length;
		const at = this.anchor.at + (pts - this.anchor.pts) / TICKS;
		const end = at + frames / rate;
		if (at < context.currentTime + 0.01 || at > context.currentTime + MAX_AHEAD_SECONDS) return;
		if (at < this.descriptionEnd - 0.04) return;
		this.play(context, channels, rate, at, context.destination);
		this.descriptionEnd = end;
		const gain = this.mainGain!.gain;
		const level = fade >= 0xff ? 0 : Math.pow(10, (-0.3 * fade) / 20);
		gain.setTargetAtTime(level, at, 0.04);
		// Back to full once this chunk is over, unless the next one ducks again.
		gain.setTargetAtTime(1, end, 0.08);
	}

	private play(context: AudioContext, channels: Float32Array[], rate: number, at: number, to: AudioNode) {
		const frames = channels[0].length;
		const buffer = context.createBuffer(Math.min(2, channels.length) === 1 ? 1 : 2, frames, rate);
		buffer.copyToChannel(channels[0] as Float32Array<ArrayBuffer>, 0);
		if (buffer.numberOfChannels === 2) buffer.copyToChannel((channels[1] ?? channels[0]) as Float32Array<ArrayBuffer>, 1);
		const source = context.createBufferSource();
		source.buffer = buffer;
		source.connect(to);
		source.onended = () => this.sources.delete(source);
		source.start(at);
		this.sources.add(source);
	}

	reset() {
		this.stopSources();
		this.anchor = null;
		this.scheduledEnd = 0;
		this.descriptionEnd = 0;
		if (this.mainGain && this.context) {
			this.mainGain.gain.cancelScheduledValues(this.context.currentTime);
			this.mainGain.gain.setValueAtTime(1, this.context.currentTime);
		}
	}

	private stopSources() {
		for (const source of this.sources) {
			try {
				source.stop();
			} catch {
				// Already stopped.
			}
		}
		this.sources.clear();
	}

	/** The 90 kHz stream time now leaving the speakers, or null while no sound is playing. */
	clock(): number | null {
		const context = this.context;
		if (!context || !this.anchor || context.state !== 'running') return null;
		const latency = (context.outputLatency || 0) + (context.baseLatency || 0);
		const now = context.currentTime - latency;
		// Sound has run dry (lost audio packets, a stream without sound for a
		// while): stop being the clock, so the picture carries on in real
		// time instead of freezing on the last audio timestamp.
		if (now > this.scheduledEnd + 0.25) return null;
		const heard = Math.min(now, this.scheduledEnd);
		if (heard < this.anchor.at) return null;
		return this.anchor.pts + (heard - this.anchor.at) * TICKS;
	}
}

/** Split interleaved samples into stereo channel arrays (mono stays mono). */
export function deinterleave(pcm: Float32Array, channels: number): Float32Array[] {
	const frames = Math.floor(pcm.length / channels);
	const out = Array.from({ length: Math.min(channels, 2) }, () => new Float32Array(frames));
	for (let i = 0; i < frames; i++) {
		out[0][i] = pcm[i * channels];
		if (channels > 1) out[1][i] = pcm[i * channels + 1];
	}
	return out;
}
