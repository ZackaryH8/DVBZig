/**
 * Where DVBZig TV's pictures come from. A platform host (Android TV, the
 * Linux desktop shell) injects this bridge before the web application starts;
 * the UI then controls a native media player and draws its guide/OSD around
 * the host-owned video plane. In a plain browser the WebAssembly decoder in
 * ./wasm-player plays the transport stream itself instead.
 *
 * The bridge is deliberately small enough to implement in a Linux desktop
 * shell now and in an Enigma2 plugin later.  In particular, `setVideoRect`
 * is needed for receiver hardware where the video plane sits outside the web
 * renderer and cannot be positioned by CSS.
 */

import { isWasmPlaybackSupported, WasmBrowserPlayer } from './wasm-player/engine';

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
	/** How to bring up the on-screen keyboard in a text box, for example 'Press OK to type'. */
	keyboard?: string;
}

export type PlayerAvailability = 'available' | 'unavailable' | 'incompatible';
export type PlayerBackend = 'native' | 'browser' | 'none';

/** An app host's own version, and whether a newer one is available. */
export interface HostUpdateState {
	/** False when this build of the app cannot update itself. */
	enabled: boolean;
	version: string;
	automatic: boolean;
	status: 'idle' | 'checking' | 'downloading' | 'ready' | 'installing' | 'current' | 'error';
	/** Percentage, while downloading. */
	progress: number;
	/** The app installs updates itself when it is not on screen, without asking. */
	installsQuietly: boolean;
	/** The version that is downloaded and ready to install. */
	available?: string;
	message?: string;
}

export interface HostAppUpdates {
	check(): void;
	install(): void;
	setAutomatic(enabled: boolean): void;
	/** Calls back with the current state straight away, then on every change. */
	subscribe(listener: (state: HostUpdateState) => void): () => void;
}

export interface DvbzigTVHostBridge {
	protocolVersion: number;
	capabilities: HostPlayerCapabilities;
	play(request: PlaybackRequest): Promise<void> | void;
	stop(): Promise<void> | void;
	setVideoRect?(rect: VideoRect): Promise<void> | void;
	/** Optional: present when `capabilities.subtitles` is true. */
	setSubtitles?(enabled: boolean): Promise<void> | void;
	/** Optional: present when `capabilities.audioTracks` is true. */
	setAudioDescription?(enabled: boolean): Promise<void> | void;
	/** Optional: an app host's own screen for choosing the DVBZig server. */
	openHostSettings?(): Promise<void> | void;
	/**
	 * Optional: a viewer is signed in and can watch. An app host that is
	 * setting up keeps this server as its default from now on.
	 */
	signedIn?(): Promise<void> | void;
	/** Optional: an app host that can update itself. */
	appUpdates?: HostAppUpdates;
	subscribe(listener: (event: PlaybackEvent) => void): (() => void) | void;
}

declare global {
	interface Window {
		dvbzigTV?: DvbzigTVHostBridge;
	}
}

export interface HostPlayer {
	readonly backend: PlayerBackend;
	readonly availability: PlayerAvailability;
	readonly capabilities: HostPlayerCapabilities | null;
	play(request: PlaybackRequest): Promise<void>;
	stop(): Promise<void>;
	setVideoRect(rect: VideoRect): Promise<void>;
	setSubtitles(enabled: boolean): Promise<void>;
	subscribe(listener: (event: PlaybackEvent) => void): () => void;
	/** Browser backend only: the canvas the picture is drawn on, and one above it for subtitles. */
	attachCanvas?(canvas: HTMLCanvasElement | null, overlay?: HTMLCanvasElement | null): void;
	/** Optional: mix in (or play) the audio description track. Present when `capabilities.audioTracks` is true. */
	setAudioDescription?(enabled: boolean): Promise<void>;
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
	readonly backend: PlayerBackend = 'none';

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
		throw new Error('This browser cannot run the DVBZig decoder (it needs WebAssembly, WebGL and Web Audio).');
	}

	async stop(): Promise<void> {
		// No playback backend is available.
	}

	async setVideoRect(_: VideoRect): Promise<void> {
		// No hardware plane is available.
	}

	async setSubtitles(_: boolean): Promise<void> {
		// No playback backend is available.
	}

	subscribe(_: (event: PlaybackEvent) => void): () => void {
		return () => undefined;
	}
}

class NativeHostPlayer implements HostPlayer {
	readonly backend: PlayerBackend = 'native';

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

	async setAudioDescription(enabled: boolean): Promise<void> {
		await this.requireBridge().setAudioDescription?.(enabled);
	}

	subscribe(listener: (event: PlaybackEvent) => void): () => void {
		const stop = this.requireBridge().subscribe(listener);
		return typeof stop === 'function' ? stop : () => undefined;
	}
}

/**
 * Obtain the normalised player facade once at application start.
 * 1. Compatible native DVBZig host bridge -> NativeHostPlayer
 * 2. Browser that can run the WebAssembly decoder -> WasmBrowserPlayer
 * 3. Otherwise -> BrowserFallbackPlayer (unsupported)
 */
export function getHostPlayer(): HostPlayer {
	if (detectHostPlayer() === 'available') return new NativeHostPlayer();
	if (isWasmPlaybackSupported()) return new WasmBrowserPlayer();
	return new BrowserFallbackPlayer();
}
