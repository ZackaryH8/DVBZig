/**
 * Everything the receiver UI shares: who is signed in, the channel list, what
 * is playing, the guide data, favourites, reminders and preferences. Views read
 * `rx` and call the functions here; they never talk to the API directly.
 */
import {
	chunkIndex,
	genreOf,
	mergeInto,
	radio,
	television,
	CHUNK_MS,
	HOUR,
	MINUTE,
	type Entry,
} from '../../../src/lib/guide-grid';
import { isUnreachable, newViewerToken, SESSION_ENDED_EVENT, streamUrl, viewerApi, ViewerApiError, type Channel, type CurrentUser } from './dvbzig';
import { getHostPlayer, type PlaybackEvent, type PlaybackState } from './player';
import { tvTime } from './time';

export type Surface = 'live' | 'guide' | 'menu' | 'planner' | 'search' | 'settings' | 'info';

export interface Reminder {
	programmeId: string;
	channelId: string;
	title: string;
	start: number;
	end: number;
	notified?: boolean;
}

export interface Preferences {
	/// How long the channel banner stays up after zapping.
	bannerSeconds: number;
	clock24: boolean;
	subtitles: boolean;
	/// Mix in the spoken description of what is on screen, when a programme has it.
	audioDescription: boolean;
	/// The look: DVBZig's own (standard), the 2014-era box (classic, shown as
	/// "Slyk") or the newer glass (q, shown as "Slyk Q").
	theme: Theme;
}

export type Theme = 'standard' | 'classic' | 'q';
/// The keys are stored on each TV, so they outlive the names shown.
export const themes: { key: Theme; label: string }[] = [
	{ key: 'standard', label: 'Standard' },
	{ key: 'classic', label: 'Slyk' },
	{ key: 'q', label: 'Slyk Q' },
];

export interface AlertAction {
	label: string;
	run: () => void;
}

/// A receiver-style pop-up: a title, a sentence and a short list of choices.
export interface Alert {
	title: string;
	body: string;
	actions: AlertAction[];
	/// Which action starts highlighted; the safe choice for anything drastic.
	initial?: number;
}

export interface InfoTarget {
	channel: Channel;
	entry: Entry;
}

export const player = getHostPlayer();
/// A host app is attached and draws native video behind the page.
export const nativeVideo = player.backend === 'native' && player.availability === 'available' && Boolean(player.capabilities?.videoPlane.present);
/// The browser itself decodes live MPEG-TS with the WebAssembly player.
export const browserVideo = player.backend === 'browser' && player.availability === 'available';
/// Either a native host or the browser player can play live television.
export const videoSupported = nativeVideo || browserVideo;
/// Live TV can also be shown in the guide and menu mini TV.
export const pipVideo = (nativeVideo && Boolean(player.capabilities?.videoPlane.positionable)) || browserVideo;
/** How the attached remote reaches GUIDE/HOME, and whether it has colour and INFO keys. */
export const hostRemote = {
	colourKeys: true,
	infoKey: true,
	...(nativeVideo ? player.capabilities?.remote : undefined),
};
export const hostSubtitles = videoSupported && Boolean(player.capabilities?.subtitles);
/** The app host has its own screen for choosing another DVBZig server. */
export const hostServerPicker = nativeVideo && typeof window.dvbzigTV?.openHostSettings === 'function';

/**
 * The app host is setting up: this server was just picked and is not its
 * default until someone signs in (step 2 of 2; step 1 is the host's own
 * server list).
 */
export const pairing = hostServerPicker && new URLSearchParams(window.location.search).has('pairing');

export function openServerPicker() {
	if (hostServerPicker) void Promise.resolve(window.dvbzigTV?.openHostSettings?.()).catch(() => undefined);
}
/** The player can mix in audio description. */
export const hostAudioDescription = videoSupported && Boolean(player.capabilities?.audioTracks) && typeof player.setAudioDescription === 'function';

const defaultPrefs: Preferences = { bannerSeconds: 5, clock24: false, subtitles: false, audioDescription: false, theme: 'standard' };

