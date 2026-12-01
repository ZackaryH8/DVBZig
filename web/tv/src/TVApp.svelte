<script lang="ts">
	import { onMount } from 'svelte';
	import AlertBox from './components/AlertBox.svelte';
	import TopBar from './components/TopBar.svelte';
	import BrowserVideo from './lib/BrowserVideo.svelte';
	import { digitEntry } from './lib/digits.svelte';
	import { commandFromKeyboard, isRemoteCommand, type RemoteCommand } from './lib/remote';
	import {
		channelByNumber,
		establishSession,
		nativeVideo,
		player,
		restoreLocalState,
		playbackEvent,
		retryCatalogue,
		rx,
		signOut,
	} from './lib/receiver.svelte';
	import { offerAppUpdate, watchAppUpdates } from './lib/updates.svelte';
	import Guide from './views/Guide.svelte';
	import Info from './views/Info.svelte';
	import Live from './views/Live.svelte';
	import Menu from './views/Menu.svelte';
	import Planner from './views/Planner.svelte';
	import Search from './views/Search.svelte';
	import Settings from './views/Settings.svelte';
	import SignIn from './views/SignIn.svelte';

	interface View {
		handle(command: RemoteCommand): boolean;
		typeKey?(key: string): boolean;
	}

	let view: View | undefined = $state();
	let alertBox: { handle(command: RemoteCommand): void } | undefined = $state();

	const ready = $derived(Boolean(rx.user && !rx.user.must_change_password && rx.catalogueLoaded && rx.channels.length));
	const digitMatch = $derived(digitEntry.digits ? channelByNumber(Number(digitEntry.digits)) : null);

	function handleCommand(command: RemoteCommand) {
		if (!ready) {
			if (command.type === 'select' && rx.catalogueError) void retryCatalogue();
			return;
		}
		if (rx.alert) {
			alertBox?.handle(command);
			return;
		}
		if (command.type === 'guide') {
			rx.surface = rx.surface === 'guide' ? 'live' : 'guide';
			return;
		}
		if (command.type === 'home') {
			rx.surface = rx.surface === 'menu' ? 'live' : 'menu';
			return;
		}
		view?.handle(command);
	}

	function keydown(event: KeyboardEvent) {
		if (!rx.user || event.target instanceof HTMLInputElement) return;
		// Search takes letters from a real keyboard before they become shortcuts.
		if (ready && !rx.alert && rx.surface === 'search' && view?.typeKey?.(event.key)) {
			event.preventDefault();
			return;
		}
		const command = commandFromKeyboard(event);
		if (!command) return;
		event.preventDefault();
		handleCommand(command);
	}

	// ---- the native video plane -----------------------------------------
	// Full screen on live TV; the mini TV's box on every other page.
	$effect(() => {
		if (!nativeVideo || !ready) return;
		const target = rx.surface === 'live' ? null : rx.videoTarget;
		const send = () => {
			const box = target?.getBoundingClientRect();
			void player
				.setVideoRect(
					box
						? { x: Math.round(box.left), y: Math.round(box.top), width: Math.round(box.width), height: Math.round(box.height), visible: true }
						: { x: 0, y: 0, width: window.innerWidth, height: window.innerHeight, visible: true },
				)
				.catch(() => undefined);
		};
		const frame = requestAnimationFrame(send);
		window.addEventListener('resize', send);
		return () => {
			cancelAnimationFrame(frame);
			window.removeEventListener('resize', send);
		};
	});

	$effect(() => {
		if (ready) offerAppUpdate();
	});

	onMount(() => {
		restoreLocalState();
		void establishSession();
		const unsubscribe = player.subscribe(playbackEvent);
		const unwatchUpdates = watchAppUpdates();
		const hostRemote = (event: Event) => {
			const command = (event as CustomEvent<unknown>).detail;
			if (rx.user && isRemoteCommand(command)) handleCommand(command);
		};
		window.addEventListener('dvbzig-tv-remote', hostRemote);
		return () => {
			unsubscribe();
			unwatchUpdates();
			window.removeEventListener('dvbzig-tv-remote', hostRemote);
		};
	});
</script>

<svelte:window onkeydown={keydown} />

