<script lang="ts">
	import { durationLabel, genreOf } from '../../../src/lib/guide-grid';
	import Page from '../components/Page.svelte';
	import OptionList, { type Option } from '../components/OptionList.svelte';
	import type { RemoteCommand } from '../lib/remote';
	import { clock, hasReminder, isHd, rx, toggleFavourite, isFavourite, toggleReminder, watch } from '../lib/receiver.svelte';
	import { dayName, tvDate } from '../lib/time';

	let index = $state(0);

	const target = $derived(rx.info);
	const programme = $derived(target?.entry.programme ?? null);
	const onNow = $derived(Boolean(target && target.entry.from <= rx.now && target.entry.to > rx.now));
	const ended = $derived(Boolean(target && target.entry.to <= rx.now));
	const genre = $derived(programme ? genreOf(programme) : null);

	function back() {
		rx.surface = rx.infoReturn;
	}

	const options = $derived.by<Option[]>(() => {
		if (!target) return [];
		const list: Option[] = [];
		if (onNow) list.push({ label: 'Watch now', run: () => watch(target.channel) });
		else if (!ended) {
			list.push({
				label: hasReminder(target.entry.programme.id) ? 'Cancel reminder' : 'Set reminder',
				run: () => toggleReminder(target.channel, target.entry),
			});
			list.push({ label: `Watch ${target.channel.name} now`, run: () => watch(target.channel) });
		}
		list.push({
			label: isFavourite(target.channel) ? `Remove ${target.channel.name} from Favourites` : `Add ${target.channel.name} to Favourites`,
			run: () => toggleFavourite(target.channel),
		});
		list.push({ label: 'Back', run: back });
		return list;
	});

	export function handle(command: RemoteCommand): boolean {
		switch (command.type) {
			case 'up':
				index = Math.max(0, index - 1);
				return true;
			case 'down':
				index = Math.min(options.length - 1, index + 1);
				return true;
			case 'select':
				options[index]?.run();
				return true;
			case 'back':
			case 'info':
				back();
				return true;
			case 'red':
				if (target && !onNow && !ended) toggleReminder(target.channel, target.entry);
				return true;
			case 'green':
			case 'favourite':
				toggleFavourite(target?.channel);
				return true;
			default:
				return false;
		}
	}
</script>

<Page
	layout="wide"
	title="Programme Info"
	keys={onNow || ended ? [] : [{ colour: 'red', label: target && hasReminder(target.entry.programme.id) ? 'Cancel Reminder' : 'Reminder', run: () => handle({ type: 'red' }) }]}
	hint="SELECT to choose · BACK to return"
>
	{#snippet intro()}
		{#if target && programme}
			<h2>{programme.title}</h2>
			<p>
				<b>{dayName(target.entry.from, rx.now)} {clock(target.entry.from)} – {clock(target.entry.to)}</b>
				{target.channel.logical_channel_number ?? ''} {target.channel.name}
			</p>
			<div class="rx-flags">
				{#if onNow}<span class="rx-flag rx-star">ON NOW</span>{/if}
				{#if isHd(target.channel)}<span class="rx-flag">HD</span>{/if}
				{#if programme.has_subtitles}<span class="rx-flag">S</span>{/if}
				{#if programme.has_audio_description}<span class="rx-flag">AD</span>{/if}
				{#if hasReminder(programme.id)}<span class="rx-flag rx-star">REMINDER SET</span>{/if}
			</div>
		{:else}
			<h2>Programme Info</h2>
			<p>Nothing selected.</p>
		{/if}
	{/snippet}

	<div class="split">
		<div class="options"><OptionList {options} bind:index visible={8} /></div>
		{#if target && programme}
			<div class="details">
				{#if programme.subtitle && !programme.description.startsWith(programme.subtitle)}<h3>{programme.subtitle}</h3>{/if}
				<p>{programme.description || 'No synopsis was broadcast for this programme.'}</p>
				<dl>
					<dt>When</dt><dd>{tvDate(target.entry.from)}, {clock(target.entry.from)} – {clock(target.entry.to)} ({durationLabel(target.entry.from, target.entry.to)})</dd>
					<dt>Channel</dt><dd>{target.channel.logical_channel_number ?? '—'} {target.channel.name}</dd>
					{#if genre}<dt>Genre</dt><dd>{genre.label}</dd>{/if}
				</dl>
			</div>
		{/if}
	</div>
</Page>

<style>
	.split { display: grid; grid-template-columns: 36% minmax(0, 1fr); height: 100%; }
	.options { border-right: 1px solid #0a3a7d; }
	.details { padding: 2cqh 2cqw; overflow: hidden; }
	.details h3 { margin: 0 0 1cqh; font-size: 2.8cqh; font-weight: 600; }
	.details p { margin: 0 0 2cqh; font-size: 2.5cqh; line-height: 1.5; display: -webkit-box; -webkit-line-clamp: 8; line-clamp: 8; -webkit-box-orient: vertical; overflow: hidden; }
	dl { display: grid; grid-template-columns: max-content 1fr; gap: 0.6cqh 1.5cqw; margin: 0; font-size: 2.2cqh; }
	dt { color: var(--rx-soft); }
	dd { margin: 0; }

	/* Standard: the synopsis over the choices, in one column. */
	:global(.rx-stage[data-theme='standard']) .split { display: flex; flex-direction: column; }
	:global(.rx-stage[data-theme='standard']) .options { order: 2; border: 0; }
	:global(.rx-stage[data-theme='standard']) .details { flex: 0 0 auto; padding: 0 0 1cqh; }
	:global(.rx-stage[data-theme='standard']) .details p { -webkit-line-clamp: 6; line-clamp: 6; font-size: 2.7cqh; }
</style>
