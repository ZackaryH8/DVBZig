<script lang="ts">
	import Page from '../components/Page.svelte';
	import type { RemoteCommand } from '../lib/remote';
	import { browserVideo, hostAudioDescription, hostSubtitles, nativeVideo, pipVideo, player, rx, setPreference, showAlert, signOut, themes } from '../lib/receiver.svelte';
	import { appUpdate, appUpdateSummary, askToInstall, checkForAppUpdate, setAutomaticUpdates } from '../lib/updates.svelte';

	interface Setting {
		label: string;
		blurb: string;
		value: string;
		/// Step through the choices; absent for actions.
		step?: (direction: 1 | -1) => void;
		run?: () => void;
		disabled?: boolean;
	}

	const bannerChoices = [3, 5, 8, 15];
	const hostServerPicker = nativeVideo && typeof window.dvbzigTV?.openHostSettings === 'function';
	let index = $state(0);

	function appUpdateSettings(): Setting[] {
		const state = appUpdate.current;
		if (!state) return [];
		if (!state.enabled) {
			return [
				{
					label: 'App version',
					blurb: 'This copy of the app was not installed from a DVBZig release, so it does not update itself.',
					value: state.version,
					disabled: true,
				},
			];
		}
		const busy = state.status === 'checking' || state.status === 'downloading' || state.status === 'installing';
		const ready = state.status === 'ready';
		return [
			{
				label: 'App version',
				blurb: ready
					? `Version ${state.available} has been downloaded. Press SELECT to install it.`
					: state.status === 'error'
						? `${state.message ?? 'The update failed.'} Press SELECT to try again.`
						: `You have version ${state.version}. Press SELECT to check for a newer one.`,
				value: appUpdateSummary(state),
				run: busy ? undefined : ready ? askToInstall : checkForAppUpdate,
			},
			{
				label: 'Automatic updates',
				blurb: state.installsQuietly
					? 'Check daily on GitHub for a new version of this app, and install it when you leave the app.'
					: 'Check daily on GitHub for a new version of this app, download it and offer to install it.',
				value: state.automatic ? 'On' : 'Off',
				step: () => setAutomaticUpdates(!state.automatic),
			},
		];
	}

	const settings = $derived<Setting[]>([
		{
			label: 'Look',
			blurb: 'Standard is DVBZig’s own plain look. Slyk is the 2014-era box with yellow highlights. Slyk Q is the newer glass style with the mini TV on the left.',
			value: themes.find((item) => item.key === rx.prefs.theme)?.label ?? 'Slyk',
			step: (direction) => {
				const at = Math.max(0, themes.findIndex((item) => item.key === rx.prefs.theme));
				setPreference('theme', themes[(at + direction + themes.length) % themes.length].key);
			},
		},
		{
			label: 'Banner display time',
			blurb: 'How long the channel banner stays on screen after you change channel.',
			value: `${rx.prefs.bannerSeconds} seconds`,
			step: (direction) => {
				const at = Math.max(0, bannerChoices.indexOf(rx.prefs.bannerSeconds));
				setPreference('bannerSeconds', bannerChoices[(at + direction + bannerChoices.length) % bannerChoices.length]);
			},
		},
		{
			label: 'Clock',
			blurb: 'Show times as 7.30pm or as 19:30.',
			value: rx.prefs.clock24 ? '24-hour' : '12-hour',
			step: () => setPreference('clock24', !rx.prefs.clock24),
		},
		{
			label: 'Subtitles',
			blurb: hostSubtitles ? 'Show subtitles when a programme has them. The SUBTITLES key (or C) also switches them.' : 'This player cannot show subtitles.',
			value: hostSubtitles ? (rx.prefs.subtitles ? 'On' : 'Off') : 'Not available',
			step: hostSubtitles ? () => setPreference('subtitles', !rx.prefs.subtitles) : undefined,
			disabled: !hostSubtitles,
		},
		{
			label: 'Audio description',
			blurb: hostAudioDescription
				? 'Hear a spoken description of what is on screen, when a programme has it (marked AD in the guide). The A key also switches it.'
				: 'This player cannot play audio description.',
			value: hostAudioDescription ? (rx.prefs.audioDescription ? 'On' : 'Off') : 'Not available',
			step: hostAudioDescription ? () => setPreference('audioDescription', !rx.prefs.audioDescription) : undefined,
			disabled: !hostAudioDescription,
		},
		{
			label: 'Player',
			blurb: nativeVideo
				? `Pictures come from the ${player.capabilities?.platform ?? 'native'} player.${pipVideo ? ' It can show live TV in the corner of the guide.' : ''}`
				: browserVideo
					? 'Live TV is decoded in this browser by the DVBZig WebAssembly player, and shows in the corner of the guide.'
					: 'This browser cannot play broadcast television. Open DVBZig TV in a supported browser, or on an Android TV box or the Linux desktop app to watch.',
			value: nativeVideo ? (player.capabilities?.platform ?? 'Native') : browserVideo ? 'Browser' : 'Unsupported',
			disabled: true,
		},
		{
			label: 'DVBZig server',
			blurb: hostServerPicker
				? 'The DVBZig server this TV is connected to. Press SELECT to choose another.'
				: 'The DVBZig server this TV is connected to.',
			value: window.location.host,
			run: hostServerPicker ? () => void window.dvbzigTV?.openHostSettings?.() : undefined,
			disabled: !hostServerPicker,
		},
		...appUpdateSettings(),
		{
			label: 'Sign out',
			blurb: `Signed in as ${rx.user?.username ?? ''}. Signing out stops playback on this TV.`,
			value: rx.user?.username ?? '',
			run: () =>
				showAlert({
					title: 'Sign out',
					body: `Sign ${rx.user?.username ?? 'this TV'} out of DVBZig on this TV?`,
					actions: [
						{ label: 'Sign out', run: () => void signOut() },
						{ label: 'Cancel', run: () => undefined },
					],
					initial: 1,
				}),
		},
	]);

	const current = $derived(settings[Math.min(index, settings.length - 1)]);

	// More settings than fit on some looks: keep the highlighted one in view.
	let list: HTMLElement | undefined = $state();
	$effect(() => {
		list?.children[Math.min(index, settings.length - 1)]?.scrollIntoView({ block: 'nearest' });
	});

	export function handle(command: RemoteCommand): boolean {
		switch (command.type) {
			case 'up':
				index = Math.max(0, index - 1);
				return true;
			case 'down':
				index = Math.min(settings.length - 1, index + 1);
				return true;
			case 'left':
				current.step?.(-1);
				return true;
			case 'right':
				current.step?.(1);
				return true;
			case 'select':
				if (current.run) current.run();
				else current.step?.(1);
				return true;
			case 'back':
				rx.surface = 'menu';
				return true;
			default:
				return false;
		}
	}
</script>

<Page title="Settings" hint="▲ ▼ choose · ◀ ▶ change · BACK to Home">
	{#snippet intro()}
		<h2>{current.label}</h2>
		<p>{current.blurb}</p>
	{/snippet}

	<div class="list" bind:this={list}>
		{#each settings as setting, i (setting.label)}
			<button
				class="rx-row"
				class:chosen={i === index}
				class:dim={setting.disabled && i !== index}
				onclick={() => {
					if (i === index) handle({ type: 'select' });
					else index = i;
				}}
			>
				<span class="grow">{setting.label}</span>
				<span class="value">
					{#if setting.step && i === index}<i>◀</i>{/if}{setting.value}{#if setting.step && i === index}<i>▶</i>{/if}
				</span>
			</button>
		{/each}
	</div>
</Page>

<style>
	.list { height: 100%; box-sizing: border-box; padding-top: 1cqh; overflow: hidden; }
	.value { flex: 0 0 34cqw; justify-content: center; font-weight: 400; }
	.value i { font-style: normal; margin: 0 0.8cqw; font-size: 2cqh; }
</style>