<div class="rx-viewport">
	<div class="rx-stage" data-theme={rx.prefs.theme}>
		<BrowserVideo />
		{#if rx.booting}
			<div class="rx-backdrop"></div>
			<div class="splash"><span class="rx-mark">DVBZig<span>TV</span></span><p>Connecting…</p></div>
		{:else if !rx.user}
			<SignIn />
		{:else if rx.user.must_change_password}
			<div class="rx-backdrop"></div>
			<TopBar title="Welcome" />
			<div class="notice">
				<h1>Finish setting up DVBZig first</h1>
				<p>This account still has its first-time password. Open the DVBZig web console on a computer or phone, choose a new password, then come back here.</p>
				<button class="rx-row chosen" onclick={() => void signOut()}><span class="grow">Sign out</span></button>
			</div>
		{:else if !rx.catalogueLoaded}
			<div class="rx-backdrop"></div>
			<TopBar title="Live TV" />
			<div class="notice">
				{#if rx.catalogueError}
					<h1>Cannot load your channels</h1>
					<p>{rx.catalogueError}</p>
					<button class="rx-row chosen" onclick={() => void retryCatalogue()}><span class="grow">Try again</span></button>
				{:else}
					<p>Loading your channels…</p>
				{/if}
			</div>
		{:else if !rx.channels.length}
			<div class="rx-backdrop"></div>
			<TopBar title="Live TV" />
			<div class="notice">
				<h1>No channels yet</h1>
				<p>DVBZig has not found any channels. Open the DVBZig web console at <b>{window.location.host}</b> on a computer or phone and run the channel scan, then come back here.</p>
				<button class="rx-row chosen" onclick={() => void retryCatalogue()}><span class="grow">Check again</span></button>
			</div>
		{:else}
			<!-- Live TV stays underneath every page, as on a box. -->
			{#if rx.surface === 'live'}
				<Live bind:this={view} />
			{:else if rx.surface === 'guide'}
				<Guide bind:this={view} />
			{:else if rx.surface === 'menu'}
				<Menu bind:this={view} />
			{:else if rx.surface === 'planner'}
				<Planner bind:this={view} />
			{:else if rx.surface === 'search'}
				<Search bind:this={view} />
			{:else if rx.surface === 'settings'}
				<Settings bind:this={view} />
			{:else if rx.surface === 'info'}
				<Info bind:this={view} />
			{/if}

			{#if digitEntry.digits}
				<div class="digits" aria-live="polite">
					<strong>{digitEntry.digits}</strong>
					<span>{digitMatch?.name ?? ''}</span>
				</div>
			{/if}
			{#if rx.toast}<div class="toast" class:on-page={rx.surface !== 'live'} role="status">{rx.toast}</div>{/if}
			<AlertBox bind:this={alertBox} />
		{/if}
	</div>
</div>

<style>
	.splash { position: absolute; inset: 0; display: grid; place-content: center; justify-items: center; gap: 2cqh; }
	.splash .rx-mark { position: static; transform: none; font-size: 8cqh; }
	.splash .rx-mark span { font-size: 4cqh; vertical-align: 2.4cqh; }
	.splash p { margin: 0; color: var(--rx-soft); font-size: 2.6cqh; }

	.notice { position: absolute; left: 22cqw; right: 22cqw; top: 26cqh; padding: 3.5cqh 3cqw; border: 1px solid var(--rx-line); background: linear-gradient(180deg, #1564b8f2, #0a3f87f2); box-shadow: 0 2cqh 6cqh #0008; }
	.notice h1 { margin: 0 0 1.5cqh; font-size: 3.4cqh; font-weight: 600; }
	.notice p { margin: 0 0 2.5cqh; font-size: 2.5cqh; line-height: 1.45; }

	.digits {
		position: absolute;
		top: 10cqh;
		right: var(--rx-margin);
		z-index: 15;
		display: grid;
		justify-items: end;
		gap: 0.4cqh;
		padding: 1.5cqh 2.4cqw;
		border: 1px solid #9fd0ff;
		background: #08306be6;
	}
	.digits strong { color: var(--rx-yellow); font-size: 7cqh; font-weight: 800; line-height: 1; font-variant-numeric: tabular-nums; letter-spacing: 0.06em; }
	.digits span { min-height: 2.6cqh; font-size: 2.4cqh; }

	.toast {
		position: absolute;
		left: 50%;
		top: 10cqh;
		z-index: 18;
		transform: translateX(-50%);
		max-width: 70cqw;
		padding: 1.4cqh 2.2cqw;
		border: 1px solid var(--rx-line);
		background: #08306bf2;
		box-shadow: 0 1cqh 3cqh #0008;
		font-size: 2.5cqh;
		white-space: nowrap;
		overflow: hidden;
		text-overflow: ellipsis;
	}
	/* On menu pages, sit just above the coloured keys, clear of the titles. */
	.toast.on-page { top: auto; bottom: 8.4cqh; }
</style>
