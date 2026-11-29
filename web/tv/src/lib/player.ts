/**
 * DVBZig TV never owns a decoder.  A platform host injects this bridge before
 * the web application starts; the UI then controls a native media player and
 * draws its guide/OSD around the host-owned video plane.
 *
 * The bridge is deliberately small enough to implement in a Linux desktop
 * shell now and in an Enigma2 plugin later.  In particular, `setVideoRect`
 * is needed for receiver hardware where the video plane sits outside the web
 * renderer and cannot be positioned by CSS.
 */

export const HOST_PLAYER_PROTOCOL_VERSION = 1;

export type PlaybackState =
	| 'idle'
	| 'tuning'
	| 'playing'
	| 'buffering'
	| 'paused'
	| 'ended'
	| 'error';

export interface PlaybackRequest {
	channelId: string;
	channelName: string;
	streamUrl: string;
}

export interface PlaybackError {
	message: string;
	code?: string;
}

export interface PlaybackEvent {
	state: PlaybackState;
	request?: PlaybackRequest;
	error?: PlaybackError;
}

export interface VideoRect {
	x: number;
	y: number;
	width: number;
	height: number;
	visible: boolean;
}

export interface VideoPlaneCapabilities {
	/** Whether the host can display native video at all. */
	present: boolean;
	/** Whether the host can position a hardware plane independently of the web view. */
	positionable: boolean;
	/** Whether the host can keep video active while the guide is open. */
	background: boolean;
}

export interface HostPlayerCapabilities {
	platform: string;
	videoPlane: VideoPlaneCapabilities;
	pip: boolean;
	audioTracks: boolean;
	subtitles: boolean;
	/**
	 * Optional: what the host's remote really has. A remote without GUIDE,
	 * HOME, colour or INFO keys says how to reach them instead, for example
	 * `{ guide: 'Hold OK', home: 'Hold BACK', colourKeys: false, infoKey: false }`.
	 * Absent means a full receiver remote or a keyboard.
	 */
	remote?: HostRemote;
}

export interface HostRemote {
	guide?: string;
	home?: string;
	colourKeys?: boolean;
	infoKey?: boolean;
}

export type PlayerAvailability = 'available' | 'unavailable' | 'incompatible';

export interface DvbzigTVHostBridge {
	protocolVersion: number;
	capabilities: HostPlayerCapabilities;
	play(request: PlaybackRequest): Promise<void> | void;
	stop(): Promise<void> | void;
	setVideoRect?(rect: VideoRect): Promise<void> | void;
	/** Optional: present when `capabilities.subtitles` is true. */
	setSubtitles?(enabled: boolean): Promise<void> | void;
	/** Optional: an app host's own screen for choosing the DVBZig server. */
	openHostSettings?(): Promise<void> | void;
	subscribe(listener: (event: PlaybackEvent) => void): (() => void) | void;
}

declare global {
	interface Window {
		dvbzigTV?: DvbzigTVHostBridge;
	}
}

export interface HostPlayer {
	readonly availability: PlayerAvailability;
	readonly capabilities: HostPlayerCapabilities | null;
	play(request: PlaybackRequest): Promise<void>;
	stop(): Promise<void>;
	setVideoRect(rect: VideoRect): Promise<void>;
	setSubtitles(enabled: boolean): Promise<void>;
	subscribe(listener: (event: PlaybackEvent) => void): () => void;
}

const unavailableCapabilities: HostPlayerCapabilities = {
	platform: 'browser',
	videoPlane: { present: false, positionable: false, background: false },
	pip: false,
	audioTracks: false,
	subtitles: false,
};

function bridge(): DvbzigTVHostBridge | undefined {
	if (typeof window === 'undefined') return undefined;
	return window.dvbzigTV;
}

export function detectHostPlayer(): PlayerAvailability {
	const found = bridge();
	if (!found) return 'unavailable';
	return found.protocolVersion === HOST_PLAYER_PROTOCOL_VERSION
		? 'available'
		: 'incompatible';
}

class BrowserFallbackPlayer implements HostPlayer {
	get availability(): PlayerAvailability {
		return detectHostPlayer();
	}

	get capabilities(): HostPlayerCapabilities | null {
		return this.availability === 'available' ? bridge()?.capabilities ?? null : unavailableCapabilities;
	}

	async play(_: PlaybackRequest): Promise<void> {
		const state = this.availability;
		if (state === 'incompatible') {
			throw new Error('This DVBZig TV host uses an incompatible player bridge.');
		}
		throw new Error('No DVBZig TV player app is attached to this page.');
	}

	async stop(): Promise<void> {
		// A browser fallback cannot own a native playback session.
	}

	async setVideoRect(_: VideoRect): Promise<void> {
		// A browser fallback has no hardware plane to position.
	}

	async setSubtitles(_: boolean): Promise<void> {
		// Nothing is playing in a plain browser.
	}

	subscribe(_: (event: PlaybackEvent) => void): () => void {
		return () => undefined;
	}
}

class NativeHostPlayer implements HostPlayer {
	get availability(): PlayerAvailability {
		return detectHostPlayer();
	}

	get capabilities(): HostPlayerCapabilities | null {
		return bridge()?.capabilities ?? null;
	}

	private requireBridge(): DvbzigTVHostBridge {
		const found = bridge();
		if (!found) throw new Error('No DVBZig TV player app is attached to this page.');
		if (found.protocolVersion !== HOST_PLAYER_PROTOCOL_VERSION) {
			throw new Error('This DVBZig TV host uses an incompatible player bridge.');
		}
		return found;
	}

	async play(request: PlaybackRequest): Promise<void> {
		await this.requireBridge().play(request);
	}

	async stop(): Promise<void> {
		await this.requireBridge().stop();
	}

	async setVideoRect(rect: VideoRect): Promise<void> {
		await this.requireBridge().setVideoRect?.(rect);
	}

	async setSubtitles(enabled: boolean): Promise<void> {
		await this.requireBridge().setSubtitles?.(enabled);
	}

	subscribe(listener: (event: PlaybackEvent) => void): () => void {
		const stop = this.requireBridge().subscribe(listener);
		return typeof stop === 'function' ? stop : () => undefined;
	}
}

/**
 * Obtain the normalised player facade once at application start.  Linux hosts
 * inject `window.dvbzigTV` before loading `/tv/`; an ordinary browser receives
 * a safe, explicit unavailable state instead of an attempted TS decode.
 */
export function getHostPlayer(): HostPlayer {
	return detectHostPlayer() === 'available'
		? new NativeHostPlayer()
		: new BrowserFallbackPlayer();
}
