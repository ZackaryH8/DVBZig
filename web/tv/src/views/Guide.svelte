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

	/// Three half-hour columns, as on the box: eight rows in the classic look,
	/// ten under the corner picture in the Q look. Standard shows four columns.
	const standard = $derived(rx.prefs.theme === 'standard');
	const SPAN = $derived((standard ? 120 : 90) * MINUTE);
	const q = $derived(rx.prefs.theme === 'q');
	const ROWS = $derived(q ? 10 : 8);

	// ---- fitting titles the way the receiver does -------------------------
	// Titles that do not fit are cut with two dots ("The Simpso.."), and a
	// programme too short for any title shows just a bold "i".
	let viewportWidth = $state(0);
	let cellFont = $state('');
	const measure = typeof document === 'undefined' ? null : document.createElement('canvas').getContext('2d');
	const fitCache = new Map<string, string>();
	/// Classic: the viewport spans 95.8cqw (the stage minus both margins), the
	/// channel column takes 29% and the track loses 0.9cqw on the right for
	/// arrows. Q: the grid runs edge to edge, the channel column is 490 of
	/// 1920 px, and cells are flat boxes with 15 px of padding and no gaps.
	const cqw = $derived(viewportWidth / (q ? 100 : 95.8));
	const trackWidth = $derived(q ? viewportWidth * (1 - 0.2552) : viewportWidth * 0.71 - cqw * 0.9);

	function fit(title: string, slot: Slot): string {
		// The Standard look trims titles with an ordinary ellipsis, in CSS.
		if (standard) return title;
		if (!measure || !cellFont || !trackWidth) return title;
		// Padding (2 × 0.7cqw) and the gap come off the box.
		const badge = slot.programme && hasReminder(slot.programme.id) ? cqw * 2.2 : 0;
		const room = (trackWidth * slot.width) / 100 - cqw * (q ? 1.56 : 1.4 + (slot.clipped_end ? 0 : 0.45)) - 2 - badge;
		const key = `${cellFont}|${Math.round(room)}|${title}`;
		const hit = fitCache.get(key);
		if (hit !== undefined) return hit;
		measure.font = cellFont;
		let out = title;
		if (room < measure.measureText('Ab..').width) out = 'i';
		else if (measure.measureText(title).width > room) {
			let lo = 0;
			let hi = title.length;
			while (lo < hi) {
				const mid = Math.ceil((lo + hi) / 2);
				if (measure.measureText(title.slice(0, mid).trimEnd() + '..').width <= room) lo = mid;
				else hi = mid - 1;
			}
			out = title.slice(0, lo).trimEnd() + '..';
		}
		if (fitCache.size > 4000) fitCache.clear();
		fitCache.set(key, out);
		return out;
	}

	function fontOf(node: HTMLElement) {
		if (cellFont) return;
		const style = getComputedStyle(node);
		cellFont = `${style.fontWeight} ${style.fontSize} ${style.fontFamily}`;
		// The receiver font may still be loading; measure again once it lands.
		void document.fonts?.ready.then(() => {
			fitCache.clear();
			cellFont = '';
			const again = getComputedStyle(node);
			cellFont = `${again.fontWeight} ${again.fontSize} ${again.fontFamily}`;
		});
	}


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
	const columns = $derived(Array.from({ length: SPAN / (30 * MINUTE) }, (_, index) => windowStart + index * 30 * MINUTE));
	const onNow = $derived(Boolean(selectedSlot && selectedSlot.starts_at <= rx.now && selectedSlot.ends_at > rx.now));
	/// Where "now" falls across the track, for the Q look's now-line.
	const nowAt = $derived(rx.now >= windowStart && rx.now < windowEnd ? ((rx.now - windowStart) / SPAN) * 100 : null);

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

