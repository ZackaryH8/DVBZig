<script lang="ts">
	/// The live banner in the Standard look: the channel, one programme large
	/// with its progress, and the one after it. INFO adds the synopsis.
	import type { Entry } from '../../../src/lib/guide-grid';
	import type { Channel } from '../lib/dvbzig';
	import { clock, guide, hasReminder, hostRemote, isFavourite, isHd, isRadio, rx } from '../lib/receiver.svelte';
	import { minutesLabel } from '../lib/time';

	let {
		channel,
		shown,
		following,
		label,
		expanded,
		browsingOther,
	}: {
		channel: Channel;
		shown: Entry | null;
		following: Entry | null;
		/// "Now", "Next", "Later" or a day name.
		label: string;
		expanded: boolean;
		browsingOther: boolean;
	} = $props();

	const onNow = $derived(Boolean(shown && shown.from <= rx.now));
	const progress = $derived(shown ? Math.min(100, Math.max(0, ((rx.now - shown.from) / (shown.to - shown.from)) * 100)) : 0);
	const flags = $derived(
		[
			isHd(channel) && !isRadio(channel) ? 'HD' : '',
			shown?.programme.has_subtitles ? 'S' : '',
			shown?.programme.has_audio_description ? 'AD' : '',
		].filter(Boolean),
	);
	const synopsis = $derived.by(() => {
		if (!shown) return '';
		const { subtitle, description } = shown.programme;
		return `${subtitle && !description.startsWith(subtitle) ? `${subtitle}. ` : ''}${description || 'No synopsis was broadcast for this programme.'}`;
	});
</script>

<section class="strip" aria-live="polite">
	<div class="chan">
		{#if channel.logo_url}<img src={channel.logo_url} alt="" />{:else}<b>{channel.logical_channel_number ?? ''}</b>{/if}
		<span>{channel.logo_url ? `${channel.logical_channel_number ?? ''} ` : ''}{channel.name}{#if isFavourite(channel)}<i class="rx-star"> ★</i>{/if}</span>
	</div>
	<div class="main">
		<div class="meta">
			{#if rx.playback === 'tuning' && !browsingOther}<em>Tuning…</em>{:else if shown}<em>{label}</em>{/if}
			{#if shown}<span>{clock(shown.from)} – {clock(shown.to)}</span>{/if}
			{#each flags as flag (flag)}<span class="rx-flag">{flag}</span>{/each}
		</div>
		<h1>{#if shown && hasReminder(shown.programme.id)}<i class="rx-badge">R</i>{/if}{shown?.programme.title ?? (guide.pending ? 'Loading programme information…' : 'No programme information')}</h1>
		{#if shown && onNow}
			<div class="run"><span class="bar"><i style:width="{progress}%"></i></span><span>{minutesLabel(shown.to - rx.now)} left</span></div>
		{/if}
		{#if expanded && shown}<p>{synopsis}</p>{/if}
	</div>
	<div class="side">
		<time>{clock(rx.now)}</time>
		{#if following}<span class="after">Then at {clock(following.from)}</span><span class="then">{following.programme.title}</span>{/if}
	</div>
	<div class="hints">
		<span>▲▼ Channels</span><span>◀▶ Programmes</span>
		{#if shown && !onNow}<span>SELECT Options</span>{:else if browsingOther}<span>SELECT Watch</span>{/if}
		{#if hostRemote.guide}<span>{hostRemote.guide} Guide</span>{/if}
		{#if hostRemote.home}<span>{hostRemote.home} Home</span>{/if}
		{#if hostRemote.infoKey}<span>i {expanded ? 'Less' : 'More'}</span>{/if}
	</div>
</section>

<style>
	.strip {
		position: absolute;
		left: 0;
		right: 0;
		bottom: 0;
		display: grid;
		grid-template-columns: 14cqw minmax(0, 1fr) 19cqw;
		gap: 0 2.4cqw;
		padding: 16cqh var(--rx-right) 3.4cqh var(--rx-margin);
		background: linear-gradient(180deg, #0b0e1200, #0b0e12d9 38%, #0b0e12f2);
		text-shadow: 0 0.1cqh 0.6cqh #000a;
	}
	.chan { display: grid; align-content: center; justify-items: center; gap: 0.8cqh; min-height: 15cqh; padding: 1.4cqh 1cqw; border-radius: 1.4cqh; background: #ffffff1a; text-align: center; align-self: start; }
	.chan img { max-width: 10cqw; height: 8cqh; object-fit: contain; }
	.chan b { font-size: 7.4cqh; font-weight: 700; line-height: 1; font-variant-numeric: tabular-nums; }
	.chan span { max-width: 12cqw; font-size: 2.5cqh; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
	.chan i { font-style: normal; }

	.meta { display: flex; align-items: center; gap: 1cqw; height: 3.6cqh; color: #dfe4eb; font-size: 2.6cqh; white-space: nowrap; }
	.meta em { color: var(--rx-yellow); font-style: normal; font-weight: 700; }
	h1 { margin: 0.4cqh 0 1cqh; font-size: 5.4cqh; font-weight: 700; line-height: 1.15; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
	.run { display: flex; align-items: center; gap: 1.2cqw; color: #dfe4eb; font-size: 2.3cqh; white-space: nowrap; }
	.bar { flex: 1 1 auto; height: 0.8cqh; border-radius: 0.4cqh; background: #ffffff38; overflow: hidden; }
	.bar i { display: block; height: 100%; background: var(--st-accent); }
	p { margin: 1.6cqh 0 0; font-size: 2.7cqh; line-height: 1.4; display: -webkit-box; -webkit-line-clamp: 4; line-clamp: 4; -webkit-box-orient: vertical; overflow: hidden; }

	.side { display: grid; align-content: start; justify-items: end; text-align: right; }
	time { font-size: 4.2cqh; font-weight: 500; line-height: 1.2; font-variant-numeric: tabular-nums; }
	.after { margin-top: 1.2cqh; color: var(--rx-soft); font-size: 2.3cqh; }
	.then { font-size: 2.6cqh; line-height: 1.25; display: -webkit-box; -webkit-line-clamp: 2; line-clamp: 2; -webkit-box-orient: vertical; overflow: hidden; }
	.hints { grid-column: 2 / -1; display: flex; gap: 2cqw; margin-top: 1.8cqh; color: var(--rx-soft); font-size: 2.1cqh; white-space: nowrap; }
</style>
