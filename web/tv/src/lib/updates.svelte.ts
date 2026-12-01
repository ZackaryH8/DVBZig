/**
 * Updates to the app this page runs inside (the Android TV app). The host
 * checks, downloads and installs; this offers the result to the viewer.
 */

import type { HostUpdateState } from './player';
import { rx, showAlert } from './receiver.svelte';

const LATER_KEY = 'dvbzig-tv:update-later';
const ASK_AGAIN_MS = 24 * 60 * 60 * 1000;

const host = typeof window === 'undefined' ? undefined : window.dvbzigTV?.appUpdates;

export const appUpdate = $state({ current: null as HostUpdateState | null });

/// The version offered since the app started, so each is offered once a run.
let offered = '';

function postponed(version: string): boolean {
	try {
		const saved = JSON.parse(localStorage.getItem(LATER_KEY) ?? 'null') as { version?: string; at?: number } | null;
		const age = Date.now() - (saved?.at ?? 0);
		return saved?.version === version && age >= 0 && age < ASK_AGAIN_MS;
	} catch {
		return false;
	}
}

function postpone(version: string) {
	try {
		localStorage.setItem(LATER_KEY, JSON.stringify({ version, at: Date.now() }));
	} catch {
		// Asked again sooner, that is all.
	}
}

export function watchAppUpdates(): () => void {
	return host?.subscribe((state) => (appUpdate.current = state)) ?? (() => undefined);
}

/// Offer a downloaded update, unless something else is being asked or the
/// host will install it by itself.
export function offerAppUpdate() {
	const state = appUpdate.current;
	if (!state || state.status !== 'ready' || !state.available || !state.automatic || state.installsQuietly) return;
	if (rx.alert || offered === state.available || postponed(state.available)) return;
	offered = state.available;
	askToInstall();
}

export function askToInstall() {
	const version = appUpdate.current?.available;
	if (!version) return;
	showAlert({
		title: 'Update available',
		body: `DVBZig TV ${version} is ready to install. The app closes while it updates; open it again afterwards.`,
		actions: [
			{ label: 'Update now', run: () => host?.install() },
			{ label: 'Later', run: () => postpone(version) },
		],
		initial: 1,
	});
}

export function checkForAppUpdate() {
	host?.check();
}

export function setAutomaticUpdates(enabled: boolean) {
	host?.setAutomatic(enabled);
}

export function appUpdateSummary(state: HostUpdateState): string {
	switch (state.status) {
		case 'checking':
			return 'Checking…';
		case 'downloading':
			return `Downloading ${state.progress}%`;
		case 'installing':
			return 'Installing…';
		case 'ready':
			return `${state.available} ready`;
		case 'error':
			return `${state.version} · update failed`;
		case 'current':
			return `${state.version} · up to date`;
		default:
			return state.version;
	}
}
