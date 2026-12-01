<script lang="ts" module>
	export interface HomeItem {
		label: string;
		blurb: string;
		run: () => void;
	}
</script>

<script lang="ts">
	/// Home in the Standard look, laid over the picture: sections along the
	/// top, what is focused in the middle, and a shelf of channels on now.
	import type { Entry } from '../../../src/lib/guide-grid';
	import type { Channel } from '../lib/dvbzig';
	import { clock, isRadio, pipVideo, rx, watch } from '../lib/receiver.svelte';
	import type { RemoteCommand } from '../lib/remote';
	import { minutesLabel, tvDate } from '../lib/time';

	let { items, wall }: { items: HomeItem[]; wall: { channel: Channel; entry: Entry | null }[] } = $props();

	const VISIBLE = 4;
	let focus = $state<'nav' | 'shelf'>('nav');
	let navIndex = $state(0);
	let shelfIndex = $state(0);
	let first = $state(0);
	let screen: HTMLDivElement | undefined = $state();

	// Keep the picture full screen behind Home.
	$effect(() => {
		if (!pipVideo || !screen) return;
		rx.videoTarget = screen;
		return () => {
			if (rx.videoTarget === screen) rx.videoTarget = null;
		};
	});

	$effect(() => {
		if (shelfIndex > wall.length - 1) shelfIndex = Math.max(wall.length - 1, 0);
		const next = Math.min(Math.max(first, shelfIndex - VISIBLE + 1), shelfIndex);
		if (next !== first) first = next;
	});

	const picture = $derived(
		pipVideo &&
			Boolean(rx.current && !isRadio(rx.current)) &&
			(rx.playback === 'playing' || rx.playback === 'buffering' || rx.playback === 'paused'),
	);
	const item = $derived(focus === 'shelf' ? wall[shelfIndex] : undefined);
	const progress = (entry: Entry) => Math.min(100, Math.max(0, ((rx.now - entry.from) / (entry.to - entry.from)) * 100));

	export function handle(command: RemoteCommand): boolean {
		const nav = focus === 'nav';
		switch (command.type) {
			case 'left':
				if (nav) navIndex = Math.max(0, navIndex - 1);
				else shelfIndex = Math.max(0, shelfIndex - 1);
				return true;
			case 'right':
				if (nav) navIndex = Math.min(items.length - 1, navIndex + 1);
				else shelfIndex = Math.min(Math.max(wall.length - 1, 0), shelfIndex + 1);
				return true;
			case 'down':
				if (wall.length) focus = 'shelf';
				return true;
			case 'up':
				focus = 'nav';
				return true;
			case 'select':
				if (nav) items[navIndex].run();
				else if (item) watch(item.channel);
				return true;
			case 'back':
				if (nav) rx.surface = 'live';
				else focus = 'nav';
				return true;
			default:
				return false;
		}
	}
</script>

