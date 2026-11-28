<script lang="ts">
	import { type Entry } from '../../../src/lib/guide-grid';
	import { pushDigit } from '../lib/digits.svelte';
	import type { RemoteCommand } from '../lib/remote';
	import {
		channelByNumber,
		clock,
		guide,
		hasReminder,
		hostSubtitles,
		isFavourite,
		isHd,
		isRadio,
		nativeVideo,
		neighbour,
		rx,
		say,
		setPreference,
		toggleFavourite,
		tune,
	} from '../lib/receiver.svelte';
	import { dayName, minutesLabel } from '../lib/time';

	let bannerVisible = $state(true);
	let expanded = $state(false);
	let browseChannel = $state(rx.current);
	let browseIndex = $state(0);
	let poke = $state(0);

	const channel = $derived(browseChannel ?? rx.current);
	const browsingOther = $derived(Boolean(channel && rx.current && channel.id !== rx.current.id));
	const upcoming = $derived<Entry[]>(channel ? guide.upcoming(channel.id, rx.now, 12) : []);
	const shown = $derived(upcoming[Math.min(browseIndex, Math.max(upcoming.length - 1, 0))] ?? null);
	const following = $derived(upcoming[Math.min(browseIndex, Math.max(upcoming.length - 1, 0)) + 1] ?? null);
	const shownIsNow = $derived(Boolean(shown && shown.from <= rx.now));
	const progress = $derived(shown && shownIsNow ? Math.min(100, Math.max(0, ((rx.now - shown.from) / (shown.to - shown.from)) * 100)) : 0);
	const current = $derived(rx.current ? guide.at(rx.current.id, rx.now) : null);

	function label(entry: Entry | null) {
		if (!entry) return '';
		if (entry.from <= rx.now) return 'Now';
		if (entry === upcoming[1] || (upcoming[0] && upcoming[0].from > rx.now && entry === upcoming[0])) return 'Next';
		const day = dayName(entry.from, rx.now);
		return day === 'Today' ? 'Later' : day;
	}

	function show() {
		bannerVisible = true;
		poke += 1;
	}

	function hide() {
		bannerVisible = false;
		expanded = false;
		browseChannel = rx.current;
		browseIndex = 0;
	}

	// The banner tidies itself away, unless the viewer is reading the details.
	$effect(() => {
		void poke;
		if (!bannerVisible || expanded) return;
		const timer = setTimeout(hide, (browsingOther || browseIndex ? 10 : rx.prefs.bannerSeconds) * 1000);
		return () => clearTimeout(timer);
	});

	// Follow channel changes made elsewhere (guide, reminders, start-up).
	let lastCurrent = rx.current?.id;
	$effect(() => {
		const id = rx.current?.id;
		if (id === lastCurrent) return;
		lastCurrent = id;
		browseChannel = rx.current;
		browseIndex = 0;
		show();
	});

	function zap(offset: number) {
		const next = neighbour(rx.current, offset);
		if (next) void tune(next);
		show();
	}

	function browse(offset: number) {
		browseChannel = neighbour(channel, offset);
		browseIndex = 0;
		show();
	}

	function select() {
		if (!bannerVisible) return show();
		if (shown && !shownIsNow && channel) {
			rx.info = { channel, entry: shown };
			rx.infoReturn = 'live';
			rx.surface = 'info';
			return;
		}
		if (browsingOther && channel) {
			void tune(channel);
			return;
		}
		hide();
	}

	export function handle(command: RemoteCommand): boolean {
		switch (command.type) {
			case 'digit':
				pushDigit(command.value, (value) => {
					const found = channelByNumber(Number(value));
					if (found) void tune(found);
					else say(`There is no channel ${value}`);
				});
				show();
				return true;
			case 'up':
				browse(1);
				return true;
			case 'down':
				browse(-1);
				return true;
			case 'channel-up':
				zap(1);
				return true;
			case 'channel-down':
				zap(-1);
				return true;
			case 'left':
				browseIndex = Math.max(0, browseIndex - 1);
				show();
				return true;
			case 'right':
				browseIndex = Math.min(browseIndex + 1, Math.max(upcoming.length - 1, 0));
				show();
				return true;
			case 'select':
				select();
				return true;
			case 'info':
				if (!bannerVisible) {
					show();
					expanded = true;
				} else expanded = !expanded;
				poke += 1;
				return true;
			case 'green':
			case 'favourite':
				toggleFavourite(channel);
				show();
				return true;
			case 'subtitles':
				if (!hostSubtitles) say('Subtitles are not available in this player');
				else {
					setPreference('subtitles', !rx.prefs.subtitles);
					say(rx.prefs.subtitles ? 'Subtitles on' : 'Subtitles off');
				}
				return true;
			case 'back':
				if (bannerVisible) hide();
				else if (rx.previous) void tune(rx.previous);
				return true;
			default:
				return false;
		}
	}