export const rx = $state({
	user: null as CurrentUser | null,
	booting: true,
	signInError: '',
	channels: [] as Channel[],
	catalogueLoaded: false,
	catalogueError: '',
	current: null as Channel | null,
	/// The channel watched before this one, for BACK on live TV.
	previous: null as Channel | null,
	playback: 'idle' as PlaybackState,
	playbackError: '',
	/// An administrator ended the stream, rather than playback failing.
	endedByAdmin: false,
	surface: 'live' as Surface,
	/// Where Back goes from the programme-info page.
	infoReturn: 'guide' as Surface,
	info: null as InfoTarget | null,
	guideCategory: 'all',
	favourites: [] as string[],
	reminders: [] as Reminder[],
	prefs: { ...defaultPrefs } as Preferences,
	now: Date.now(),
	toast: '',
	alert: null as Alert | null,
	/// The element the native video should fill. Null means full screen.
	videoTarget: null as HTMLElement | null,
	/// Whether DVBZig is answering. While it is not, what is on screen stays
	/// and the TV keeps trying by itself.
	link: {
		down: false,
		/// An attempt to reach DVBZig is on its way.
		trying: false,
		/// Seconds until the next attempt.
		retryIn: 0,
		/// The TV itself has no network connection.
		offline: typeof navigator !== 'undefined' && navigator.onLine === false,
		/// A proxy's status code, when one answered for DVBZig.
		status: 0,
	},
});

// ---- persistence -------------------------------------------------------

const KEYS = {
	favourites: 'dvbzig-tv:favourites',
	lastChannel: 'dvbzig-tv:last-channel',
	reminders: 'dvbzig-tv:reminders',
	prefs: 'dvbzig-tv:preferences',
	username: 'dvbzig-tv:username',
};

function read<T>(key: string, fallback: T): T {
	try {
		const raw = localStorage.getItem(key);
		return raw === null ? fallback : (JSON.parse(raw) as T);
	} catch {
		return fallback;
	}
}

function write(key: string, value: unknown) {
	try {
		localStorage.setItem(key, JSON.stringify(value));
	} catch {
		// Storage is a convenience; the receiver still works without it.
	}
}

export function restoreLocalState() {
	const favourites = read<unknown>(KEYS.favourites, []);
	rx.favourites = Array.isArray(favourites) ? favourites.filter((item): item is string => typeof item === 'string') : [];
	const reminders = read<unknown>(KEYS.reminders, []);
	rx.reminders = Array.isArray(reminders)
		? reminders.filter((item): item is Reminder => Boolean(item && typeof item === 'object' && 'programmeId' in item))
		: [];
	rx.prefs = { ...defaultPrefs, ...read<Partial<Preferences>>(KEYS.prefs, {}) };
	if (!themes.some((item) => item.key === rx.prefs.theme)) rx.prefs.theme = defaultPrefs.theme;
}

export const lastUsername = () => read<string>(KEYS.username, '');

export function setPreference<K extends keyof Preferences>(key: K, value: Preferences[K]) {
	rx.prefs[key] = value;
	write(KEYS.prefs, rx.prefs);
	if (key === 'subtitles' && hostSubtitles) void player.setSubtitles(Boolean(value)).catch(() => undefined);
	if (key === 'audioDescription' && hostAudioDescription) void player.setAudioDescription?.(Boolean(value))?.catch(() => undefined);
}

// ---- messages ----------------------------------------------------------

let toastTimer: ReturnType<typeof setTimeout> | undefined;

export function say(message: string, seconds = 3.5) {
	rx.toast = message;
	if (toastTimer) clearTimeout(toastTimer);
	toastTimer = setTimeout(() => {
		if (rx.toast === message) rx.toast = '';
	}, seconds * 1000);
}

export function showAlert(alert: Alert) {
	rx.alert = alert;
}

export const clock = (at: number) => tvTime(at, rx.prefs.clock24);

// ---- channels ----------------------------------------------------------

export const isRadio = (channel: Channel) => radio.has(channel.service_type ?? -1);
export const isHd = (channel: Channel) => channel.service_type === 0x19 || channel.service_type === 0x11 || /\bHD\b/.test(channel.name);
export const isFavourite = (channel: Channel | null | undefined) => Boolean(channel && rx.favourites.includes(channel.id));

