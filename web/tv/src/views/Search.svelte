<script lang="ts">
	import { chunkIndex, CHUNK_MS, DAY, type Entry } from '../../../src/lib/guide-grid';
	import Page from '../components/Page.svelte';
	import OptionList, { type Option } from '../components/OptionList.svelte';
	import { search } from '../lib/pages.svelte';
	import type { RemoteCommand } from '../lib/remote';
	import { channelById, clock, guide, rx } from '../lib/receiver.svelte';
	import type { Channel } from '../lib/dvbzig';
	import { dayName } from '../lib/time';

	interface Key {
		label: string;
		value: string;
		span: number;
	}

	const letters = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789'.split('');
	const keypad: Key[][] = [];
	for (let row = 0; row < 6; row += 1) keypad.push(letters.slice(row * 6, row * 6 + 6).map((value) => ({ label: value, value, span: 1 })));
	keypad.push([
		{ label: 'Space', value: ' ', span: 2 },
		{ label: 'Delete', value: 'delete', span: 2 },
		{ label: 'Clear', value: 'clear', span: 2 },
	]);

	// Load the coming week so search can see it; it arrives a chunk at a time.
	const from = Date.now();
	const until = from + 7 * DAY;
	void guide.ensure(from, until);
	const chunks: number[] = [];
	for (let index = chunkIndex(from); index <= chunkIndex(until - 1); index += 1) chunks.push(index);
	const loadedShare = $derived(chunks.filter((index) => guide.isLoaded(index * CHUNK_MS)).length / chunks.length);

	interface Result {
		channel: Channel;
		entry: Entry;
		score: number;
	}

	const results = $derived.by<Result[]>(() => {
		const query = search.query.trim().toLowerCase();
		if (query.length < 2) return [];
		const found: Result[] = [];
		for (const { channelId, entry } of guide.all()) {
			if (entry.to <= rx.now) continue;
			const title = entry.programme.title.toLowerCase();
			const at = title.indexOf(query);
			if (at < 0) continue;
			const channel = channelById(channelId);
			if (!channel) continue;
			const score = at === 0 ? 0 : /\W/.test(title[at - 1]) ? 1 : 2;
			found.push({ channel, entry, score });
		}
		return found.sort((a, b) => a.score - b.score || a.entry.from - b.entry.from).slice(0, 80);
	});

	const options = $derived<Option[]>(
		results.map(({ channel, entry }) => ({
			label: `${entry.programme.title}`,
			side: `${entry.from <= rx.now ? 'Now' : `${dayName(entry.from, rx.now)} ${clock(entry.from)}`} · ${channel.name}`,
			run: () => {
				rx.info = { channel, entry };
				rx.infoReturn = 'search';
				rx.surface = 'info';
			},
		})),
	);

	const highlighted = $derived(search.focus === 'results' ? results[search.index] : undefined);

	function press(value: string) {
		if (value === 'delete') search.query = search.query.slice(0, -1);
		else if (value === 'clear') search.query = '';
		else if (search.query.length < 40) search.query += value.toLowerCase();
		search.index = 0;
	}

	/// Keys from a real keyboard, routed here by the app while Search is open.
	export function typeKey(key: string): boolean {
		if (key === 'Backspace') {
			press('delete');
			return true;
		}
		if (key.length === 1 && /[\p{L}\p{N} '&!?.,:-]/u.test(key)) {
			if (search.focus === 'results' && key === ' ') return false;
			search.focus = 'keys';
			if (search.query.length < 40) search.query += key.toLowerCase();
			search.index = 0;
			return true;
		}
		return false;
	}

	/// Column positions for the wide keys on the bottom row.
	function columnOf(row: number, col: number) {
		let start = 0;
		for (let index = 0; index < col; index += 1) start += keypad[row][index].span;
		return start;
	}

	function keyAt(row: number, column: number) {
		let start = 0;
		for (let index = 0; index < keypad[row].length; index += 1) {
			start += keypad[row][index].span;
			if (column < start) return index;
		}
		return keypad[row].length - 1;
	}

	export function handle(command: RemoteCommand): boolean {
		if (command.type === 'digit') {
			press(command.value);
			return true;
		}
		if (search.focus === 'results') {
			switch (command.type) {
				case 'up':
					search.index = Math.max(0, search.index - 1);
					return true;
				case 'down':
					search.index = Math.min(options.length - 1, search.index + 1);
					return true;
				case 'channel-up':
					search.index = Math.max(0, search.index - 8);
					return true;
				case 'channel-down':
					search.index = Math.min(options.length - 1, search.index + 8);
					return true;
				case 'left':
				case 'back':
					search.focus = 'keys';
					return true;
				case 'select':
					options[search.index]?.run();
					return true;
				default:
					return false;
			}
		}
		switch (command.type) {
			case 'up':
				if (search.row > 0) {
					const column = columnOf(search.row, search.col);
					search.row -= 1;
					search.col = keyAt(search.row, column);
				}
				return true;
			case 'down':
				if (search.row < keypad.length - 1) {
					const column = columnOf(search.row, search.col);
					search.row += 1;
					search.col = keyAt(search.row, column);
				}
				return true;
			case 'left':
				search.col = Math.max(0, search.col - 1);
				return true;
			case 'right':
				if (search.col < keypad[search.row].length - 1) search.col += 1;
				else if (options.length) {
					search.focus = 'results';
					search.index = Math.min(search.index, options.length - 1);
				}
				return true;
			case 'select':
				press(keypad[search.row][search.col].value);
				return true;
			case 'red':
				press('delete');
				return true;
			case 'back':
				if (search.query) press('delete');
				else rx.surface = 'menu';
				return true;
			default:
				return false;
		}
	}
</script>

<Page
	layout="wide"
	title="Search"
	keys={[{ colour: 'red', label: 'Delete', run: () => press('delete') }]}
	hint="Spell a title · ▶ to the results · BACK deletes, then returns"
>
	{#snippet intro()}
		<div class="query" class:empty={!search.query}>{search.query.toUpperCase() || 'Type a title'}<span class="caret"></span></div>
		{#if highlighted}
			<p><b>{dayName(highlighted.entry.from, rx.now)} {clock(highlighted.entry.from)} – {clock(highlighted.entry.to)}</b> {highlighted.channel.name}. {highlighted.entry.programme.description}</p>
		{:else if search.query.trim().length < 2}
			<p>Use the letters below to spell part of a programme title. Results appear after two letters.</p>
		{:else}
			<p>{results.length ? `${results.length === 80 ? '80+' : results.length} showing${results.length === 1 ? '' : 's'} found.` : 'No programmes found.'}{loadedShare < 1 ? ` Still reading the guide (${Math.round(loadedShare * 100)}%)…` : ''}</p>
		{/if}
	{/snippet}

	<div class="split">
		<div class="keypad">
			{#each keypad as keys, row (row)}
				<div class="keyrow">
					{#each keys as key, col (key.label)}
						<button
							class="key"
							class:chosen={search.focus === 'keys' && search.row === row && search.col === col}
							style="grid-column: span {key.span}"
							onclick={() => {
								search.focus = 'keys';
								search.row = row;
								search.col = col;
								press(key.value);
							}}>{key.label}</button
						>
					{/each}
				</div>
			{/each}
		</div>
		<div class="results">
			{#if options.length}
				<OptionList {options} bind:index={search.index} active={search.focus === 'results'} visible={8} />
			{:else}
				<p class="rx-empty">{search.query.trim().length < 2 ? 'Results will appear here.' : loadedShare < 1 ? 'Searching…' : `Nothing found for “${search.query.trim()}”.`}</p>
			{/if}
		</div>
	</div>
</Page>

<style>
	.query { font-size: 4.4cqh; font-weight: 700; letter-spacing: 0.08em; white-space: nowrap; overflow: hidden; margin-bottom: 1cqh; }
	.query.empty { color: var(--rx-muted); font-weight: 400; letter-spacing: 0; }
	.caret { display: inline-block; width: 0.3cqw; height: 4cqh; margin-left: 0.3cqw; vertical-align: -0.6cqh; background: var(--rx-yellow); animation: blink 1s steps(1) infinite; }
	@keyframes blink { 50% { opacity: 0; } }

	.split { display: grid; grid-template-columns: 38% minmax(0, 1fr); height: 100%; }
	.keypad { display: grid; align-content: start; gap: 0.5cqh; padding: 1.2cqh 1.2cqw; border-right: 1px solid #0a3a7d; }
	.keyrow { display: grid; grid-template-columns: repeat(6, 1fr); gap: 0.4cqw; }
	.key { height: 6.4cqh; border: 0; border-radius: 0; background: var(--rx-cell); font-size: 2.6cqh; font-weight: 600; }
	.key.chosen { background: var(--rx-chosen); color: var(--rx-ink); }
	.results { min-width: 0; }
</style>
