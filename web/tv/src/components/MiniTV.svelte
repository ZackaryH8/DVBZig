<script lang="ts">
	/// The live picture in the corner of every menu page. With a host that can
	/// position its video, this box becomes the video's target rectangle and
	/// the backdrop has a hole cut at exactly this spot (see app.css).
	import { isRadio, pipVideo, rx, videoSupported } from '../lib/receiver.svelte';

	let screen: HTMLDivElement | undefined = $state();

	$effect(() => {
		if (!pipVideo || !screen) return;
		rx.videoTarget = screen;
		return () => {
			if (rx.videoTarget === screen) rx.videoTarget = null;
		};
	});

	const showingVideo = $derived(
		pipVideo &&
			Boolean(rx.current && !isRadio(rx.current)) &&
			(rx.playback === 'playing' || rx.playback === 'buffering' || rx.playback === 'paused'),
	);
	const note = $derived(
		!videoSupported
			? 'Live TV plays in the DVBZig TV app'
			: !pipVideo
				? 'Press BACK for live TV'
				: rx.playback === 'tuning' || rx.playback === 'buffering'
					? 'Tuning…'
					: rx.playback === 'error'
						? rx.link.down ? 'No connection' : rx.endedByAdmin ? 'Stream ended' : 'No picture'
						: 'Press BACK for live TV',
	);
</script>

<div class="rx-minitv">
	<div class="screen" class:live={showingVideo} bind:this={screen}>
		{#if !showingVideo}
			<span class="name">{rx.current?.name ?? 'DVBZig TV'}</span>
			<span class="note">{note}</span>
		{/if}
	</div>
</div>

<style>
	.screen {
		display: grid;
		align-content: center;
		justify-items: center;
		gap: 0.6cqh;
		height: var(--rx-tv-h);
		padding: 0.8cqh;
		border: 1px solid #6fa6e6;
		text-align: center;
		background:
			repeating-linear-gradient(to bottom, #ffffff0f 0 1px, transparent 1px 3px),
			linear-gradient(150deg, #1c4f96, #0a2c60);
		box-shadow: inset 0 0 3cqh #00000099;
	}
	/* The native picture is behind this box; keep only the frame. */
	.screen.live { background: transparent; box-shadow: none; }
	.name { padding: 0 0.5cqw; font-size: 2.5cqh; font-weight: 700; max-width: 100%; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
	.note { color: var(--rx-soft); font-size: 1.7cqh; }
</style>