function byNumber(left: Channel, right: Channel) {
	const a = left.logical_channel_number;
	const b = right.logical_channel_number;
	if (a === null && b === null) return left.name.localeCompare(right.name);
	if (a === null) return 1;
	if (b === null) return -1;
	return a - b || left.name.localeCompare(right.name);
}

const usable = (channel: Channel) => !channel.is_hidden && !channel.is_stale && channel.broadcast_visible !== false;

/// The published television lineup (what Plex sees) plus the radio services
/// the same aerial receives, one service per channel number.
async function loadCatalogue() {
	rx.catalogueError = '';
	try {
		const [{ channels: discovered }, { channels: lineup }] = await Promise.all([viewerApi.channels(), viewerApi.lineup()]);
		const byId = new Map(discovered.map((channel) => [channel.id, channel]));
		let tv: Channel[] = [];
		for (const entry of lineup) {
			const channel = byId.get(entry.channel_id);
			if (channel) tv.push({ ...channel, logical_channel_number: entry.logical_channel_number });
		}
		if (!tv.length) tv = discovered.filter((channel) => television.has(channel.service_type ?? -1) && usable(channel));
		const taken = new Set(tv.map((channel) => channel.logical_channel_number));
		const radioByNumber = new Map<number, Channel>();
		for (const channel of discovered) {
			const number = channel.logical_channel_number;
			if (!isRadio(channel) || !usable(channel) || number === null || taken.has(number)) continue;
			const existing = radioByNumber.get(number);
			if (!existing || (channel.is_preferred_region && !existing.is_preferred_region)) radioByNumber.set(number, channel);
		}
		rx.channels = [...tv, ...radioByNumber.values()].sort(byNumber);
		rx.catalogueLoaded = true;
		const saved = read<string>(KEYS.lastChannel, '');
		rx.current = rx.channels.find((channel) => channel.id === saved) ?? rx.channels.find((channel) => !isRadio(channel)) ?? null;
		void guide.ensure(Date.now() - HOUR, Date.now() + 3 * HOUR);
		if (rx.current) void tune(rx.current, { quiet: true });
	} catch (error) {
		if (isUnreachable(error)) lostConnection(error);
		else rx.catalogueError = error instanceof Error ? error.message : 'Unable to load your channels.';
	}
}

export const retryCatalogue = loadCatalogue;

export function channelByNumber(number: number) {
	return rx.channels.find((channel) => channel.logical_channel_number === number) ?? null;
}

export function channelById(id: string) {
	return rx.channels.find((channel) => channel.id === id) ?? null;
}

export function neighbour(channel: Channel | null, offset: number, list = rx.channels) {
	if (!list.length) return null;
	const index = Math.max(0, list.findIndex((item) => item.id === channel?.id));
	return list[(index + offset + list.length * 4) % list.length];
}

export function toggleFavourite(channel: Channel | null | undefined) {
	if (!channel) return;
	if (rx.favourites.includes(channel.id)) {
		rx.favourites = rx.favourites.filter((id) => id !== channel.id);
		say(`${channel.name} removed from Favourites`);
	} else {
		rx.favourites = [...rx.favourites, channel.id];
		say(`${channel.name} added to Favourites`);
	}
	write(KEYS.favourites, rx.favourites);
}

// ---- playback ----------------------------------------------------------

let tuneGeneration = 0;
/// The token in the current stream's URL.
let viewer = '';

export async function tune(channel: Channel | null, options: { quiet?: boolean } = {}) {
	if (!channel) return;
	const generation = ++tuneGeneration;
	if (rx.current && rx.current.id !== channel.id) rx.previous = rx.current;
	rx.current = channel;
	write(KEYS.lastChannel, channel.id);
	rx.playbackError = '';
	rx.endedByAdmin = false;
	viewer = newViewerToken();
	if (!videoSupported) {
		void player.stop().catch(() => undefined);
		rx.playback = 'idle';
		return;
	}
	rx.playback = 'tuning';
	try {
		if (hostAudioDescription) void player.setAudioDescription?.(rx.prefs.audioDescription)?.catch(() => undefined);
		await player.play({ channelId: channel.id, channelName: channel.name, streamUrl: streamUrl(channel.id, viewer) });
		if (generation !== tuneGeneration) return;
		if (rx.prefs.subtitles && hostSubtitles) await player.setSubtitles(true);
	} catch (error) {
		if (generation !== tuneGeneration) return;
		rx.playback = 'error';
		rx.playbackError = error instanceof Error ? error.message : 'This channel could not be played.';
		if (!options.quiet) say(rx.playbackError);
	}
}

