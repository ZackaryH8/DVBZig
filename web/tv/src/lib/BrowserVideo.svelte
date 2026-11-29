<script lang="ts">
	/// The browser player's picture: a canvas the WebAssembly decoder draws
	/// on, full screen on live TV and over the mini TV on every other page.
	import { onMount } from 'svelte';
	import { browserVideo, isRadio, player, rx } from './receiver.svelte';

	let container: HTMLDivElement | undefined = $state();
	let canvas: HTMLCanvasElement | undefined = $state();
	let overlay: HTMLCanvasElement | undefined = $state();
	let miniRect = $state<{ left: number; top: number; width: number; height: number } | null>(null);

	const ready = $derived(
		Boolean(rx.user && !rx.user.must_change_password && rx.catalogueLoaded && rx.channels.length),
	);
	const hasPicture = $derived(
		browserVideo &&
			ready &&
			Boolean(rx.current) &&
			!isRadio(rx.current!) &&
			(rx.playback === 'tuning' ||
				rx.playback === 'playing' ||
				rx.playback === 'buffering' ||
				rx.playback === 'paused'),
	);
	const isLive = $derived(rx.surface === 'live');
	const isVisible = $derived(hasPicture && (isLive || miniRect !== null));

	function measureTarget() {
		const stage = container?.parentElement;
		const target = rx.videoTarget;
		if (!stage || !target || rx.surface === 'live') {
			miniRect = null;
			return;
		}
		const stageBox = stage.getBoundingClientRect();
		const targetBox = target.getBoundingClientRect();
		if (targetBox.width <= 0 || targetBox.height <= 0) {
			miniRect = null;
			return;
		}
		miniRect = {
			left: targetBox.left - stageBox.left,
			top: targetBox.top - stageBox.top,
			width: targetBox.width,
			height: targetBox.height,
		};
	}

	onMount(() => {
		if (canvas) player.attachCanvas?.(canvas, overlay ?? null);
		return () => {
			player.attachCanvas?.(null);
		};
	});

	$effect(() => {
		if (!browserVideo || !ready) {
			miniRect = null;
			return;
		}
		void rx.surface;
		void rx.prefs.theme;
		const target = rx.surface === 'live' ? null : rx.videoTarget;
		const stage = container?.parentElement ?? null;

		const frame = requestAnimationFrame(measureTarget);
		window.addEventListener('resize', measureTarget);

		let observer: ResizeObserver | undefined;
		if (typeof ResizeObserver !== 'undefined') {
			observer = new ResizeObserver(measureTarget);
			if (stage) observer.observe(stage);
			if (target) observer.observe(target);
		}

		return () => {
			cancelAnimationFrame(frame);
			window.removeEventListener('resize', measureTarget);
			observer?.disconnect();
		};
	});
</script>

{#if browserVideo}
	<div
		class="browser-video-layer"
		class:hidden={!isVisible}
		bind:this={container}
		style:left={isLive ? '0px' : miniRect ? `${miniRect.left}px` : '0px'}
		style:top={isLive ? '0px' : miniRect ? `${miniRect.top}px` : '0px'}
		style:width={isLive ? '100%' : miniRect ? `${miniRect.width}px` : '100%'}
		style:height={isLive ? '100%' : miniRect ? `${miniRect.height}px` : '100%'}
	>
		<canvas bind:this={canvas}></canvas>
		<!-- DVB subtitles, drawn over the picture -->
		<canvas class="subtitles" bind:this={overlay}></canvas>
	</div>
{/if}

<style>
	.browser-video-layer {
		position: absolute;
		z-index: 0;
		overflow: hidden;
		background: #000;
		pointer-events: none;
	}

	.browser-video-layer.hidden {
		visibility: hidden;
		opacity: 0;
	}

	canvas.subtitles {
		position: absolute;
		inset: 0;
	}

	canvas {
		display: block;
		width: 100%;
		height: 100%;
		pointer-events: none;
	}
</style>