</script>

<div class="live" class:native={nativeVideo && rx.current && !isRadio(rx.current)}>
	{#if rx.current && isRadio(rx.current)}
		<div class="rx-backdrop"></div>
		<div class="radio">
			<span class="radio-label">RADIO</span>
			<strong>{rx.current.name}</strong>
			{#if current}<span>{current.programme.title}</span>{/if}
		</div>
	{:else if !nativeVideo}
		<div class="nopicture">
			<div class="box">
				<h1>Live TV plays in the DVBZig TV app</h1>
				<p>This web browser can show the TV Guide, Planner and Search, but it cannot play broadcast television. Open DVBZig TV on your Android TV box or Linux desktop to watch.</p>
				<p class="soft">Press GUIDE (or G) to browse what is on.</p>
			</div>
		</div>
	{:else if rx.playback === 'error'}
		<div class="nopicture"><div class="box"><h1>No picture</h1><p>{rx.playbackError || 'This channel could not be played.'}</p><p class="soft">Press SELECT on another channel, or CH+ / CH− to try again.</p></div></div>
	{/if}

	{#if bannerVisible && channel}
		<section class="banner" class:expanded aria-live="polite">
			<div class="ident">
				<span class="num">{channel.logical_channel_number ?? '—'}</span>
				<span class="name">{channel.name}</span>
				<span class="tags">
					{#if isHd(channel) && !isRadio(channel)}<span class="rx-flag">HD</span>{/if}
					{#if isFavourite(channel)}<span class="rx-star">★</span>{/if}
				</span>
			</div>
			<div class="body">
				{#if shown}
					<div class="line">
						<span class="when">{label(shown)}</span>
						<strong class="title">{shown.programme.title}</strong>
						<span class="range">{clock(shown.from)} – {clock(shown.to)}</span>
					</div>
					{#if shownIsNow}
						<div class="progress"><span style="width: {progress}%"></span></div>
						<div class="meta">{minutesLabel(shown.to - rx.now)} left{#if shown.programme.has_subtitles}<span class="rx-flag">S</span>{/if}{#if shown.programme.has_audio_description}<span class="rx-flag">AD</span>{/if}</div>
					{:else}
						<div class="meta">
							Starts in {minutesLabel(shown.from - rx.now)}{#if hasReminder(shown.programme.id)}<span class="rx-flag rx-star">REMINDER SET</span>{/if}
						</div>
					{/if}
					{#if expanded}
						<p class="synopsis">{shown.programme.subtitle && !shown.programme.description.startsWith(shown.programme.subtitle) ? `${shown.programme.subtitle}. ` : ''}{shown.programme.description || 'No synopsis was broadcast for this programme.'}</p>
					{:else if following}
						<div class="next"><span class="when">{label(following)}</span><span class="title">{following.programme.title}</span><span class="range">{clock(following.from)}</span></div>
					{/if}
				{:else}
					<div class="line"><strong class="title">{guide.pending ? 'Loading programme information…' : 'No programme information'}</strong></div>
				{/if}
				<div class="hint">
					{#if shown && !shownIsNow}<b>SELECT for options</b> · {:else if browsingOther}<b>SELECT to watch</b> · {/if}
					◀ ▶ later programmes · ▲ ▼ other channels · i {expanded ? 'less' : 'more'} info
					{#if rx.playback === 'tuning' && !browsingOther} · <span class="tuning">Tuning…</span>{/if}
				</div>
			</div>
			<time class="clock">{clock(rx.now)}</time>
		</section>
	{/if}
</div>

<style>
	.live { position: absolute; inset: 0; background: #000; }
	.live.native { background: transparent; }

	.nopicture { position: absolute; inset: 0; display: grid; place-items: center; background: radial-gradient(ellipse at 50% 35%, #0d2a55, #000 70%); }
	.box {
		width: 58cqw;
		padding: 3cqh 3cqw;
		border: 1px solid var(--rx-line);
		background: linear-gradient(180deg, #1564b8f2, #0a3f87f2);
		box-shadow: 0 2cqh 6cqh #000a;
		text-align: center;
	}
	.box h1 { margin: 0 0 1.5cqh; font-size: 3.4cqh; font-weight: 600; }
	.box p { margin: 0.8cqh 0; font-size: 2.5cqh; line-height: 1.45; }
	.box .soft { color: var(--rx-soft); font-size: 2.1cqh; }

	.radio { position: absolute; inset: 0 0 30cqh; display: grid; place-content: center; justify-items: center; gap: 1.5cqh; text-align: center; }
	.radio-label { color: var(--rx-yellow); font-size: 2.2cqh; font-weight: 700; letter-spacing: 0.3em; }
	.radio strong { font-size: 7cqh; font-weight: 700; }
	.radio span:last-child { color: var(--rx-soft); font-size: 3cqh; }

	.banner {
		position: absolute;
		left: var(--rx-margin);
		right: var(--rx-margin);
		bottom: 5cqh;
		display: grid;
		grid-template-columns: 24cqw minmax(0, 1fr) auto;
		min-height: 22cqh;
		border-top: 1px solid var(--rx-line);
		background: linear-gradient(180deg, #0f56a8f0, #073576f5);
		box-shadow: 0 1.5cqh 4cqh #000c;
	}
	.ident {
		display: grid;
		align-content: center;
		gap: 0.6cqh;
		padding: 2cqh 1.8cqw;
		border-right: 1px solid #0a3a7d;
		background: linear-gradient(180deg, #2a74c2, #135aa8);
	}
	.ident .num { color: var(--rx-yellow); font-size: 6cqh; font-weight: 700; line-height: 1; font-variant-numeric: tabular-nums; }
	.ident .name { font-size: 3cqh; font-weight: 600; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
	.ident .tags { display: flex; gap: 0.8cqw; align-items: center; min-height: 2.6cqh; font-size: 2.6cqh; }

	.body { display: grid; align-content: start; gap: 0.9cqh; padding: 2.2cqh 2cqw 1.6cqh; min-width: 0; }
	.line { display: flex; align-items: baseline; gap: 1.4cqw; min-width: 0; }
	.when { flex: 0 0 auto; color: var(--rx-yellow); font-size: 2.4cqh; font-weight: 700; text-transform: uppercase; letter-spacing: 0.06em; }
	.line .title { flex: 1 1 auto; min-width: 0; font-size: 3.6cqh; font-weight: 600; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
	.range { flex: 0 0 auto; font-size: 2.6cqh; color: #eaf3ff; }
	.progress { height: 0.9cqh; background: #04224f; border: 1px solid #3f83cf; }
	.progress span { display: block; height: 100%; background: linear-gradient(180deg, #fff, #cfe3ff); }
	.meta { display: flex; gap: 1cqw; align-items: center; color: var(--rx-soft); font-size: 2.2cqh; }
	.next { display: flex; align-items: baseline; gap: 1.4cqw; min-width: 0; margin-top: 0.4cqh; color: #dbe9ff; font-size: 2.6cqh; }
	.next .when { color: var(--rx-soft); }
	.next .title { flex: 1 1 auto; min-width: 0; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
	.synopsis { margin: 0.4cqh 0 0; font-size: 2.5cqh; line-height: 1.45; display: -webkit-box; -webkit-line-clamp: 4; line-clamp: 4; -webkit-box-orient: vertical; overflow: hidden; }
	.hint { margin-top: 0.4cqh; color: var(--rx-soft); font-size: 1.8cqh; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
	.hint b { color: #fff; }
	.tuning { color: var(--rx-yellow); }
	.clock { align-self: start; padding: 2.2cqh 1.8cqw 0 0; font-size: 2.6cqh; color: #eaf3ff; }
</style>