/// What the player reports. A live stream has no natural end, so one that
/// "ends" (as native hosts report it) is shown as stopped, like a failure.
export function playbackEvent(event: PlaybackEvent) {
	if (event.request && rx.current && event.request.channelId !== rx.current.id) return;
	const stopped = event.state === 'ended' || event.state === 'error';
	rx.playback = stopped ? 'error' : event.state;
	rx.playbackError = event.error?.message ?? (stopped ? 'The live stream ended.' : '');
	rx.endedByAdmin = false;
	if (stopped) void explainEnd();
}

/// Ask whether an administrator ended the stream that just stopped.
async function explainEnd() {
	const generation = tuneGeneration;
	if (!viewer || !rx.user) return;
	const notice = await viewerApi.streamNotice(viewer).catch((error: unknown) => {
		// The stream stopped because DVBZig went away: say so, and pick the
		// channel up again when it is back.
		if (isUnreachable(error) && generation === tuneGeneration) lostConnection(error);
		return null;
	});
	// The viewer may have changed channel while this was on its way.
	if (!notice?.ended || generation !== tuneGeneration || rx.playback !== 'error') return;
	rx.endedByAdmin = true;
	rx.playbackError = notice.message || 'An administrator ended this stream.';
	// Radio and the other pages have no "No picture" panel to show it on.
	if (rx.surface !== 'live' || (rx.current && isRadio(rx.current))) say(rx.playbackError, 10);
}

export function watch(channel: Channel | null) {
	if (!channel) return;
	rx.surface = 'live';
	if (channel.id !== rx.current?.id || rx.playback === 'error' || rx.playback === 'idle' || rx.playback === 'ended') void tune(channel);
}

// ---- guide data --------------------------------------------------------

/// Guide data is fetched in fixed chunks (see guide-grid.ts) and merged into
/// one per-channel list. `version` makes reads reactive: anything that calls
/// `entries()` inside a template or $derived re-runs when new data arrives.
class GuideData {
	version = $state(0);
	pending = $state(0);
	#store = new Map<string, Entry[]>();
	#known = new Set<string>();
	#loaded = new Map<number, number>();
	#inflight = new Map<number, Promise<void>>();
	#running = 0;
	#waiting: (() => void)[] = [];

	entries(channelId: string): Entry[] {
		void this.version;
		return this.#store.get(channelId) ?? [];
	}

	at(channelId: string, at: number): Entry | null {
		return this.entries(channelId).find((entry) => at >= entry.from && at < entry.to) ?? null;
	}

	/// The programme on at `at` followed by the next ones, `count` in all.
	upcoming(channelId: string, at: number, count: number): Entry[] {
		return this.entries(channelId).filter((entry) => entry.to > at).slice(0, count);
	}

	isLoaded(at: number) {
		void this.version;
		return this.#loaded.has(chunkIndex(at));
	}

