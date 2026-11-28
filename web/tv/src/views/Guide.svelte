<script lang="ts">
	import { buildSlots, snapHalfHour, DAY, MINUTE, type Slot } from '../../../src/lib/guide-grid';
	import Page from '../components/Page.svelte';
	import type { Key } from '../components/Keys.svelte';
	import { pushDigit } from '../lib/digits.svelte';
	import type { RemoteCommand } from '../lib/remote';
	import {
		categories,
		channelsIn,
		clock,
		guide,
		hasReminder,
		isFavourite,
		isHd,
		rx,
		say,
		toggleFavourite,
		toggleReminder,
		watch,
	} from '../lib/receiver.svelte';
	import { dayName, tvDate } from '../lib/time';

	/// Three half-hour columns and eight rows, as on the box.
	const SPAN = 90 * MINUTE;
	const ROWS = 8;

	let windowStart = $state(snapHalfHour(Date.now()));
	let selectedTime = $state(Date.now());
	let selectedRow = $state(0);
	let topRow = $state(0);
	let focus = $state<'grid' | 'tabs'>('grid');
	let tabStrip: HTMLElement | undefined = $state();

	const windowEnd = $derived(windowStart + SPAN);
	const category = $derived(categories.find((item) => item.key === rx.guideCategory) ?? categories[0]);
	const channels = $derived(channelsIn(rx.guideCategory));
	const rows = $derived(
		channels.map((channel) => ({ channel, slots: buildSlots(guide.entries(channel.id), windowStart, windowEnd) })),
	);
	const activeRow = $derived(rows[selectedRow] ?? null);
	const selectedSlot = $derived<Slot | null>(
		activeRow?.slots.find((slot) => selectedTime >= slot.from && selectedTime < slot.to) ?? activeRow?.slots[0] ?? null,
	);
	const programme = $derived(selectedSlot?.programme ?? null);
	const columns = $derived([0, 1, 2].map((index) => windowStart + index * 30 * MINUTE));
	const nowLeft = $derived(rx.now > windowStart && rx.now < windowEnd ? (rx.now - windowStart) / SPAN : null);
	const onNow = $derived(Boolean(selectedSlot && selectedSlot.starts_at <= rx.now && selectedSlot.ends_at > rx.now));

	// Start on the channel being watched.
	const startIndex = channelsIn(rx.guideCategory).findIndex((channel) => channel.id === rx.current?.id);
	if (startIndex >= 0) selectedRow = startIndex;

	$effect(() => {
		void guide.ensure(windowStart, windowEnd);
	});

	$effect(() => {
		if (selectedRow > rows.length - 1) selectedRow = Math.max(rows.length - 1, 0);
	});

	// Keep the highlight on screen without a scrollbar, the way a box does.
	$effect(() => {
		const row = selectedRow;
		const count = rows.length;
		const top = Math.min(Math.max(topRow, row - ROWS + 1), Math.max(Math.min(row, count - ROWS), 0));
		if (top !== topRow) topRow = top;
	});

	// Scroll the genre strip so the current tab is visible.
	$effect(() => {
		void rx.guideCategory;
		const strip = tabStrip;
		const tab = strip?.querySelector<HTMLElement>('.active, .chosen');
		if (!strip || !tab) return;
		if (tab.offsetLeft < strip.scrollLeft) strip.scrollLeft = tab.offsetLeft;
		else if (tab.offsetLeft + tab.offsetWidth > strip.scrollLeft + strip.clientWidth)
			strip.scrollLeft = tab.offsetLeft + tab.offsetWidth - strip.clientWidth;
	});

	function moveWindow(minutes: number) {
		const earliest = snapHalfHour(Date.now());
		const before = windowStart;
		windowStart = Math.max(earliest, windowStart + minutes * MINUTE);
		if (minutes >= DAY / MINUTE || minutes <= -DAY / MINUTE) {
			selectedTime = Math.max(Date.now(), selectedTime + (windowStart - before));
		}
		selectedTime = Math.min(Math.max(selectedTime, windowStart), windowStart + SPAN - MINUTE);
		return windowStart !== before;
	}

	function moveTime(forward: boolean) {
		const target = forward ? (selectedSlot?.to ?? selectedTime) : (selectedSlot?.from ?? selectedTime) - MINUTE;
		for (let step = 0; step < 96 && (target >= windowStart + SPAN || target < windowStart); step += 1) {
			if (!moveWindow(forward ? 30 : -30)) break;
		}
		selectedTime = Math.min(Math.max(target, windowStart), windowStart + SPAN - MINUTE);
	}

	function pickCategory(key: string) {
		const keep = activeRow?.channel.id;
		rx.guideCategory = key;
		const index = channelsIn(key).findIndex((channel) => channel.id === keep);
		selectedRow = Math.max(index, 0);
		topRow = 0;
	}

	function cycleCategory(step: number) {
		const index = categories.findIndex((item) => item.key === rx.guideCategory);
		pickCategory(categories[(index + step + categories.length) % categories.length].key);
	}

	function jumpTo(value: string) {
		const wanted = Number(value);
		let index = rows.findIndex((row) => row.channel.logical_channel_number === wanted);
		if (index < 0 && channelsIn('all').some((channel) => channel.logical_channel_number === wanted)) {
			rx.guideCategory = 'all';
			index = channelsIn('all').findIndex((channel) => channel.logical_channel_number === wanted);
		}
		if (index < 0) {
			say(`There is no channel ${value}`);
			return;
		}
		focus = 'grid';
		selectedRow = index;
	}

	function openInfo() {
		if (!activeRow || !selectedSlot?.programme) return;
		const entry = guide.entries(activeRow.channel.id).find((item) => item.programme.id === selectedSlot?.programme?.id);
		if (!entry) return;
		rx.info = { channel: activeRow.channel, entry };
		rx.infoReturn = 'guide';
		rx.surface = 'info';
	}

	function choose() {
		if (!activeRow) return;
		if (!selectedSlot?.programme || onNow) watch(activeRow.channel);
		else openInfo();
	}

	function reminder() {
		if (!activeRow || !selectedSlot?.programme) return;
		const entry = guide.entries(activeRow.channel.id).find((item) => item.programme.id === selectedSlot?.programme?.id);
		if (entry) toggleReminder(activeRow.channel, entry);
	}

	function moveRow(step: number) {
		selectedRow = Math.min(Math.max(selectedRow + step, 0), Math.max(rows.length - 1, 0));
	}

	export function handle(command: RemoteCommand): boolean {
		if (command.type === 'digit') {
			pushDigit(command.value, jumpTo);
			return true;
		}
		if (focus === 'tabs') {
			if (command.type === 'left') cycleCategory(-1);
			else if (command.type === 'right') cycleCategory(1);
			else if (command.type === 'down' || command.type === 'select') focus = 'grid';
			else if (command.type === 'back') rx.surface = 'live';
			else return false;
			return true;
		}
		switch (command.type) {
			case 'up':
				if (selectedRow === 0) focus = 'tabs';
				else moveRow(-1);
				return true;
			case 'down':
				moveRow(1);
				return true;
			case 'channel-up':
				moveRow(-ROWS);
				return true;
			case 'channel-down':
				moveRow(ROWS);
				return true;
			case 'left':
				moveTime(false);
				return true;
			case 'right':
				moveTime(true);
				return true;
			case 'select':
				choose();
				return true;
			case 'info':
				openInfo();
				return true;
			case 'red':
				if (onNow || !selectedSlot?.programme) watch(activeRow?.channel ?? null);
				else reminder();
				return true;
			case 'green':
			case 'favourite':
				toggleFavourite(activeRow?.channel);
				return true;
			case 'yellow':
				moveWindow(24 * 60);
				return true;
			case 'blue':
				moveWindow(-24 * 60);
				return true;
			case 'back':
				rx.surface = 'live';
				return true;
			default:
				return false;
		}
	}

	const keys = $derived<Key[]>([
		{
			colour: 'red',
			label: !selectedSlot?.programme || onNow ? 'Watch' : hasReminder(programme?.id) ? 'Cancel Reminder' : 'Reminder',
			run: () => handle({ type: 'red' }),
		},
		{ colour: 'green', label: isFavourite(activeRow?.channel) ? 'Unfavourite' : 'Favourite', run: () => handle({ type: 'green' }) },
		{ colour: 'yellow', label: '+24 Hours', run: () => handle({ type: 'yellow' }) },
		{ colour: 'blue', label: '−24 Hours', run: () => handle({ type: 'blue' }) },
	]);