<div class="video" bind:this={screen}></div>
{#if !picture}<div class="rx-backdrop"></div>{/if}
<div class="shade" aria-hidden="true"></div>

<header class="head">
	<span class="rx-mark" aria-label="DVBZig TV">DVBZig<span>TV</span></span>
	<time>{clock(rx.now)} {tvDate(rx.now)}</time>
</header>

<nav class="nav">
	{#each items as entry, i (entry.label)}
		<button
			class:chosen={focus === 'nav' && i === navIndex}
			class:open={focus !== 'nav' && i === navIndex}
			onclick={() => {
				focus = 'nav';
				navIndex = i;
				entry.run();
			}}>{entry.label}</button
		>
	{/each}
</nav>

<section class="detail" aria-live="polite">
	{#if item}
		<span class="over">{item.channel.logical_channel_number ?? ''} {item.channel.name}</span>
		<h1>{item.entry?.programme.title ?? 'No programme information'}</h1>
		{#if item.entry}
			<p>{clock(item.entry.from)} – {clock(item.entry.to)} · {minutesLabel(item.entry.to - rx.now)} left</p>
			<p class="desc">{item.entry.programme.description}</p>
		{/if}
	{:else}
		<h1>{items[navIndex].label}</h1>
		<p>{items[navIndex].blurb}</p>
	{/if}
</section>

<section class="shelf">
	<h2>On now</h2>
	<div class="window">
		<div class="cards" style="transform: translateX(calc((var(--card) + var(--gap)) * -{first}))">
			{#each wall as card, i (card.channel.id)}
				<button
					class="card"
					class:chosen={focus === 'shelf' && i === shelfIndex}
					onclick={() => {
						if (focus === 'shelf' && i === shelfIndex) watch(card.channel);
						else {
							focus = 'shelf';
							shelfIndex = i;
						}
					}}
				>
					<span class="who">
						<b>{card.channel.logical_channel_number ?? ''}</b>
						<span>{card.channel.name}</span>
						{#if card.channel.logo_url}<img src={card.channel.logo_url} alt="" loading="lazy" />{/if}
					</span>
					<span class="title">{card.entry?.programme.title ?? 'No information'}</span>
					{#if card.entry}<span class="bar"><i style:width="{progress(card.entry)}%"></i></span>{/if}
				</button>
			{/each}
		</div>
	</div>
</section>

<style>
	.video { position: absolute; inset: 0; }
	.shade { position: absolute; inset: 0; background: linear-gradient(180deg, #0b0e12e6 0%, #0b0e12a8 28%, #0b0e12cc 62%, #0b0e12f7 100%); }

	.head { position: absolute; left: var(--rx-margin); right: var(--rx-right); top: 4cqh; display: flex; align-items: center; justify-content: space-between; height: 6cqh; }
	.head .rx-mark { position: static; transform: none; font-size: 4.4cqh; }
	.head .rx-mark span { font-size: inherit; vertical-align: baseline; letter-spacing: 0; }
	time { font-size: 2.8cqh; font-variant-numeric: tabular-nums; }

	.nav { position: absolute; left: var(--rx-margin); right: var(--rx-right); top: 14cqh; display: flex; gap: 0.6cqw; }
	.nav button { height: 6.6cqh; padding: 0 1.7cqw; border: 0; border-radius: 3.3cqh; background: none; color: #dfe4eb; font-size: 3cqh; white-space: nowrap; }
	.nav button.open { background: #ffffff26; }
	.nav button.chosen { background: var(--st-focus); color: var(--rx-ink); font-weight: 500; }

	.detail { position: absolute; left: var(--rx-margin); bottom: 37cqh; width: 60cqw; text-shadow: 0 0.2cqh 1cqh #000a; }
	.over { color: #dfe4eb; font-size: 2.6cqh; }
	h1 { margin: 0 0 0.6cqh; font-size: 5.8cqh; font-weight: 700; line-height: 1.15; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
	.detail p { margin: 0; color: #dfe4eb; font-size: 2.7cqh; line-height: 1.4; }
	.detail .desc { margin-top: 0.8cqh; display: -webkit-box; -webkit-line-clamp: 3; line-clamp: 3; -webkit-box-orient: vertical; overflow: hidden; }

	.shelf { --card: 22cqw; --gap: 1.3333cqw; position: absolute; left: 0; right: 0; bottom: 4cqh; height: 30cqh; }
	h2 { margin: 0 var(--rx-margin) 1.2cqh; font-size: 2.8cqh; font-weight: 500; }
	.window { overflow: hidden; padding: 0 var(--rx-margin); }
	.cards { display: flex; gap: var(--gap); transition: transform 0.15s ease-out; }
	.card { flex: 0 0 var(--card); display: flex; flex-direction: column; height: 24cqh; padding: 1.8cqh 1.2cqw; border: 0; border-radius: 1.4cqh; background: #262d37e6; color: #fff; text-align: left; overflow: hidden; }
	.who { display: flex; align-items: center; gap: 0.7cqw; height: 5cqh; color: var(--rx-soft); font-size: 2.3cqh; white-space: nowrap; }
	.who b { font-weight: 700; font-variant-numeric: tabular-nums; }
	.who span { min-width: 0; overflow: hidden; text-overflow: ellipsis; }
	.who img { margin-left: auto; max-width: 5cqw; height: 4.4cqh; object-fit: contain; }
	.title { margin-top: 1.2cqh; font-size: 3cqh; font-weight: 500; line-height: 1.2; display: -webkit-box; -webkit-line-clamp: 2; line-clamp: 2; -webkit-box-orient: vertical; overflow: hidden; }
	.bar { height: 0.7cqh; margin-top: auto; border-radius: 0.35cqh; background: #ffffff2e; overflow: hidden; }
	.bar i { display: block; height: 100%; background: var(--st-accent); }
	.card.chosen { background: var(--st-focus); color: var(--rx-ink); }
	.card.chosen .who { color: #4a5462; }
	.card.chosen .bar { background: #14181e2e; }
	@media (prefers-reduced-motion: reduce) { .cards { transition: none; } }
</style>