<Page title="TV Guide" layout="guide" {keys} hint="SELECT watches or shows details · i for more info · BACK for TV">
	{#snippet intro()}
		{#if programme && selectedSlot}
			<h2 class="when-title">
				<span class="at">{dayName(selectedSlot.starts_at, rx.now) === 'Today' ? '' : `${dayName(selectedSlot.starts_at, rx.now)} `}{clock(selectedSlot.starts_at)}</span>
				<span class="t">{programme.title}</span>
				<span class="codes">{[activeRow && isHd(activeRow.channel) ? 'HD' : '', 'W', programme.has_subtitles ? 'S' : '', programme.has_audio_description ? 'AD' : ''].filter(Boolean).join(',')}</span>
			</h2>
			<p>
				{programme.subtitle && !programme.description.startsWith(programme.subtitle) ? `${programme.subtitle}. ` : ''}{programme.description || 'No synopsis was broadcast for this programme.'}
			</p>
			{#if hasReminder(programme.id)}<div class="rx-flags"><span class="rx-flag rx-star">REMINDER SET</span></div>{/if}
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
		<span class="day"><i>- - -</i>{dayName(windowStart, rx.now) === 'Today' ? 'Today' : tvDate(windowStart)}</span>
		<div class="cols">
			{#each columns as column (column)}<span>{clock(column)}</span>{/each}
		</div>
	</div>

	<div class="viewport" bind:clientWidth={viewportWidth}>
		<div class="rows" style="transform: translateY(calc(var(--rx-pitch) * -{topRow}))">
			{#each rows as row, index (row.channel.id)}
				{#if index >= topRow - 1 && index <= topRow + ROWS}
					<div class="row" style="top: calc(var(--rx-pitch) * {index})" class:current={index === selectedRow} class:alt={index % 2 === 1}>
						<button
							class="channel"
							onclick={() => {
								selectedRow = index;
								focus = 'grid';
								selectedTime = rx.now >= windowStart && rx.now < windowEnd ? rx.now : windowStart;
							}}
						>
							<b>{row.channel.logical_channel_number ?? '—'}</b>{#if row.channel.logo_url}<img class="logo" src={row.channel.logo_url} alt="" loading="lazy" />{/if}<span>{row.channel.name}</span>
							{#if isFavourite(row.channel)}<i class="rx-star">★</i>{/if}
						</button>
						<div class="track">
							{#each row.slots as slot (slot.key)}
								<button
									class="cell"
									class:blank={!slot.programme}
									class:chosen={focus === 'grid' && index === selectedRow && slot === selectedSlot}
									class:reminded={hasReminder(slot.programme?.id)}
									class:now={Boolean(slot.programme) && slot.starts_at <= rx.now && slot.ends_at > rx.now}
									class:continues={slot.clipped_end}
									class:began={slot.clipped_start}
									class:tiny={slot.programme && fit(slot.programme.title, slot) === 'i'}
									style="left: {slot.left}%; width: calc({slot.width}% - {slot.clipped_end ? '0px' : 'var(--rx-gap-x)'})"
									onclick={() => {
										if (index === selectedRow && slot === selectedSlot && focus === 'grid') choose();
										else {
											focus = 'grid';
											selectedRow = index;
											selectedTime = slot.from;
										}
									}}><span class="label" use:fontOf>{#if slot.programme && hasReminder(slot.programme.id) && fit(slot.programme.title, slot) !== 'i'}<i class="rx-badge">R</i>{/if}{slot.programme ? fit(slot.programme.title, slot) : guide.isLoaded(slot.from) ? 'No information' : 'Loading…'}</span></button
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
		{#if nowAt !== null && rows.length}<div class="nowline" style:--at={nowAt} aria-hidden="true"></div>{/if}
	</div>
</Page>

<style>
	.times { display: grid; grid-template-columns: 29% minmax(0, 1fr); height: 4.6cqh; align-items: center; color: var(--rx-title); }
	.day { display: flex; justify-content: space-between; padding: 0 1.2cqw 0 1cqw; font-size: 3cqh; }
	.day i { font-style: normal; color: #fff; letter-spacing: 0.1em; }
	:global(.when-title) { display: flex; gap: 2.2cqw; }
	:global(.when-title .t) { flex: 1 1 auto; min-width: 0; overflow: hidden; text-overflow: ellipsis; }
	:global(.when-title .codes) { flex: 0 0 auto; }
	.cols { display: grid; grid-template-columns: repeat(3, 1fr); margin-right: 0.9cqw; }
	.cols span { padding-left: 0.8cqw; font-size: 3cqh; }

	.viewport { position: relative; height: calc(var(--rx-pitch) * 8); overflow: hidden; }
	.nowline { display: none; }
	.rows { position: relative; transition: transform 0.12s ease-out; }

	.row { --rx-arrow: 0.9cqw; position: absolute; left: 0; right: 0; display: grid; grid-template-columns: 29% minmax(0, 1fr); height: var(--rx-pitch); padding-bottom: var(--rx-gap-y); }
	.channel {
		display: flex;
		align-items: center;
		gap: 1cqw;
		height: 100%;
		/* Just wide enough for a left arrow, whose tip nearly meets the name. */
		margin-right: calc(var(--rx-arrow) + 0.1cqw);
		padding: 0 0.9cqw;
		border: 0;
		border-top: 1px solid #3c74c0;
		border-radius: 0;
		background: var(--rx-cell);
		font-size: var(--rx-text);
		text-align: left;
		white-space: nowrap;
		overflow: hidden;
	}
	.channel b { flex: 0 0 auto; font-weight: inherit; font-variant-numeric: tabular-nums; }
	.channel span { min-width: 0; overflow: hidden; text-overflow: ellipsis; }
	.channel .logo { flex: 0 0 auto; height: 70%; max-width: 3.2cqw; object-fit: contain; }
	.channel i { margin-left: auto; font-style: normal; }
	.row.alt .channel { background: linear-gradient(180deg, #22509f, #1f4b96); }
	.row.current .channel { background: var(--rx-chosen); color: var(--rx-ink); font-weight: 700; border-top-color: #ffe98a; }

	.track { position: relative; }
	/* Each programme is its own box. Programmes that run past the edge of
	   the grid get a small arrow flag sticking out into the gap. */
	.track { margin-right: var(--rx-arrow); }
	.cell {
		position: absolute;
		top: 0;
		bottom: 0;
		display: block;
		padding: 0 0.7cqw;
		border: 0;
		border-radius: 0;
		background: var(--cell-bg);
		font-size: var(--rx-text);
		line-height: calc(var(--rx-pitch) - var(--rx-gap-y));
		text-align: left;
		white-space: nowrap;
		--cell-bg: #2a5fba;
	}
	.row.alt .cell { --cell-bg: #22509f; }
	.cell .label { display: block; overflow: hidden; }
	.cell.tiny { padding: 0; text-align: center; font-weight: 700; }
	.row .cell.blank { --cell-bg: var(--rx-cell-dim); color: var(--rx-muted); }
	.cell.began::before,
	.cell.continues::after {
		content: '';
		position: absolute;
		top: 50%;
		width: var(--rx-arrow);
		height: 46%;
		transform: translateY(-50%);
		background: var(--cell-bg);
	}
	.cell.began::before { right: 100%; clip-path: polygon(100% 0, 100% 100%, 0 50%); }
	.cell.continues::after { left: 100%; clip-path: polygon(0 0, 100% 50%, 0 100%); }
	.row .cell.chosen { --cell-bg: #f8c800; color: var(--rx-ink); font-weight: 700; z-index: 2; }

	/* ---- Q look: the picture top left, programme details beside it, a
	   title strip and a time strip, then ten flat rows edge to edge. Cells
	   are #09539e, on-now #135aa2 and the highlight #2e6dac, each framed by
	   a 1 px #336498 line (GraphicalEPGPIG in the Slyk Q skin). ---- */
	:global(.rx-stage[data-theme='q'] .rx-layout-guide) {
		--rx-tv-x: 0cqw;
		--rx-tv-y: 0cqh;
		--rx-tv-w: 25.52cqw;
		--rx-tv-h: 25.46cqh;
		--rx-margin: 0cqw;
		--rx-right: 0cqw;
		--rx-pitch: 5.86cqh;
		--q-chan: 25.52%;
	}
	:global(.rx-stage[data-theme='q'] .rx-layout-guide .rx-minitv .screen) { border-left: 0; }
	:global(.rx-stage[data-theme='q'] .rx-layout-guide .rx-mark) { display: none; }
	:global(.rx-stage[data-theme='q'] .rx-layout-guide .rx-top-title) {
		left: 0.78cqw;
		top: 25.46cqh;
		width: 24cqw;
		height: 5.09cqh;
		display: flex;
		align-items: center;
		font-size: var(--rx-text);
		font-weight: 700;
		text-shadow: none;
	}
	:global(.rx-stage[data-theme='q'] .rx-layout-guide .rx-clock) {
		left: 0;
		top: auto;
		bottom: 0;
		width: 25.52cqw;
		height: 5.74cqh;
		display: grid;
		place-items: center;
		font-size: 2.78cqh;
		text-shadow: none;
	}
	:global(.rx-stage[data-theme='q'] .rx-layout-guide .rx-intro) { left: 26.98cqw; top: 3.52cqh; right: auto; width: 47.34cqw; height: 20.6cqh; }
	:global(.rx-stage[data-theme='q'] .rx-layout-guide .rx-intro h2) { font-size: 3.89cqh; font-weight: 700; margin-bottom: 1.6cqh; }
	:global(.rx-stage[data-theme='q'] .rx-layout-guide .rx-intro p) { -webkit-line-clamp: 4; line-clamp: 4; }
	:global(.rx-stage[data-theme='q'] .rx-layout-guide .rx-panel) { top: 25.46cqh; bottom: 5.74cqh; }
	:global(.rx-stage[data-theme='q'] .rx-layout-guide .keys) { padding-left: 26.98cqw; }
	:global(.rx-stage[data-theme='q'] .rx-layout-guide .rx-tabs) {
		height: 5.09cqh;
		margin-left: var(--q-chan);
		padding-left: 0.78cqw;
		box-shadow: none;
	}
	:global(.rx-stage[data-theme='q'] .rx-layout-guide .when-title .at) { font-weight: 400; }
	:global(.rx-stage[data-theme='q'] .rx-layout-guide .when-title .codes) { font-size: 2.6cqh; font-weight: 400; color: var(--rx-soft); align-self: center; }

	:global(.rx-stage[data-theme='q']) .times {
		grid-template-columns: var(--q-chan) minmax(0, 1fr);
		height: 5.09cqh;
		color: #fff;
		box-shadow: inset 0 1px #ffffff1a, inset 0 -1px #00346c;
	}
	:global(.rx-stage[data-theme='q']) .day { padding: 0 0.78cqw; font-size: var(--rx-text); font-weight: 700; }
	:global(.rx-stage[data-theme='q']) .day i { display: none; }
	:global(.rx-stage[data-theme='q']) .cols { margin-right: 0; }
	:global(.rx-stage[data-theme='q']) .cols span { padding-left: 0.6cqw; font-size: var(--rx-text); font-weight: 700; }
	:global(.rx-stage[data-theme='q']) .viewport { height: calc(var(--rx-pitch) * 10); }

	:global(.rx-stage[data-theme='q']) .row { --rx-arrow: 0px; grid-template-columns: var(--q-chan) minmax(0, 1fr); padding-bottom: 0; }
	:global(.rx-stage[data-theme='q']) .channel {
		margin-right: 0;
		padding: 0 0.78cqw;
		border-top: 0;
		background: #0152a4;
		box-shadow: inset 0 0 0 1px #336498;
		color: #eee;
	}
	:global(.rx-stage[data-theme='q']) .row.alt .channel { background: #0152a4; }
	:global(.rx-stage[data-theme='q']) .row.current .channel { background: #0c3764; color: #fff; font-weight: 400; }
	:global(.rx-stage[data-theme='q']) .track { margin-right: 0; }
	:global(.rx-stage[data-theme='q']) .cell {
		--cell-bg: #09539e;
		padding: 0 0.78cqw;
		box-shadow: inset 0 0 0 1px #336498;
		color: #eee;
		line-height: var(--rx-pitch);
	}
	:global(.rx-stage[data-theme='q']) .row.alt .cell { --cell-bg: #09539e; }
	:global(.rx-stage[data-theme='q']) .row .cell.now { --cell-bg: #135aa2; color: #fff; }
	:global(.rx-stage[data-theme='q']) .row .cell.blank { --cell-bg: #09539e; color: #9ab8d8; }
	:global(.rx-stage[data-theme='q']) .row .cell.chosen { --cell-bg: #2e6dac; color: #fff; font-weight: 400; box-shadow: inset 0 0 0 1px #8fbbe6; }
	:global(.rx-stage[data-theme='q']) .cell.began::before,
	:global(.rx-stage[data-theme='q']) .cell.continues::after { display: none; }

	/* The now-line: the skin's timeline-now.png, 23 px wide. */
	:global(.rx-stage[data-theme='q']) .nowline {
		display: block;
		position: absolute;
		top: 0;
		bottom: 0;
		left: calc(var(--q-chan) + (100% - var(--q-chan)) * var(--at) / 100);
		width: 1.2cqw;
		transform: translateX(-50%);
		background: url('/tv/themes/q/timeline-now.png') 0 0 / 100% 100% no-repeat;
		pointer-events: none;
		z-index: 3;
	}

	/* ---- Standard look: channel and time columns on one 20cqw edge, rounded
	   cells, and a thin line for now. ---- */
	:global(.rx-stage[data-theme='standard']) .times { grid-template-columns: 20cqw minmax(0, 1fr); height: 4.4cqh; color: var(--rx-soft); }
	:global(.rx-stage[data-theme='standard']) .day { padding: 0; font-size: 2.4cqh; font-weight: 500; color: #fff; }
	:global(.rx-stage[data-theme='standard']) .day i { display: none; }
	:global(.rx-stage[data-theme='standard']) .cols { grid-template-columns: repeat(4, 1fr); margin-right: 0; }
	:global(.rx-stage[data-theme='standard']) .cols span { padding-left: 0.9cqw; font-size: 2.4cqh; font-variant-numeric: tabular-nums; }
	:global(.rx-stage[data-theme='standard']) .row { --rx-arrow: 0px; grid-template-columns: 20cqw minmax(0, 1fr); }
	:global(.rx-stage[data-theme='standard']) .row .channel { gap: 0.8cqw; margin-right: var(--rx-gap-x); padding: 0 0.6cqw 0 0; border: 0; background: none; color: var(--rx-soft); font-weight: 400; }
	:global(.rx-stage[data-theme='standard']) .row.current .channel { color: #fff; font-weight: 500; }
	:global(.rx-stage[data-theme='standard']) .channel b { flex-basis: 3.2cqw; }
	:global(.rx-stage[data-theme='standard']) .channel .logo { order: 9; margin-left: auto; }
	:global(.rx-stage[data-theme='standard']) .row .cell { --cell-bg: var(--st-raised); padding: 0 0.9cqw; border-radius: var(--st-radius); overflow: hidden; }
	:global(.rx-stage[data-theme='standard']) .cell .label { text-overflow: ellipsis; }
	:global(.rx-stage[data-theme='standard']) .row .cell.now { --cell-bg: var(--st-raised-2); }
	:global(.rx-stage[data-theme='standard']) .row .cell.chosen { --cell-bg: var(--st-focus); font-weight: 500; }
	:global(.rx-stage[data-theme='standard']) .cell.began::before,
	:global(.rx-stage[data-theme='standard']) .cell.continues::after { display: none; }
	:global(.rx-stage[data-theme='standard']) .nowline {
		display: block;
		position: absolute;
		top: 0;
		bottom: 0;
		left: calc(20cqw + (100% - 20cqw) * var(--at) / 100);
		width: 0.16cqw;
		z-index: 3;
		background: var(--st-accent);
		pointer-events: none;
	}
</style>
