<script lang="ts">
	/// Home, laid out like the 2014-era receiver home page: the page name and a
	/// row of section icons, a one-line description, a search bar with the
	/// clock, then two rows of four picture tiles. The selected tile gets a
	/// yellow frame.
	import MiniTV from '../components/MiniTV.svelte';
	import StandardHome from '../components/StandardHome.svelte';
	import TopBar from '../components/TopBar.svelte';
	import type { RemoteCommand } from '../lib/remote';
	import { channelsIn, clock, guide, isRadio, pipVideo, rx, showAlert, signOut, watch, type Surface } from '../lib/receiver.svelte';
	import { planner } from '../lib/pages.svelte';
	import { tvDate } from '../lib/time';

	type Art = 'guide' | 'planner' | 'search' | 'favourites' | 'now' | 'radio' | 'settings' | 'signout';

	interface Tile {
		label: string;
		blurb: string;
		art: Art;
		run: () => void;
	}

	const COLS = 4;

	/// -1 is the search bar; 0–7 are the tiles.
	let index = $state(0);

	function go(surface: Surface) {
		rx.surface = surface;
	}

	function guideAt(category: string) {
		rx.guideCategory = category;
		go('guide');
	}

	const tiles: Tile[] = [
		{ label: 'TV Guide', art: 'guide', blurb: 'Browse all the channels and see what’s on over the next seven days.', run: () => guideAt('all') },
		{
			label: 'Planner',
			art: 'planner',
			blurb: 'Your reminders, and the programmes you asked to be told about before they start.',
			run: () => {
				planner.tab = 'reminders';
				go('planner');
			},
		},
		{ label: 'Search', art: 'search', blurb: 'Find a programme by its title across the next seven days.', run: () => go('search') },
		{
			label: 'Favourites',
			art: 'favourites',
			blurb: 'Choose the channels that appear in the Favourites group of the TV Guide.',
			run: () => {
				planner.tab = 'favourites';
				go('planner');
			},
		},
		{ label: 'On Now', art: 'now', blurb: 'Every channel, starting with what is showing right now.', run: () => guideAt('all') },
		{ label: 'Radio', art: 'radio', blurb: 'Radio stations from your aerial.', run: () => guideAt('radio') },
		{ label: 'Settings', art: 'settings', blurb: 'Banner time, clock style and subtitles.', run: () => go('settings') },
		{
			label: 'Sign Out',
			art: 'signout',
			blurb: 'Sign this TV out of DVBZig. You will need your password to sign back in.',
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
	];

	/// Header icons jump straight to a section, as on the receiver.
	const sections: { art: Art; label: string; run: () => void }[] = [
		{ art: 'guide', label: 'TV Guide', run: tiles[0].run },
		{ art: 'planner', label: 'Planner', run: tiles[1].run },
		{ art: 'search', label: 'Search', run: tiles[2].run },
		{ art: 'radio', label: 'Radio', run: tiles[5].run },
		{ art: 'favourites', label: 'Favourites', run: tiles[3].run },
		{ art: 'settings', label: 'Settings', run: tiles[6].run },
	];

	const blurb = $derived(index < 0 ? 'Search by programme title.' : tiles[index].blurb);
	/// The TV Guide tile shows a slice of the real channel list.
	const preview = $derived(channelsIn('all').slice(3, 8));

	// ---- the Q look: a list down the left, an "On Now" wall on the right ----
	const q = $derived(rx.prefs.theme === 'q');
	const standard = $derived(rx.prefs.theme === 'standard');
	let standardHome: { handle(command: RemoteCommand): boolean } | undefined = $state();
	/// The Standard Home shows what is on now itself.
	const standardItems = tiles.filter((tile) => tile.art !== 'now');
	const NAV_ROWS = 6;
	const WALL_COLS = 5;
	let qFocus = $state<'nav' | 'wall'>('nav');
	let navIndex = $state(0);
	let navTop = $state(0);
	let wallIndex = $state(0);

	$effect(() => {
		const top = Math.min(Math.max(navTop, navIndex - NAV_ROWS + 1), navIndex);
		if (top !== navTop) navTop = top;
	});

	/// Favourites first if there are any, then the rest of the TV channels.
	const wall = $derived.by(() => {
		const tv = (list: ReturnType<typeof channelsIn>) => list.filter((channel) => !isRadio(channel));
		const favourites = tv(channelsIn('favourites'));
		const rest = tv(channelsIn('all')).filter((channel) => !favourites.includes(channel));
		return [...favourites, ...rest].slice(0, standard ? 24 : 10).map((channel) => ({ channel, entry: guide.at(channel.id, rx.now) }));
	});

	function handleQ(command: RemoteCommand): boolean {
		if (qFocus === 'nav') {
			switch (command.type) {
				case 'up':
					navIndex = (navIndex - 1 + tiles.length) % tiles.length;
					return true;
				case 'down':
					navIndex = (navIndex + 1) % tiles.length;
					return true;
				case 'right':
					if (wall.length) qFocus = 'wall';
					return true;
				case 'select':
					tiles[navIndex].run();
					return true;
				case 'back':
					go('live');
					return true;
				default:
					return false;
			}
		}
		const col = wallIndex % WALL_COLS;
		switch (command.type) {
			case 'up':
				if (wallIndex >= WALL_COLS) wallIndex -= WALL_COLS;
				return true;
			case 'down':
				if (wallIndex + WALL_COLS < wall.length) wallIndex += WALL_COLS;
				return true;
			case 'left':
				if (col === 0) qFocus = 'nav';
				else wallIndex -= 1;
				return true;
			case 'right':
				if (col < WALL_COLS - 1 && wallIndex < wall.length - 1) wallIndex += 1;
				return true;
			case 'select':
				if (wall[wallIndex]) watch(wall[wallIndex].channel);
				return true;
			case 'back':
				qFocus = 'nav';
				return true;
			default:
				return false;
		}
	}

	export function handle(command: RemoteCommand): boolean {
		if (standard) return standardHome?.handle(command) ?? false;
		if (q) return handleQ(command);
		switch (command.type) {
			case 'up':
				index = index < COLS ? -1 : index - COLS;
				return true;
			case 'down':
				index = index < 0 ? 0 : Math.min(tiles.length - 1, index + COLS);
				return true;
			case 'left':
				if (index > 0 && index % COLS !== 0) index -= 1;
				return true;
			case 'right':
				if (index >= 0 && index % COLS !== COLS - 1 && index < tiles.length - 1) index += 1;
				return true;
			case 'select':
				if (index < 0) go('search');
				else tiles[index].run();
				return true;
			case 'back':
				go('live');
				return true;
			default:
				return false;
		}
	}
</script>

{#snippet icon(art: Art)}
	<svg viewBox="0 0 24 24" aria-hidden="true">
		{#if art === 'guide'}
			<rect x="2.5" y="4" width="19" height="13" rx="1.5" /><path d="M8 20.5h8M12 17v3.5" />
		{:else if art === 'planner'}
			<circle cx="12" cy="12" r="9" /><path d="M10 8.5v7l5.5-3.5z" class="fill" />
		{:else if art === 'search'}
			<circle cx="10.5" cy="10.5" r="6" /><path d="M15 15l5.5 5.5" />
		{:else if art === 'favourites'}
			<path d="M12 3.5l2.6 5.6 6 .7-4.5 4.1 1.2 6-5.3-3-5.3 3 1.2-6-4.5-4.1 6-.7z" />
		{:else if art === 'now'}
			<circle cx="12" cy="12" r="9" /><path d="M12 6.5V12l4 2.5" />
		{:else if art === 'radio'}
			<path d="M4 9.5h4l5-4.5v14l-5-4.5H4z" class="fill" /><path d="M16.5 8.5a5 5 0 0 1 0 7M19 6a8.5 8.5 0 0 1 0 12" />
		{:else if art === 'settings'}
			<path d="M14.7 6.3a4 4 0 0 0-5.2 5.2L3.5 17.5l3 3 6-6a4 4 0 0 0 5.2-5.2l-2.5 2.5-2.5-.5-.5-2.5z" />
		{:else}
			<circle cx="12" cy="8" r="4" /><path d="M4 21c.8-4.3 4-6.5 8-6.5s7.2 2.2 8 6.5" />
		{/if}
	</svg>
{/snippet}

{#if standard}
	<StandardHome bind:this={standardHome} items={standardItems} {wall} />
{:else if q}
	<div class="rx-backdrop" class:has-hole={pipVideo}></div>
	<div class="rx-rails" aria-hidden="true"></div>
	<TopBar title="Home" />
	<MiniTV />

	<nav class="qnav">
		{#each tiles.slice(navTop, navTop + NAV_ROWS) as tile, offset (tile.label)}
			<button
				class="rx-row"
				class:chosen={qFocus === 'nav' && navTop + offset === navIndex}
				class:open={qFocus !== 'nav' && navTop + offset === navIndex}
				onclick={() => {
					qFocus = 'nav';
					if (navTop + offset === navIndex) tile.run();
					else navIndex = navTop + offset;
				}}><span class="grow">{tile.label}</span></button
			>
		{/each}
	</nav>
	<div class="qnav-fade" aria-hidden="true"></div>

	<section class="qwall">
		<h2>On Now</h2>
		<p class="qblurb">{qFocus === 'nav' ? tiles[navIndex].blurb : 'Press SELECT to watch. ◀ goes back to the menu.'}</p>
		<div class="qtiles">
			{#each wall as item, i (item.channel.id)}
				<button
					class="qtile"
					class:chosen={qFocus === 'wall' && i === wallIndex}
					style:--hue={(i * 37) % 360}
					onclick={() => {
						if (qFocus === 'wall' && i === wallIndex) watch(item.channel);
						else {
							qFocus = 'wall';
							wallIndex = i;
						}
					}}
				>
					<span class="qnum">{item.channel.logical_channel_number ?? ''}</span>
					<span class="qchan">{item.channel.name}</span>
					<span class="qtitle">{item.entry?.programme.title ?? 'No information'}</span>
					{#if item.entry}
						<span class="qwhen">{clock(item.entry.from)} – {clock(item.entry.to)}</span>
						<span class="qbar"><i style:width="{Math.min(100, Math.max(0, ((rx.now - item.entry.from) / (item.entry.to - item.entry.from)) * 100))}%"></i></span>
					{/if}
				</button>
			{/each}
		</div>
	</section>
{:else}
	<div class="rx-backdrop" class:has-hole={pipVideo}></div>

	<header class="head">
		<span class="mark" aria-label="DVBZig TV">DVBZig<span>TV</span></span>
		<span class="title">Home</span>
		<nav class="icons">
			{#each sections as section (section.label)}
				<button title={section.label} aria-label={section.label} onclick={section.run}>{@render icon(section.art)}</button>
			{/each}
		</nav>
	</header>

	<p class="blurb">{blurb}</p>

	<MiniTV />

	<div class="searchrow">
		<button class="search" class:chosen={index === -1} onclick={() => go('search')}>
			<span class="glass">{@render icon('search')}</span>
			<span class="placeholder">Search by programme title…</span>
		</button>
		<time class="clock">{clock(rx.now)} {tvDate(rx.now)}</time>
	</div>

	<div class="board">
		{#each tiles as tile, i (tile.label)}
			<button
				class="tile"
				class:chosen={i === index}
				onclick={() => {
					if (i === index) tile.run();
					else index = i;
				}}
			>
				<span class="art">
					{#if tile.art === 'guide'}
						<span class="mini-guide">
							{#each preview as channel (channel.id)}
								<span><b>{channel.logical_channel_number ?? ''}</b>{channel.name}</span>
							{/each}
						</span>
					{:else}
						<span class="glyph art-{tile.art}">{@render icon(tile.art)}</span>
					{/if}
				</span>
				<span class="label">{tile.label}</span>
			</button>
		{/each}
	</div>
{/if}

<style>
	.head {
		position: absolute;
		left: var(--rx-margin);
		top: 3.4cqh;
		display: flex;
		align-items: center;
		gap: 2.2cqw;
		height: 7cqh;
	}
	.mark { font-size: 5cqh; font-weight: 700; letter-spacing: -0.03em; color: #5fa8ff; text-shadow: 0 0 1cqh #3f8cff66; }
	.mark span { font-size: 2cqh; font-weight: 600; margin-left: 0.2cqw; vertical-align: 2cqh; }
	.title { font-size: 3.6cqh; font-weight: 700; margin-right: 2.6cqw; }
	.icons { display: flex; align-items: center; }
	.icons button {
		display: grid;
		place-items: center;
		width: 5.2cqw;
		height: 6cqh;
		padding: 0;
		border: 0;
		border-left: 1px solid #ffffff22;
		background: none;
		color: #4c9cf2;
	}
	.icons button:first-child { border-left: 0; }
	.icons button:hover { color: var(--rx-yellow); }
	.icons svg { width: 4.4cqh; height: 4.4cqh; }

	svg { fill: none; stroke: currentColor; stroke-width: 1.9; stroke-linecap: round; stroke-linejoin: round; }
	svg :global(.fill) { fill: currentColor; stroke: none; }

	.blurb {
		position: absolute;
		left: var(--rx-margin);
		top: 15.6cqh;
		width: calc(var(--rx-tv-x) - var(--rx-margin) - 2cqw);
		margin: 0;
		font-size: var(--rx-text);
		line-height: 1.3;
	}

	.searchrow {
		position: absolute;
		left: var(--rx-margin);
		right: var(--rx-right);
		top: 34.6cqh;
		display: flex;
		align-items: flex-end;
		height: 5.6cqh;
	}
	.search {
		display: flex;
		align-items: stretch;
		width: 50cqw;
		height: 100%;
		padding: 0;
		border: 1px solid #3d7cd0;
		border-bottom: 0;
		background: #0c2a5e;
		text-align: left;
	}
	.glass { display: grid; place-items: center; width: 3.4cqw; background: #2f6fc6; color: #fff; }
	.glass svg { width: 3.4cqh; height: 3.4cqh; stroke-width: 2.4; }
	.placeholder { display: flex; align-items: center; padding: 0 1cqw; font-size: var(--rx-text); color: #dbe8ff; }
	.search.chosen { outline: 0.5cqh solid var(--rx-yellow); outline-offset: -0.5cqh; }
	.clock { margin-left: auto; align-self: center; color: var(--rx-title); font-size: 3cqh; }

	.board {
		position: absolute;
		left: var(--rx-margin);
		right: var(--rx-right);
		top: 40.2cqh;
		height: 52cqh;
		display: grid;
		grid-template-columns: repeat(4, 1fr);
		grid-template-rows: repeat(2, 1fr);
		gap: 5.2cqh 1.8cqw;
		padding: 4cqh 1.4cqw 3.6cqh;
		border-top: 1px solid #3d7cd0;
		background: linear-gradient(180deg, #1d4f97, #163f80 60%, #12366f);
	}
	.tile {
		position: relative;
		display: flex;
		flex-direction: column;
		padding: 0;
		border: 0;
		border-radius: 0;
		background: none;
		overflow: visible;
	}
	.art {
		flex: 1 1 auto;
		display: grid;
		place-items: center;
		overflow: hidden;
		background: linear-gradient(180deg, #f1f5fa, #c9d4e2);
	}
	.label {
		flex: 0 0 5.6cqh;
		display: grid;
		place-items: center;
		background: linear-gradient(180deg, #2d63ad, #23559a);
		font-size: var(--rx-text);
		white-space: nowrap;
	}
	/* The yellow frame sits just outside the tile. */
	.tile.chosen::after {
		content: '';
		position: absolute;
		inset: -0.8cqh -0.5cqw;
		border: 0.55cqh solid var(--rx-yellow);
		pointer-events: none;
	}

	.glyph { display: grid; place-items: center; width: 10cqh; height: 10cqh; border-radius: 50%; background: radial-gradient(circle at 50% 35%, #4aa0ff, #0b4fb0 75%); color: #fff; box-shadow: 0 0.6cqh 1.4cqh #0a2a5a66; }
	.glyph svg { width: 6cqh; height: 6cqh; }
	.art-favourites { background: radial-gradient(circle at 50% 35%, #ffe066, #e0a400 75%); color: #4b3000; }
	.art-signout { background: radial-gradient(circle at 50% 35%, #9fb3cc, #4f6684 75%); }

	.mini-guide {
		display: grid;
		align-self: stretch;
		justify-self: stretch;
		align-content: center;
		gap: 0.3cqh;
		padding: 0.8cqh 0.8cqw;
		background: #1a4a90;
		font-size: 1.9cqh;
		line-height: 2.2cqh;
	}
	.mini-guide span { display: flex; gap: 0.6cqw; padding: 0 0.5cqw; background: #2c63b2; white-space: nowrap; overflow: hidden; }
	.mini-guide b { font-weight: 400; color: #cfe2ff; }

	/* ---- Q look (menu-1panel in the Slyk Q skin): list at 90 px from the
	   left, 364 px wide, 78 px rows; ten 252×332 tiles in two rows on the
	   right under a "Today's Top Picks"-style heading. ---- */
	.qnav { position: absolute; left: 4.69cqw; top: 46.3cqh; width: 18.96cqw; }
	.qnav .rx-row { font-size: var(--rx-text); }
	:global(.rx-stage[data-theme='q']) .qnav .rx-row.chosen { background: var(--rx-q-select-short); }
	.qnav .rx-row.open { background: #ffffff14; }
	.qnav-fade { position: absolute; left: 4.69cqw; width: 18.96cqw; bottom: 0; height: 6cqh; background: linear-gradient(#023b7c00, #023d7efa); pointer-events: none; }

	.qwall { position: absolute; left: 27.97cqw; right: 3.9cqw; top: 13cqh; bottom: 2cqh; }
	.qwall h2 { margin: 0; font-size: 3.89cqh; font-weight: 400; text-shadow: 0.1cqw 0.2cqh 0 #0006; }
	.qblurb { margin: 1.2cqh 0 0; height: 15.8cqh; font-size: var(--rx-text); color: #dbe9f8; }
	.qtiles {
		display: grid;
		grid-template-columns: repeat(5, 13.125cqw);
		grid-auto-rows: 30.74cqh;
		gap: 1.11cqh 0.625cqw;
	}
	.qtile {
		position: relative;
		display: flex;
		flex-direction: column;
		align-items: flex-start;
		padding: 1.6cqh 0.9cqw 1.4cqh;
		border: 0;
		background:
			linear-gradient(180deg, #ffffff00 40%, #00000099),
			linear-gradient(160deg, hsl(calc(205 + var(--hue) / 8) 80% 46%), hsl(calc(215 + var(--hue) / 10) 85% 22%));
		box-shadow: 0 0 0 0.28cqw #ffffff1f, 0 0.8cqh 1.8cqh #0006;
		text-align: left;
		overflow: hidden;
		transition: transform 0.12s ease-out;
	}
	.qtile.chosen { transform: scale(1.05); box-shadow: 0 0 0 0.32cqw #fff, 0 1.2cqh 3cqh #000a; z-index: 2; }
	.qnum { font-size: 5.2cqh; font-weight: 700; line-height: 1; opacity: 0.35; }
	.qchan { margin-top: 0.6cqh; font-size: 2.3cqh; color: #dbe9f8; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; max-width: 100%; }
	.qtitle { margin-top: auto; font-size: 2.7cqh; font-weight: 500; line-height: 1.2; display: -webkit-box; -webkit-line-clamp: 3; line-clamp: 3; -webkit-box-orient: vertical; overflow: hidden; }
	.qwhen { margin-top: 0.6cqh; font-size: 2cqh; color: #c6dcf2; }
	.qbar { align-self: stretch; height: 0.6cqh; margin-top: 0.8cqh; background: #ffffff33; }
	.qbar i { display: block; height: 100%; background: #44c1fb; }
</style>