</script>

<Page title="TV Guide" {keys} hint="SELECT watches or shows details · i for more info · BACK for TV">
	{#snippet intro()}
		{#if programme && selectedSlot}
			<h2>{programme.title}</h2>
			<p>
				<b>{dayName(selectedSlot.starts_at, rx.now) === 'Today' ? '' : `${dayName(selectedSlot.starts_at, rx.now)} `}{clock(selectedSlot.starts_at)} – {clock(selectedSlot.ends_at)}</b>
				{programme.subtitle && !programme.description.startsWith(programme.subtitle) ? `${programme.subtitle}. ` : ''}{programme.description || 'No synopsis was broadcast for this programme.'}
			</p>
			<div class="rx-flags">
				{#if activeRow && isHd(activeRow.channel)}<span class="rx-flag">HD</span>{/if}
				{#if programme.has_subtitles}<span class="rx-flag">S</span>{/if}
				{#if programme.has_audio_description}<span class="rx-flag">AD</span>{/if}
				{#if hasReminder(programme.id)}<span class="rx-flag rx-star">REMINDER SET</span>{/if}
			</div>
		{:else}
			<h2>{category.label}</h2>
			<p>{activeRow && selectedSlot ? `No information for ${activeRow.channel.name} at ${clock(selectedSlot.from)}. ` : ''}{category.blurb}</p>
		{/if}
	{/snippet}

	<nav class="rx-tabs" bind:this={tabStrip}>
		{#each categories as item (item.key)}
			<button
				class="rx-tab"
				class:active={item.key === rx.guideCategory && focus !== 'tabs'}
				class:chosen={item.key === rx.guideCategory && focus === 'tabs'}
				onclick={() => {
					pickCategory(item.key);
					focus = 'grid';
				}}>{item.label}</button
			>
		{/each}
	</nav>

	<div class="times">
		<span class="day">{dayName(windowStart, rx.now) === 'Today' ? 'Today' : tvDate(windowStart)}</span>
		<div class="cols">
			{#each columns as column (column)}<span>{clock(column)}</span>{/each}
		</div>
	</div>

	<div class="viewport">
		<div class="rows" style="transform: translateY(calc(-5.2cqh * {topRow}))">
			{#each rows as row, index (row.channel.id)}
				{#if index >= topRow - 1 && index <= topRow + ROWS}
					<div class="row" style="top: calc(5.2cqh * {index})" class:current={index === selectedRow}>
						<button
							class="channel"
							onclick={() => {
								selectedRow = index;
								focus = 'grid';
								selectedTime = rx.now >= windowStart && rx.now < windowEnd ? rx.now : windowStart;
							}}
						>
							<b>{row.channel.logical_channel_number ?? '—'}</b><span>{row.channel.name}</span>
							{#if isFavourite(row.channel)}<i class="rx-star">★</i>{/if}
						</button>
						<div class="track">
							{#each row.slots as slot (slot.key)}
								<button
									class="cell"
									class:blank={!slot.programme}
									class:chosen={focus === 'grid' && index === selectedRow && slot === selectedSlot}
									class:reminded={hasReminder(slot.programme?.id)}
									class:continues={slot.clipped_end}
									style="left: {slot.left}%; width: {slot.width}%"
									onclick={() => {
										if (index === selectedRow && slot === selectedSlot && focus === 'grid') choose();
										else {
											focus = 'grid';
											selectedRow = index;
											selectedTime = slot.from;
										}
									}}>{slot.programme ? slot.programme.title : guide.isLoaded(slot.from) ? 'No information' : 'Loading…'}</button
								>
							{/each}
						</div>
					</div>
				{/if}
			{:else}
				<p class="rx-empty">
					{category.key === 'favourites'
						? 'No favourite channels yet. Highlight a channel and press green to add it.'
						: guide.pending
							? 'Loading the guide…'
							: `Nothing in ${category.label} yet.`}
				</p>
			{/each}
		</div>
		{#if nowLeft !== null && rows.length}
			<div class="now" style="left: calc(29% + 71% * {nowLeft})"></div>
		{/if}
	</div>
</Page>

<style>
	.times { display: grid; grid-template-columns: 29% minmax(0, 1fr); height: 4.8cqh; align-items: center; }
	.day { text-align: right; padding-right: 1.2cqw; font-size: 2.5cqh; }
	.cols { display: grid; grid-template-columns: repeat(3, 1fr); }
	.cols span { padding-left: 0.8cqw; font-size: 2.5cqh; }

	.viewport { position: relative; height: calc(5.2cqh * 8); overflow: hidden; }
	.rows { position: relative; transition: transform 0.12s ease-out; }
	.now { position: absolute; top: 0; bottom: 0; width: 2px; background: #ff9d9d; box-shadow: 0 0 0.8cqh #ff9d9daa; z-index: 3; pointer-events: none; }

	.row { position: absolute; left: 0; right: 0; display: grid; grid-template-columns: 29% minmax(0, 1fr); height: 5.2cqh; padding-bottom: 1px; }
	.channel {
		display: flex;
		align-items: center;
		gap: 1cqw;
		height: 100%;
		padding: 0 0.9cqw;
		border: 0;
		border-right: 1px solid #0a3a7d;
		border-radius: 0;
		background: linear-gradient(90deg, #1d62aa, #19569d);
		font-size: 2.5cqh;
		text-align: left;
		white-space: nowrap;
		overflow: hidden;
	}
	.channel b { flex: 0 0 4.2cqw; font-weight: 400; font-variant-numeric: tabular-nums; }
	.channel span { min-width: 0; overflow: hidden; text-overflow: ellipsis; }
	.channel i { margin-left: auto; font-style: normal; }
	.row.current .channel { background: linear-gradient(90deg, #347fca, #2869b5); }

	.track { position: relative; }
	.cell {
		position: absolute;
		top: 0;
		bottom: 0;
		display: block;
		padding: 0 0.9cqw;
		overflow: hidden;
		border: 0;
		border-right: 1px solid #0a3a7d;
		border-radius: 0;
		background: var(--rx-cell);
		font-size: 2.5cqh;
		line-height: calc(5.2cqh - 1px);
		text-align: left;
		white-space: nowrap;
		text-overflow: ellipsis;
	}
	.cell.blank { background: var(--rx-cell-dim); color: var(--rx-muted); }
	.cell.reminded { box-shadow: inset 0.45cqw 0 0 var(--rx-yellow); }
	.cell.continues::after { content: '›'; position: absolute; right: 0.5cqw; top: 0; color: #cfe4ff; }
	.cell.chosen { background: var(--rx-chosen); color: var(--rx-ink); font-weight: 700; z-index: 2; }
	.cell.chosen.reminded { box-shadow: inset 0.45cqw 0 0 #b52b20; }
	.cell.chosen.continues::after { color: #6b5200; }
</style>