	ensure(from: number, to: number): Promise<void> {
		const jobs: Promise<void>[] = [];
		for (let index = chunkIndex(from); index <= chunkIndex(to - 1); index += 1) jobs.push(this.#load(index));
		return Promise.all(jobs).then(() => undefined);
	}

	/// Forget chunks around now older than `maxAge`, so a long-running TV picks
	/// up guide refreshes and late schedule changes.
	expireAround(now: number, maxAge: number) {
		for (const [index, loadedAt] of this.#loaded) {
			if (index >= chunkIndex(now) - 1 && index <= chunkIndex(now) + 2 && now - loadedAt > maxAge) this.#loaded.delete(index);
		}
		void this.ensure(now - HOUR, now + 3 * HOUR);
	}

	clear() {
		this.#store.clear();
		this.#known.clear();
		this.#loaded.clear();
		this.version += 1;
	}

	/// Every programme loaded so far, for search.
	*all(): Generator<{ channelId: string; entry: Entry }> {
		void this.version;
		for (const [channelId, entries] of this.#store) for (const entry of entries) yield { channelId, entry };
	}

	#load(index: number): Promise<void> {
		if (this.#loaded.has(index)) return Promise.resolve();
		const existing = this.#inflight.get(index);
		if (existing) return existing;
		const job = this.#slot(async () => {
			this.pending += 1;
			try {
				const { programmes } = await viewerApi.guide(new Date(index * CHUNK_MS), new Date((index + 1) * CHUNK_MS));
				if (mergeInto(this.#store, this.#known, programmes)) this.version += 1;
				this.#loaded.set(index, Date.now());
			} catch (error) {
				// A missing chunk reads as "No information" and is retried later.
				if (isUnreachable(error)) lostConnection(error);
			} finally {
				this.pending -= 1;
			}
		}).finally(() => this.#inflight.delete(index));
		this.#inflight.set(index, job);
		return job;
	}

	/// At most three guide requests at a time; a TV box has a small budget.
	async #slot(task: () => Promise<void>) {
		while (this.#running >= 3) await new Promise<void>((resolve) => this.#waiting.push(resolve));
		this.#running += 1;
		try {
			await task();
		} finally {
			this.#running -= 1;
			this.#waiting.shift()?.();
		}
	}
}

export const guide = new GuideData();

// ---- guide categories --------------------------------------------------

export interface Category {
	key: string;
	label: string;
	blurb: string;
	tones?: string[];
}

/// DVB SI has no channel genre, so the genre tabs ask what a service mostly
/// broadcasts across the guide loaded so far.
export const categories: Category[] = [
	{ key: 'all', label: 'All Channels', blurb: 'Every channel from your aerial, in channel-number order. Look around to see what is on over the next week.' },
	{ key: 'hd', label: 'HD', blurb: 'Channels broadcast in high definition.' },
	{ key: 'favourites', label: 'Favourites', blurb: 'The channels you have marked with the green button.' },
	{ key: 'entertainment', label: 'Entertainment', tones: ['show', 'music', 'leisure', 'special'], blurb: 'Channels that mostly show entertainment, music and leisure.' },
	{ key: 'movies', label: 'Movies', tones: ['drama'], blurb: 'Channels that mostly show films and drama.' },
	{ key: 'lifestyle', label: 'Lifestyle', tones: ['learning', 'society', 'arts'], blurb: 'Factual, documentary, arts and lifestyle channels.' },
	{ key: 'news', label: 'News', tones: ['news'], blurb: 'News and current affairs.' },
	{ key: 'sports', label: 'Sports', tones: ['sport'], blurb: 'Channels that mostly show sport.' },
	{ key: 'kids', label: 'Kids', tones: ['kids'], blurb: "Children's channels." },
	{ key: 'radio', label: 'Radio', blurb: 'Radio stations from your aerial.' },
];

let toneVersion = -1;
const toneCache = new Map<string, string>();

function toneOf(channel: Channel) {
	if (toneVersion !== guide.version) {
		toneCache.clear();
		toneVersion = guide.version;
	}
	const cached = toneCache.get(channel.id);
	if (cached !== undefined) return cached;
	const counts = new Map<string, number>();
	for (const entry of guide.entries(channel.id)) {
		const genre = genreOf(entry.programme);
		if (genre) counts.set(genre.tone, (counts.get(genre.tone) ?? 0) + (entry.to - entry.from));
	}
	let best = '';
	let most = 0;
	for (const [tone, weight] of counts) if (weight > most) [best, most] = [tone, weight];
	toneCache.set(channel.id, best);
	return best;
}

export function channelsIn(key: string): Channel[] {
	const category = categories.find((item) => item.key === key) ?? categories[0];
	switch (category.key) {
		case 'all':
			return rx.channels;
		case 'hd':
			return rx.channels.filter((channel) => !isRadio(channel) && isHd(channel));
		case 'favourites':
			return rx.channels.filter((channel) => rx.favourites.includes(channel.id));
		case 'radio':
			return rx.channels.filter(isRadio);
		default:
			return rx.channels.filter((channel) => !isRadio(channel) && (category.tones ?? []).includes(toneOf(channel)));
	}
}

// ---- reminders ---------------------------------------------------------

export const hasReminder = (programmeId: string | undefined) => Boolean(programmeId && rx.reminders.some((item) => item.programmeId === programmeId));

export function toggleReminder(channel: Channel, entry: Entry) {
	const id = entry.programme.id;
	if (hasReminder(id)) {
		rx.reminders = rx.reminders.filter((item) => item.programmeId !== id);
		say(`Reminder cancelled for ${entry.programme.title}`);
	} else if (entry.from <= Date.now()) {
		say(`${entry.programme.title} has already started`);
		return;
	} else {
		rx.reminders = [...rx.reminders, { programmeId: id, channelId: channel.id, title: entry.programme.title, start: entry.from, end: entry.to }].sort((a, b) => a.start - b.start);
		say(`Reminder set: ${entry.programme.title}, ${clock(entry.from)} on ${channel.name}`);
	}
	write(KEYS.reminders, rx.reminders);
}

export function removeReminder(programmeId: string) {
	rx.reminders = rx.reminders.filter((item) => item.programmeId !== programmeId);
	write(KEYS.reminders, rx.reminders);
}

function checkReminders(now: number) {
	let changed = false;
	const kept: Reminder[] = [];
	for (const reminder of rx.reminders) {
		if (reminder.end <= now) {
			changed = true;
			continue;
		}
		if (!reminder.notified && reminder.start - now <= MINUTE) {
			reminder.notified = true;
			changed = true;
			const channel = channelById(reminder.channelId);
			showAlert({
				title: 'Reminder',
				body: `${reminder.title} ${reminder.start > now ? 'starts at' : 'started at'} ${clock(reminder.start)}${channel ? ` on ${channel.logical_channel_number ?? ''} ${channel.name}` : ''}.`,
				actions: [
					...(channel ? [{ label: 'Watch now', run: () => watch(channel) }] : []),
					{ label: 'Dismiss', run: () => undefined },
				],
			});
		}
		kept.push(reminder);
	}
	if (changed) {
		rx.reminders = kept;
		write(KEYS.reminders, kept);
	}
}

// ---- session -----------------------------------------------------------

let ticker: ReturnType<typeof setInterval> | undefined;
let lastExpiry = Date.now();

function startTicking() {
	if (ticker) return;
	ticker = setInterval(() => {
		const now = Date.now();
		rx.now = now;
		checkReminders(now);
		if (now - lastExpiry > 10 * MINUTE) {
			lastExpiry = now;
			guide.expireAround(now, 30 * MINUTE);
		}
	}, 5000);
}

export async function establishSession() {
	// A retry keeps the "cannot connect" screen up instead of flashing the splash.
	if (!rx.link.down) rx.booting = true;
	try {
		const user = await viewerApi.me();
		rx.user = user;
		reachable();
		if (!user.must_change_password) {
			if (nativeVideo) void Promise.resolve(window.dvbzigTV?.signedIn?.()).catch(() => undefined);
			startTicking();
			await loadCatalogue();
		}
	} catch (error) {
		if (isUnreachable(error)) {
			lostConnection(error);
		} else {
			reachable();
			rx.user = null;
			if (!(error instanceof ViewerApiError && error.status === 401)) {
				rx.signInError = `DVBZig reported a problem: ${error instanceof Error ? error.message : 'unknown error'}`;
			}
		}
	} finally {
		rx.booting = false;
	}
}

export async function signIn(username: string, password: string) {
	rx.signInError = '';
	try {
		await viewerApi.login(username, password);
		write(KEYS.username, username);
	} catch (error) {
		rx.signInError =
			error instanceof ViewerApiError && error.status === 401
				? 'That username or password is not right.'
				: isUnreachable(error)
					? 'DVBZig did not answer. Check that the server is running, then try again.'
					: error instanceof Error
						? error.message
						: 'Sign-in failed.';
		return;
	}
	await establishSession();
}

// ---- connection --------------------------------------------------------

/// Seconds between attempts to reach DVBZig again, growing while it stays away.
const RETRY_SECONDS = [3, 5, 10, 20, 30];
let retryStep = 0;
let retryDue = 0;
let retryTimer: ReturnType<typeof setTimeout> | undefined;
let countdown: ReturnType<typeof setInterval> | undefined;

/// DVBZig stopped answering. Whatever is on screen stays, and the TV tries
/// again by itself until it is back.
function lostConnection(error: unknown) {
	rx.link.status = error instanceof ViewerApiError ? error.status : 0;
	if (rx.link.down) return;
	rx.link.down = true;
	retryStep = 0;
	// Live TV says so in its "No picture" panel; radio and the other pages
	// only get this.
	if (rx.catalogueLoaded && (rx.surface !== 'live' || (rx.current && isRadio(rx.current)))) say('Lost the connection to DVBZig. Reconnecting…', 6);
	if (!rx.link.trying) scheduleRetry();
}

function scheduleRetry() {
	const seconds = RETRY_SECONDS[Math.min(retryStep, RETRY_SECONDS.length - 1)];
	retryStep += 1;
	retryDue = Date.now() + seconds * 1000;
	rx.link.retryIn = seconds;
	clearTimeout(retryTimer);
	retryTimer = setTimeout(() => {
		retryTimer = undefined;
		void reconnect();
	}, seconds * 1000);
	countdown ??= setInterval(() => {
		rx.link.retryIn = Math.max(0, Math.ceil((retryDue - Date.now()) / 1000));
	}, 1000);
}

function stopRetrying() {
	clearTimeout(retryTimer);
	retryTimer = undefined;
	clearInterval(countdown);
	countdown = undefined;
	retryStep = 0;
	rx.link.down = false;
	rx.link.status = 0;
}

/// DVBZig answered again.
function reachable() {
	if (!rx.link.down) return;
	stopRetrying();
	if (!rx.catalogueLoaded) return;
	say('Reconnected to DVBZig');
	void guide.ensure(Date.now() - HOUR, Date.now() + 3 * HOUR);
	// Pick up the channel the lost connection stopped.
	if (rx.current && rx.playback === 'error' && !rx.endedByAdmin) void tune(rx.current, { quiet: true });
}

async function reconnect() {
	if (!rx.link.down || rx.link.trying) return;
	clearTimeout(retryTimer);
	retryTimer = undefined;
	rx.link.trying = true;
	try {
		if (!rx.catalogueLoaded) {
			await establishSession();
			return;
		}
		try {
			await viewerApi.me();
			reachable();
		} catch (error) {
			if (isUnreachable(error)) {
				lostConnection(error);
			} else {
				reachable();
				if (error instanceof ViewerApiError && error.status === 401) endSession();
			}
		}
	} finally {
		rx.link.trying = false;
		if (rx.link.down && retryTimer === undefined) scheduleRetry();
	}
}

/// Try straight away: the person asked, the network came back, or the app
/// returned to the screen.
export function reconnectNow() {
	if (!rx.link.down) return;
	retryStep = 0;
	void reconnect();
}

if (typeof window !== 'undefined') {
	window.addEventListener('online', () => {
		rx.link.offline = false;
		reconnectNow();
	});
	window.addEventListener('offline', () => {
		rx.link.offline = true;
	});
	document.addEventListener('visibilitychange', () => {
		if (document.visibilityState === 'visible') reconnectNow();
	});
}

function forgetSession() {
	tuneGeneration += 1;
	rx.user = null;
	rx.channels = [];
	rx.current = null;
	rx.surface = 'live';
	rx.playback = 'idle';
	rx.playbackError = '';
	rx.endedByAdmin = false;
	rx.catalogueLoaded = false;
	rx.alert = null;
	guide.clear();
	// Signed out is signed out, even if DVBZig was not there to hear it.
	stopRetrying();
}

export async function signOut() {
	tuneGeneration += 1;
	await player.stop().catch(() => undefined);
	await viewerApi.logout().catch(() => undefined);
	forgetSession();
}

function endSession() {
	if (!rx.user) return;
	tuneGeneration += 1;
	void player.stop().catch(() => undefined);
	forgetSession();
	rx.signInError = 'You have been signed out. Please sign in again.';
}

window.addEventListener(SESSION_ENDED_EVENT, endSession);
