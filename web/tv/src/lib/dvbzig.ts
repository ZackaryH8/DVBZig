/**
 * The TV client deliberately talks only to the viewer-safe part of DVBZig's
 * existing API.  Keep this small: the operations console owns tuners, scans,
 * users, and settings; a living-room client only needs identity, the resolved
 * lineup, guide data, and a service stream URL.
 */

export type Role = 'admin' | 'viewer';

export interface CurrentUser {
	username: string;
	role: Role;
	must_change_password: boolean;
}

export interface Channel {
	id: string;
	multiplex_id: string;
	logical_channel_number: number | null;
	name: string;
	provider: string;
	service_type: number | null;
	multiplex_name: string;
	transmitter_site: string;
	frequency_hz: number;
	delivery_system: string;
	last_seen_at: string;
	is_preferred_region: boolean;
	is_stale?: boolean;
	broadcast_visible?: boolean;
	is_hidden?: boolean;
	/** Where this channel's logo is served, or null when it has none. */
	logo_url?: string | null;
}

export interface LineupEntry {
	channel_id: string;
	logical_channel_number: number;
	name: string;
	multiplex_name: string;
	transmitter_site: string;
	frequency_hz: number;
	variant_count: number;
	is_preferred_region: boolean;
}

export interface Programme {
	id: string;
	source_id: string;
	channel_id: string;
	channel_name: string;
	logical_channel_number: number | null;
	event_id: number | null;
	start_at: string;
	end_at: string;
	title: string;
	subtitle: string;
	description: string;
	categories: string[];
	has_subtitles: boolean;
	has_audio_description: boolean;
}

export class ViewerApiError extends Error {
	constructor(public readonly status: number, message: string) {
		super(message);
	}
}

const V1 = '/api/v1';

export const SESSION_ENDED_EVENT = 'dvbzig-tv-session-ended';

async function request<T>(path: string, init?: RequestInit): Promise<T> {
	const response = await fetch(path, {
		credentials: 'same-origin',
		headers: { 'Content-Type': 'application/json', ...init?.headers },
		...init,
	});
	if (!response.ok) {
		// A session that ends mid-way (expiry, sign-out elsewhere) sends the
		// TV back to its sign-in screen instead of failing quietly.
		if (response.status === 401 && !path.endsWith('/me') && !path.endsWith('/auth/login')) {
			window.dispatchEvent(new Event(SESSION_ENDED_EVENT));
		}
		const payload = (await response.json().catch(() => null)) as {
			error?: string;
		} | null;
		throw new ViewerApiError(
			response.status,
			payload?.error ?? `Request failed (${response.status})`,
		);
	}
	if (response.status === 204) return undefined as T;
	return response.json() as Promise<T>;
}

/**
 * The guide endpoint intentionally accepts the database's canonical
 * second-precision RFC3339 UTC form only. `Date#toISOString()` includes
 * milliseconds, so normalise the browser value before placing it in a query.
 */
export function rfc3339Utc(date: Date) {
	return date.toISOString().replace(/\.\d{3}Z$/, 'Z');
}

export const viewerApi = {
	me: () => request<CurrentUser>(`${V1}/me`),
	login: (username: string, password: string) =>
		request<void>(`${V1}/auth/login`, {
			method: 'POST',
			body: JSON.stringify({ username, password }),
		}),
	logout: () => request<void>(`${V1}/auth/logout`, { method: 'POST' }),
	streamNotice: (viewer: string) => request<{ ended: boolean; message: string }>(`${V1}/streams/notices/${viewer}`),
	channels: () => request<{ channels: Channel[] }>(`${V1}/channels`),
	lineup: () => request<{ channels: LineupEntry[] }>(`${V1}/lineup`),
	guide: (from: Date, to: Date) =>
		request<{ programmes: Programme[] }>(
			`${V1}/guide?${new URLSearchParams({
				from: rfc3339Utc(from),
				to: rfc3339Utc(to),
			})}`,
		),
};

/** Names one tune, so the server can be asked why its stream stopped. */
export function newViewerToken() {
	// Not randomUUID: that needs HTTPS, and the TV app often runs over HTTP.
	return Array.from(crypto.getRandomValues(new Uint8Array(16)), (byte) => byte.toString(16).padStart(2, '0')).join('');
}

export function streamUrl(channelId: string, viewer: string) {
	return new URL(
		`${V1}/channels/${encodeURIComponent(channelId)}/stream?viewer=${viewer}`,
		window.location.origin,
	).href;
}
