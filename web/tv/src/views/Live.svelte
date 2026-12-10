<script lang="ts">
	import { type Entry } from '../../../src/lib/guide-grid';
	import StandardBanner from '../components/StandardBanner.svelte';
	import { pushDigit } from '../lib/digits.svelte';
	import type { RemoteCommand } from '../lib/remote';
	import {
		channelByNumber,
		clock,
		guide,
		hasReminder,
		hostRemote,
		hostAudioDescription,
		hostSubtitles,
		isFavourite,
		isHd,
		isRadio,
		neighbour,
		reconnectNow,
		rx,
		say,
		setPreference,
		toggleFavourite,
		tune,
		videoSupported,
	} from '../lib/receiver.svelte';
	import { dayName, minutesLabel } from '../lib/time';
	import { canSwitchToSecureAddress, switchToSecureAddress } from '../lib/wasm-player/engine';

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

	/// The banner shows three programmes at a time, keeping the selected one in view.
	/// Widths are the skin's 738, 376 and 380 px cells on a 1920 px stage.
	const WIDTHS = ['38.44cqw', '19.58cqw', '19.79cqw'];
	const stripStart = $derived(Math.max(0, Math.min(browseIndex - 2, upcoming.length - 3)));
	const strip = $derived(upcoming.slice(stripStart, stripStart + 3));

	const q = $derived(rx.prefs.theme === 'q');
	const nextShown = $derived(following ?? null);

	/// The skin's RunningText: after six seconds a description too long for
	/// its box scrolls up one (1080-line) pixel every 80 ms, once.
	function runningText(node: HTMLElement) {
		let timer: ReturnType<typeof setInterval> | undefined;
		const start = setTimeout(() => {
			const step = node.clientHeight / 189;
			let at = 0;
			timer = setInterval(() => {
				const end = node.scrollHeight - node.clientHeight;
				if (at >= end) return clearInterval(timer);
				at = Math.min(end, at + step);
				node.scrollTop = at;
			}, 80);
		}, 6000);
		return {
			destroy() {
				clearTimeout(start);
				if (timer) clearInterval(timer);
			},
		};
	}

	function shortDate(ms: number) {
		const d = new Date(ms);
		return `${['Su', 'Mo', 'Tu', 'We', 'Th', 'Fr', 'Sa'][d.getDay()]} ${String(d.getDate()).padStart(2, '0')}/${String(d.getMonth() + 1).padStart(2, '0')}`;
	}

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

	function retry() {
		if (!rx.current) return;
		if (rx.link.down) return reconnectNow();
		if (switchToSecureAddress()) return;
		void tune(rx.current);
	}

	function select() {
		if (rx.playback === 'error' && rx.current) {
			if (rx.link.down) return reconnectNow();
			if (switchToSecureAddress()) return;
			void tune(rx.current);
			show();
			return;
		}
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
			case 'audio-description':
				if (!hostAudioDescription) say('Audio description is not available in this player');
				else {
					setPreference('audioDescription', !rx.prefs.audioDescription);
					say(rx.prefs.audioDescription ? 'Audio description on' : 'Audio description off');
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

<div class="live" class:native={videoSupported && rx.current && !isRadio(rx.current)}>
	{#if rx.current && isRadio(rx.current)}
		<div class="rx-backdrop"></div>
		<div class="radio">
			<span class="radio-label">RADIO</span>
			<strong>{rx.current.name}</strong>
			{#if current}<span>{current.programme.title}</span>{/if}
		</div>
	{:else if !videoSupported}
		<div class="nopicture">
			<div class="box">
				<h1>Live TV plays in the DVBZig TV app</h1>
				<p>This browser cannot play broadcast television. Open DVBZig TV in a supported browser, or on your Android TV box or Linux desktop, to watch.</p>
				<p class="soft">Press GUIDE (or G) to browse what is on.</p>
			</div>
		</div>
	{:else if rx.playback === 'error'}
		<!-- svelte-ignore a11y_click_events_have_key_events -->
		<!-- svelte-ignore a11y_no_static_element_interactions -->
		<div class="nopicture" onclick={retry}>
			{#if rx.link.down}
				<div class="box">
					<h1>{rx.link.offline ? 'This TV is offline' : 'No connection'}</h1>
					<p>{rx.link.offline ? 'This TV has lost its network connection.' : `Lost the connection to DVBZig at ${window.location.host}.`} {rx.current?.name ?? 'The channel'} will come back by itself when it reconnects.</p>
					<p class="soft">{rx.link.trying || !rx.link.retryIn ? 'Reconnecting…' : `Trying again in ${rx.link.retryIn} s. Press SELECT to try now.`}</p>
				</div>
			{:else}
				<div class="box"><h1>{rx.endedByAdmin ? 'Stream ended' : 'No picture'}</h1><p>{rx.playbackError || 'This channel could not be played.'}</p>{#if !canSwitchToSecureAddress()}<p class="soft">Press SELECT to {rx.endedByAdmin ? 'watch again' : 'retry'}, or CH+ / CH− to change channel.</p>{/if}</div>
			{/if}
		</div>
	{/if}

	{#if bannerVisible && channel && rx.prefs.theme === 'standard'}
		<StandardBanner {channel} {shown} {following} label={label(shown)} {expanded} {browsingOther} />
	{:else if bannerVisible && channel && q}
		<!-- Q look: the Slyk Q skin's InfoBar (infobar1.png from y 724 over a
		     black glass band from y 760). INFO adds its SecondInfoBar strip
		     across the top with the service's technical details. -->
		{#if expanded}
			<section class="qtop" aria-label="Service details">
				<div class="qtop-left">
					<span>{channel.multiplex_name || 'Multiplex'} · {(channel.frequency_hz / 1e6).toFixed(1)} MHz</span>
					<span>{channel.delivery_system || 'DVB-T'} · Service {channel.logical_channel_number ?? '—'}</span>
				</div>
				<div class="qtop-mid">
					<span><b>Video:</b> {isRadio(channel) ? 'None' : isHd(channel) ? 'HD' : 'SD'}</span>
					<span><b>Player:</b> {rx.playback}</span>
				</div>
				<div class="qtop-right">
					<span>{channel.transmitter_site || 'Transmitter'}</span>
					<span>{channel.provider || channel.name}</span>
				</div>
			</section>
		{/if}
		<section class="qband" aria-live="polite">
			<i class="qarrow up" aria-hidden="true"></i>
			<div class="qchan">
				<span>{channel.name}{#if isFavourite(channel)}<i class="rx-star"> ★</i>{/if}</span>
				{#if rx.playback === 'tuning' && !browsingOther}<small>Tuning…</small>{:else if browsingOther}<small>SELECT to watch</small>{/if}
			</div>
			<i class="qarrow down" aria-hidden="true"></i>
			<time class="qdate">{clock(rx.now)} {shortDate(rx.now)}</time>

			<div class="qlogo"><b>{channel.logical_channel_number ?? ''}</b></div>
			{#if shown}
				{#if shownIsNow}<div class="qprogress"><i style:width="{progress}%"></i></div>{/if}
				<div class="qstart">
					<b>{shownIsNow ? clock(shown.from) : `${label(shown)} ${clock(shown.from)}`}</b>
					{#if !isRadio(channel)}<i class="rx-qicon {isHd(channel) ? 'hd' : 'sd'}"></i><i class="rx-qicon w"></i>{/if}
					{#if shown.programme.has_subtitles}<i class="rx-qicon s"></i>{/if}
					{#if shown.programme.has_audio_description}<i class="rx-qicon ad"></i>{/if}
				</div>
				<h2 class="qnow">{shown.programme.title}</h2>
				{#if hasReminder(shown.programme.id)}<i class="rx-badge qrec">R</i>{/if}
				{#key `${channel.id}|${shown.programme.id}`}
					<p class="qdesc" use:runningText>{shown.programme.subtitle && !shown.programme.description.startsWith(shown.programme.subtitle) ? `${shown.programme.subtitle}. ` : ''}{shown.programme.description || (shownIsNow ? `Started ${minutesLabel(rx.now - shown.from)} ago` : '')}</p>
				{/key}
			{:else}
				<h2 class="qnow">{guide.pending ? 'Loading programme information…' : 'No programme information'}</h2>
			{/if}
			{#if nextShown}
				<div class="qnext">{nextShown.programme.title}</div>
				<div class="qnext-at">{clock(nextShown.from)}</div>
			{/if}
			<div class="qkeys">
				<span>▲▼ Channels</span><span>◀▶ Later</span>
				{#if hostRemote.guide}<span>{hostRemote.guide} Guide</span>{/if}
				{#if hostRemote.home}<span>{hostRemote.home} Home</span>{/if}
				{#if hostRemote.infoKey}<span>i Details</span>{/if}
			</div>
		</section>
	{:else if bannerVisible && channel}
		<section class="banner" aria-live="polite">
			{#if expanded}
				<div class="synopsis">
					{#if shown}
						<div class="syn-head">
							<span class="at">{clock(shown.from)}</span>
							<span class="t">{shown.programme.title}</span>
							<span class="codes">{[isHd(channel) && !isRadio(channel) ? 'HD' : '', 'W', shown.programme.has_subtitles ? 'S' : '', shown.programme.has_audio_description ? 'AD' : ''].filter(Boolean).join(',')}</span>
						</div>
						<p>{shown.programme.subtitle && !shown.programme.description.startsWith(shown.programme.subtitle) ? `${shown.programme.subtitle}. ` : ''}{shown.programme.description || 'No synopsis was broadcast for this programme.'}</p>
					{:else}
						<p>No programme information</p>
					{/if}
				</div>
			{/if}
			<div class="chanbar">
				<span class="chan">{channel.logical_channel_number ?? ''} {channel.name}{#if isFavourite(channel)}<i class="rx-star"> ★</i>{/if}</span>
				{#if rx.playback === 'tuning' && !browsingOther}<span class="tuning">Tuning…</span>{/if}
				<time>{clock(rx.now)} {shortDate(rx.now)}</time>
			</div>
			{#if strip.length}
				<div class="timeline">
					{#each strip as entry, i (entry.programme.id)}
						<span style:flex="0 0 {WIDTHS[i]}">{entry.from <= rx.now ? `Started ${minutesLabel(rx.now - entry.from)} ago` : clock(entry.from)}</span>
					{/each}
				</div>
				<div class="cells">
					{#each strip as entry, i (entry.programme.id)}
						<span
							class="cell"
							class:chosen={entry === shown}
							style:flex="0 0 {WIDTHS[i]}">{#if hasReminder(entry.programme.id)}<i class="rx-badge">R</i>{/if}{entry.programme.title}</span
						>
					{/each}
					{#if upcoming.length > stripStart + strip.length}<span class="more" aria-hidden="true"></span>{/if}
				</div>
			{:else}
				<div class="cells"><span class="cell empty">{guide.pending ? 'Loading programme information…' : 'No programme information'}</span></div>
			{/if}
			<div class="keys">
				<span>▲▼ Channels</span><span>◀▶ Time</span>
				{#if browsingOther}<span>SELECT Watch</span>{:else if shown && !shownIsNow}<span>SELECT Options</span>{/if}
				<span class="right">
					{#if hostRemote.guide}<span>{hostRemote.guide} Guide</span>{/if}
					{#if hostRemote.home}<span>{hostRemote.home} Home</span>{/if}
					{#if hostRemote.colourKeys}<span><i class="rx-dot green"></i> Favourite</span>{/if}
					{#if hostRemote.infoKey}<span><b class="i">i</b> Info</span>{/if}
				</span>
			</div>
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

	/* The now-and-next banner, laid out on a 1920×1080 grid (geometry from the
	   Slyk 1080 Enigma2 skin, a community recreation of the Sky+HD bar): a flat
	   navy panel 162 px in from each side and 69 px off the bottom, 234 px
	   tall, with an inset channel bar, a time row, 54 px programme cells and a
	   key line. 1 px = 0.0521cqw across, 0.0926cqh down. */
	.banner {
		--bn-blue: #7eaeef;
		--bn-bar: linear-gradient(180deg, #194285, #0a2858);
		position: absolute;
		left: 8.44cqw;
		right: 8.44cqw;
		bottom: 6.39cqh;
		display: flex;
		flex-direction: column;
		padding: 0.74cqh 0.36cqw 0;
		background: #081a3df2;
		font-size: 3.6cqh;
		line-height: 1.15;
	}
	.synopsis { min-height: 16cqh; padding: 0.8cqh 0.8cqw 1.2cqh; margin-bottom: 0.74cqh; background: #0a2858; }
	.syn-head { display: flex; gap: 2.4cqw; color: var(--bn-blue); }
	.syn-head .t { flex: 1 1 auto; min-width: 0; color: #fff; font-weight: 700; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
	.synopsis p { margin: 0.4cqh 0 0; font-size: 3.15cqh; line-height: 1.3; display: -webkit-box; -webkit-line-clamp: 3; line-clamp: 3; -webkit-box-orient: vertical; overflow: hidden; }
	.chanbar { display: flex; align-items: center; gap: 2cqw; flex: 0 0 5cqh; padding: 0 0.78cqw 0 0.83cqw; background: var(--bn-bar); }
	.chan { font-size: 3.9cqh; font-weight: 700; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
	.chan i { font-style: normal; }
	.chanbar time { margin-left: auto; color: var(--bn-blue); white-space: nowrap; }
	.tuning { color: var(--rx-yellow); }
	/* Cells start 39 px into the panel with 12 px gutters; text sits 12 px in. */
	.timeline, .cells { display: flex; gap: 0.625cqw; padding-left: 1.67cqw; }
	.timeline { flex: 0 0 5.37cqh; align-items: center; color: var(--bn-blue); }
	.timeline span { padding-left: 0.625cqw; white-space: nowrap; overflow: hidden; }
	.cells { flex: 0 0 5cqh; align-items: stretch; }
	.cell { display: flex; align-items: center; padding: 0 0.625cqw; background: var(--bn-bar); white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
	.cell.chosen { background: linear-gradient(180deg, #f4d022, #f5c218 45%, #f0ae1c); color: #133171; font-size: 3.9cqh; font-weight: 700; }
	.cell.empty { flex: 1 1 auto; color: var(--bn-blue); }
	.more { flex: 0 0 1.35cqw; margin-left: -0.27cqw; align-self: center; height: 2.8cqh; background: linear-gradient(180deg, #8fbdeb, #73ade7); clip-path: polygon(0 0, 100% 50%, 0 100%); }
	.keys { display: flex; align-items: center; gap: 2.4cqw; flex: 0 0 5.56cqh; padding: 0 0.78cqw 0 1.61cqw; color: var(--bn-blue); white-space: nowrap; }
	.keys .right { margin-left: auto; display: flex; align-items: center; gap: 2.4cqw; }
	.keys .right > span { display: flex; align-items: center; gap: 0.6cqw; }
	.keys .i { display: inline-grid; place-items: center; width: 3.3cqh; height: 3.3cqh; border: 0.25cqh solid currentColor; border-radius: 50%; font-size: 2.4cqh; font-style: italic; font-weight: 700; }

	/* ---- Q look. Positions are the Slyk Q InfoBar's 1920×1080 pixels,
	   measured from the top of infobar1.png (y 724), as cqw / cqh. ---- */
	.qband {
		position: absolute;
		left: 0;
		right: 0;
		bottom: 0;
		height: 34.72cqh;
		background:
			url('/tv/themes/q/infobar1.png') 0 0 / 100% 100% no-repeat,
			linear-gradient(#0000 3.33cqh, #000000b3 3.33cqh);
		font-size: 3.06cqh;
		line-height: 1.3;
	}
	.qchan { position: absolute; left: 0.94cqw; width: 20.63cqw; top: 11.85cqh; height: 7.5cqh; display: grid; align-content: center; justify-items: end; text-align: right; }
	.qchan span { max-width: 100%; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
	.qchan i { font-style: normal; }
	.qchan small { color: var(--rx-cyan); font-size: 2.4cqh; }
	.qarrow { position: absolute; left: 18.85cqw; width: 1.82cqw; height: 1.94cqh; background: center / contain no-repeat; }
	.qarrow.up { top: 9.81cqh; background-image: url('/tv/themes/q/up-arrow.png'); }
	.qarrow.down { top: 20cqh; background-image: url('/tv/themes/q/down-arrow.png'); }
	.qdate { position: absolute; left: 0.94cqw; width: 20.63cqw; top: 25.09cqh; text-align: right; color: var(--rx-grey); white-space: nowrap; }

	/* No channel logos yet: the number sits where the skin puts the picon. */
	.qlogo { position: absolute; left: 23.13cqw; width: 17.19cqw; top: 5.8cqh; height: 16cqh; display: grid; place-items: center; }
	.qlogo b { font-size: 10cqh; font-weight: 700; color: #ffffffd9; letter-spacing: -0.02em; }
	.qprogress { position: absolute; left: 23.13cqw; width: 17.19cqw; top: 22.69cqh; height: 0.83cqh; background: #252525; box-shadow: 0 0 0 1px #555; }
	.qprogress i { display: block; height: 100%; background: var(--rx-progress); }
	.qstart { position: absolute; left: 23.28cqw; top: 24.17cqh; display: flex; align-items: center; gap: 0.36cqw; white-space: nowrap; }
	.qstart b { min-width: 7.6cqw; }
	.qnow { position: absolute; left: 41.98cqw; width: 31.25cqw; top: 5.09cqh; margin: 0; font-size: 3.06cqh; font-weight: 700; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
	.qrec { position: absolute; left: 79.32cqw; top: 5.37cqh; margin: 0; }
	.qdesc { position: absolute; left: 41.98cqw; width: 39.69cqw; top: 9.07cqh; height: 17.5cqh; margin: 0; overflow: hidden; }
	.qnext { position: absolute; left: 82.81cqw; width: 16.25cqw; top: 5.09cqh; max-height: 11.3cqh; overflow: hidden; display: -webkit-box; -webkit-line-clamp: 3; line-clamp: 3; -webkit-box-orient: vertical; }
	.qnext-at { position: absolute; left: 82.81cqw; top: 24.17cqh; }
	.qkeys { position: absolute; right: 1.5cqw; top: -1.2cqh; display: flex; gap: 2cqw; font-size: 2.3cqh; color: #ffffffd0; text-shadow: 0 0.2cqh 0.4cqh #000; white-space: nowrap; }

	/* INFO: the SecondInfoBar strip, 159 px of black glass with the skin's
	   edge highlight and a shadow underneath. */
	.qtop {
		position: absolute;
		left: 0;
		right: 0;
		top: 0;
		height: 15.56cqh;
		background:
			url('/tv/themes/q/infobar-top-small.png') 0 0 / 100% 100% no-repeat,
			linear-gradient(#000000b3 14.72cqh, #0000 14.72cqh);
		font-size: 2.78cqh;
		line-height: 1.3;
	}
	.qtop::after { content: ''; position: absolute; left: 0; right: 0; top: 100%; height: 2.78cqh; background: url('/tv/themes/q/infobar-shadow-top.png') 0 0 / 100% 100% no-repeat; }
	.qtop > div { position: absolute; top: 3.89cqh; display: grid; white-space: nowrap; }
	.qtop span { overflow: hidden; text-overflow: ellipsis; }
	.qtop b { font-weight: 400; color: var(--rx-grey); }
	.qtop-left { left: 2.34cqw; width: 32.8cqw; }
	.qtop-mid { left: 38.28cqw; width: 24cqw; }
	.qtop-right { left: 64.84cqw; width: 32.8cqw; text-align: right; }

	:global(.rx-stage[data-theme='q']) .radio-label { color: var(--rx-cyan); }
</style>
