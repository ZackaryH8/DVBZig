<script lang="ts">
  import { tick, untrack } from 'svelte';
  import { api, V1, type EpgProgramme, type KnownChannel } from '../api';
  import {
    buildSlots, chunkIndex, durationLabel, genreOf, mergeInto, snapHalfHour, startOfDay,
    CHUNK_MS, DAY, HOUR, MINUTE, ROW_LIMIT, radio, type Entry, type Slot,
  } from '../guide-grid';
  import Icon from '../ui/Icon.svelte';
  import Badge from '../ui/Badge.svelte';
  import EmptyState from '../ui/EmptyState.svelte';
  import { href } from '../router.svelte';
  import { catalogue, config, live } from '../stores/data.svelte';
  import { isAdmin } from '../stores/session.svelte';
  import { toast, toastError } from '../stores/toasts.svelte';
  import { copyText, isHd } from '../format';

  const spans = [120, 180, 360];
  const daysAhead = 8;
  const clock = new Intl.DateTimeFormat(undefined, { hour: '2-digit', minute: '2-digit' });
  const dayLabel = new Intl.DateTimeFormat(undefined, { weekday: 'long', day: 'numeric', month: 'long' });
  const dayShort = new Intl.DateTimeFormat(undefined, { weekday: 'short' });
  const dayNumber = new Intl.DateTimeFormat(undefined, { day: 'numeric' });
  const normalise = (value: string) => value.normalize('NFKD').replace(/[̀-ͯ]/g, '').toLocaleLowerCase().trim();

  let now = $state(Date.now());
  let span = $state(180);
  let windowStart = $state(snapHalfHour(Date.now()));
  let following = $state(true);
  let kind = $state<'tv' | 'radio' | 'all'>('tv');
  let search = $state('');
  let selectedRow = $state(0);
  let selectedTime = $state(Date.now());
  let loadError = $state('');
  let truncated = $state(false);
  let pending = $state(0);
  let rowNodes: HTMLElement[] = $state([]);

  /// Programmes by service, each list ordered by start. Replaced (not mutated)
  /// on every merge so everything derived from it recomputes.
  let store = $state.raw(new Map<string, Entry[]>());
  let loadedChunks = $state.raw(new Set<number>());
  const known = new Set<string>();
  const queue: number[] = [];
  let pumping = false;

  const windowEnd = $derived(windowStart + span * MINUTE);
  const preload = $derived(config.settings?.guide_window_hours ?? 8);

  // Chunks are fetched one at a time so a guide never floods the server.
  async function pump() {
    if (pumping) return;
    pumping = true;
    try {
      while (queue.length) {
        const index = queue.shift();
        if (index === undefined || loadedChunks.has(index)) continue;
        await fetchChunk(index);
      }
    } finally {
      pumping = false;
    }
  }

  async function fetchChunk(index: number) {
    pending += 1;
    try {
      const iso = (ms: number) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, 'Z');
      const { programmes } = await api.guide(iso(index * CHUNK_MS), iso((index + 1) * CHUNK_MS));
      if (programmes.length >= ROW_LIMIT) truncated = true;
      const next = new Map(store);
      if (mergeInto(next, known, programmes)) store = next;
      loadedChunks = new Set(loadedChunks).add(index);
      loadError = '';
    } catch (error) {
      loadError = error instanceof Error ? error.message : 'Part of the guide could not be loaded.';
    } finally {
      pending -= 1;
    }
  }

  /// The visible window plus one chunk of lookahead, then the configured
  /// preload behind it, so paging forward feels instant.
  function request(from: number, to: number) {
    const wanted: number[] = [];
    for (let index = chunkIndex(from); index <= chunkIndex(to - 1) + 1; index += 1) wanted.push(index);
    const reach = chunkIndex(Date.now() + Math.max(1, preload) * HOUR);
    for (let index = chunkIndex(Date.now()); index <= reach; index += 1) wanted.push(index);
    let added = false;
    for (const index of wanted) {
      if (loadedChunks.has(index) || queue.includes(index)) continue;
      queue.push(index);
      added = true;
    }
    if (added) void pump();
  }

  $effect(() => {
    const from = windowStart;
    const to = windowEnd;
    untrack(() => request(from, to));
  });

  $effect(() => {
    const timer = setInterval(() => {
      now = Date.now();
      if (following) windowStart = snapHalfHour(now);
    }, 30_000);
    return () => clearInterval(timer);
  });

  const published = $derived(new Set(catalogue.lineup.map((entry) => entry.channel_id)));
  const lcnFor = $derived(new Map(catalogue.lineup.map((entry) => [entry.channel_id, entry.logical_channel_number])));

  function byNumber(a: KnownChannel, b: KnownChannel) {
    const left = a.logical_channel_number ?? Number.MAX_SAFE_INTEGER;
    const right = b.logical_channel_number ?? Number.MAX_SAFE_INTEGER;
    return left - right || a.name.localeCompare(b.name);
  }

  const ordered = $derived(
    catalogue.channels
      .filter((channel) => {
        if (kind === 'tv' && !published.has(channel.id)) return false;
        if (kind === 'radio' && !(radio.has(channel.service_type ?? -1) && channel.logical_channel_number !== null)) return false;
        if (!search.trim()) return true;
        const text = normalise(`${channel.logical_channel_number ?? ''} ${channel.name} ${channel.provider}`);
        return normalise(search).split(/\s+/).every((term) => text.includes(term));
      })
      .sort(byNumber),
  );
  const contested = $derived.by(() => {
    const seen = new Set<number>();
    const twice = new Set<number>();
    for (const channel of ordered) {
      const lcn = channel.logical_channel_number;
      if (lcn === null) continue;
      if (seen.has(lcn)) twice.add(lcn);
      seen.add(lcn);
    }
    return twice;
  });

  interface Row {
    channel: KnownChannel;
    slots: Slot[];
  }

  const rows = $derived<Row[]>(ordered.map((channel) => ({ channel, slots: buildSlots(store.get(channel.id) ?? [], windowStart, windowEnd) })));
  $effect(() => {
    if (selectedRow > rows.length - 1) selectedRow = Math.max(rows.length - 1, 0);
  });
  const activeRow = $derived(rows[selectedRow] ?? null);
  const selectedSlot = $derived(activeRow?.slots.find((slot) => selectedTime >= slot.from && selectedTime < slot.to) ?? activeRow?.slots[0] ?? null);
  const ticks = $derived(Array.from({ length: Math.round(span / 30) }, (_, index) => windowStart + index * 30 * MINUTE));
  const nowLeft = $derived(now > windowStart && now < windowEnd ? ((now - windowStart) / (windowEnd - windowStart)) * 100 : null);
  const days = $derived(Array.from({ length: daysAhead }, (_, index) => startOfDay(now) + index * DAY));
  const covered = $derived(loadedChunks.has(chunkIndex(windowStart)) && loadedChunks.has(chunkIndex(windowEnd - 1)));
  const programmeCount = $derived(catalogue.epgSources.reduce((total, source) => total + source.programme_count, 0));

  function clampStart(value: number) {
    const earliest = startOfDay(now);
    const latest = startOfDay(now) + daysAhead * DAY - span * MINUTE;
    return Math.min(Math.max(snapHalfHour(value), earliest), latest);
  }

  function move(minutes: number) {
    following = false;
    windowStart = clampStart(windowStart + minutes * MINUTE);
    selectedTime = Math.min(Math.max(selectedTime, windowStart), windowStart + span * MINUTE - MINUTE);
  }

  function goNow() {
    following = true;
    windowStart = snapHalfHour(now);
    selectedTime = now;
  }

  /// Another day keeps the time of day being looked at: "what's on at eight".
  function goDay(day: number) {
    following = false;
    const offset = windowStart - startOfDay(windowStart);
    windowStart = clampStart(day === startOfDay(now) ? snapHalfHour(now) : day + offset);
    selectedTime = windowStart;
  }

  function setSpan(minutes: number) {
    span = minutes;
    windowStart = clampStart(windowStart);
  }

  function select(row: number, at: number) {
    selectedRow = row;
    selectedTime = at;
  }

  async function onKeydown(event: KeyboardEvent) {
    const keys = ['ArrowLeft', 'ArrowRight', 'ArrowUp', 'ArrowDown', 'Home'];
    if (!keys.includes(event.key) || !rows.length) return;
    event.preventDefault();
    if (event.key === 'Home') {
      goNow();
      selectedRow = 0;
    } else if (event.key === 'ArrowUp' || event.key === 'ArrowDown') {
      selectedRow = Math.min(Math.max(selectedRow + (event.key === 'ArrowDown' ? 1 : -1), 0), rows.length - 1);
    } else if (selectedSlot) {
      const forward = event.key === 'ArrowRight';
      const target = forward ? selectedSlot.to : selectedSlot.from - MINUTE;
      let end = windowStart + span * MINUTE;
      for (let step = 0; step < 48 && (target >= end || target < windowStart); step += 1) {
        const before = windowStart;
        move(forward ? 30 : -30);
        end = windowStart + span * MINUTE;
        if (windowStart === before) break;
      }
      selectedTime = Math.min(Math.max(target, windowStart), end - MINUTE);
    }
    await tick();
    rowNodes[selectedRow]?.scrollIntoView({ block: 'nearest' });
  }

  function relative(from: number, to: number) {
    if (now >= from && now < to) return `On now · ${durationLabel(now, to)} left`;
    if (from > now) {
      const minutes = Math.round((from - now) / MINUTE);
      if (minutes < 60) return `Starts in ${minutes} min`;
      return '';
    }
    return 'Finished';
  }

  const streamUrl = (channel: KnownChannel) => new URL(`${V1}/channels/${encodeURIComponent(channel.id)}/stream`, window.location.origin).href;
  const playlistHref = (channel: KnownChannel) => `data:audio/x-mpegurl;charset=utf-8,${encodeURIComponent(`#EXTM3U\n#EXTINF:-1,${channel.name}\n${streamUrl(channel)}\n`)}`;
  const playlistName = (channel: KnownChannel) => `${channel.name.replace(/[^a-z0-9]+/gi, '-').replace(/^-|-$/g, '') || 'channel'}.m3u`;

  async function updateGuide() {
    try {
      live.epg = await api.startEpgRefresh();
      toast('Updating the guide. This takes a few minutes.', 'accent');
    } catch (err) {
      toastError(err, 'The guide update could not start.');
    }
  }
</script>

<header class="page-header">
  <div>
    <h1>Guide</h1>
    <p>{dayLabel.format(windowStart)}</p>
  </div>
  <div class="row">
    {#if live.epg?.status === 'running'}
      <Badge tone="accent"><span class="spinner" style="width: 11px; height: 11px"></span>Updating guide…</Badge>
    {:else if isAdmin()}
      <button class="btn" onclick={updateGuide}><Icon name="refresh" size={16} />Update guide</button>
    {/if}
  </div>
</header>

<div class="controls">
  <div class="days" role="group" aria-label="Day">
    {#each days as day}
      <button class:active={startOfDay(windowStart) === day} onclick={() => goDay(day)}>
        <span>{day === startOfDay(now) ? 'Today' : dayShort.format(day)}</span><strong>{dayNumber.format(day)}</strong>
      </button>
    {/each}
  </div>
  <div class="row">
    <div class="row-tight" role="group" aria-label="Time">
      <button class="btn btn-icon" onclick={() => move(-span)} aria-label="Earlier"><Icon name="chevron-left" /></button>
      <button class="btn" class:now-active={following} onclick={goNow}>Now</button>
      <button class="btn btn-icon" onclick={() => move(span)} aria-label="Later"><Icon name="chevron-right" /></button>
    </div>
    <div class="segmented" role="group" aria-label="Hours shown">
      {#each spans as minutes}<button aria-pressed={span === minutes} onclick={() => setSpan(minutes)}>{minutes / 60} h</button>{/each}
    </div>
    <div class="segmented" role="group" aria-label="Channels">
      <button aria-pressed={kind === 'tv'} onclick={() => (kind = 'tv')}>TV</button>
      <button aria-pressed={kind === 'radio'} onclick={() => (kind = 'radio')}>Radio</button>
      <button aria-pressed={kind === 'all'} onclick={() => (kind = 'all')}>Everything</button>
    </div>
    <div class="search">
      <Icon name="search" size={16} />
      <input class="input" bind:value={search} placeholder="Find a channel" aria-label="Find a channel" />
    </div>
  </div>
</div>

{#if programmeCount === 0 && catalogue.loaded}
  <div class="alert info notice">
    <Icon name="info" />
    <div class="grow">
      <div class="alert-title">No programme information yet</div>
      <div class="small">DVBZig collects the guide from the broadcast. It fills in after a channel scan or a guide update.</div>
    </div>
    {#if isAdmin()}<button class="btn btn-sm" onclick={updateGuide}>Update guide now</button>{/if}
  </div>
{/if}
{#if truncated}
  <p class="alert warning notice small"><Icon name="alert" />Some channels may be missing from this part of the guide. Choose fewer hours, or TV or Radio only.</p>
{:else if loadError}
  <p class="alert warning notice small"><Icon name="alert" />{loadError}</p>
{/if}

<section class="card detail" aria-live="polite">
  {#if activeRow && selectedSlot?.programme}
    {@const programme = selectedSlot.programme}
    {@const genre = genreOf(programme)}
    <div class="grow stack-sm">
      <div class="eyebrow">{lcnFor.get(activeRow.channel.id) ?? activeRow.channel.logical_channel_number ?? ''} {activeRow.channel.name}</div>
      <h2>{programme.title}</h2>
      <div class="row-tight small secondary">
        <strong class="tabular">{clock.format(selectedSlot.starts_at)} – {clock.format(selectedSlot.ends_at)}</strong>
        <span>· {durationLabel(selectedSlot.starts_at, selectedSlot.ends_at)}</span>
        {#if relative(selectedSlot.starts_at, selectedSlot.ends_at)}<span class:live={now >= selectedSlot.starts_at && now < selectedSlot.ends_at}>· {relative(selectedSlot.starts_at, selectedSlot.ends_at)}</span>{/if}
      </div>
      {#if programme.subtitle}<p class="secondary">{programme.subtitle}</p>{/if}
      <p class="description">{programme.description || 'No description was broadcast for this programme.'}</p>
      <div class="row-tight">
        {#if genre}<Badge>{genre.label}</Badge>{/if}
        {#if isHd(activeRow.channel.service_type)}<Badge tone="accent">HD</Badge>{/if}
        {#if programme.has_subtitles}<Badge>Subtitles</Badge>{/if}
        {#if programme.has_audio_description}<Badge>Audio description</Badge>{/if}
      </div>
    </div>
    <div class="detail-actions">
      <a class="btn" href={playlistHref(activeRow.channel)} download={playlistName(activeRow.channel)}><Icon name="play" size={16} />Watch in VLC</a>
      <button class="btn btn-ghost btn-sm" onclick={() => { void copyText(streamUrl(activeRow.channel)); toast('Stream link copied.', 'accent'); }}><Icon name="copy" size={15} />Copy stream link</button>
    </div>
  {:else}
    <div class="grow">
      <h2>{rows.length ? 'Choose a programme' : 'Nothing to show'}</h2>
      <p class="muted small">{rows.length ? 'Click a programme, or use the arrow keys. Home jumps back to now.' : ''}</p>
    </div>
  {/if}
</section>

<section class="card grid" style="--tick: {(30 / span) * 100}%">
  <div class="head">
    <div class="corner small muted tabular">{clock.format(windowStart)} – {clock.format(windowEnd)}</div>
    <div class="timeline">
      {#each ticks as at, index}
        <span class="tick" style="left: {(index / ticks.length) * 100}%">{clock.format(at)}</span>
      {/each}
      {#if nowLeft !== null}<span class="now-flag" style="left: {nowLeft}%">{clock.format(now)}</span>{/if}
    </div>
  </div>
  <div class="body" role="grid" tabindex="0" aria-label="Programme guide" aria-rowcount={rows.length} onkeydown={onKeydown}>
    {#if nowLeft !== null && rows.length}<div class="now-line" style="left: calc(var(--channel-w) + (100% - var(--channel-w)) * {nowLeft / 100})"></div>{/if}
    {#each rows as row, rowIndex (row.channel.id)}
      <div class="grid-row" class:selected={rowIndex === selectedRow} role="row" bind:this={rowNodes[rowIndex]}>
        <button class="channel" role="rowheader" onclick={() => select(rowIndex, now >= windowStart && now < windowEnd ? now : windowStart)}>
          <span class="lcn tabular">{lcnFor.get(row.channel.id) ?? row.channel.logical_channel_number ?? ''}</span>
          <span class="name">
            <strong>{row.channel.name}</strong>
            {#if contested.has(row.channel.logical_channel_number ?? -1)}<small>{row.channel.transmitter_site}</small>{/if}
          </span>
        </button>
        <div class="track">
          {#each row.slots as slot (slot.key)}
            {#if slot.programme}
              {@const genre = genreOf(slot.programme)}
              <button
                class="slot tone-{genre?.tone ?? 'plain'}"
                class:airing={now >= slot.starts_at && now < slot.ends_at}
                class:past={slot.ends_at <= now}
                class:narrow={slot.width < 8}
                class:chosen={rowIndex === selectedRow && slot === selectedSlot}
                style="left: {slot.left}%; width: {slot.width}%"
                role="gridcell"
                aria-selected={rowIndex === selectedRow && slot === selectedSlot}
                title={`${clock.format(slot.starts_at)}–${clock.format(slot.ends_at)} ${slot.programme.title}`}
                onclick={() => select(rowIndex, slot.from)}
              >
                <strong>{slot.programme.title}</strong>
                <small class="tabular">{clock.format(slot.starts_at)}</small>
              </button>
            {:else}
              <div class="slot empty" style="left: {slot.left}%; width: {slot.width}%" role="gridcell">
                <small>{covered || !pending ? 'No information' : 'Loading…'}</small>
              </div>
            {/if}
          {/each}
        </div>
      </div>
    {:else}
      <EmptyState icon="guide" title={catalogue.channels.length ? 'No channels match' : 'No channels yet'} description={catalogue.channels.length ? 'Try another name, or switch between TV, Radio and Everything.' : 'Scan for channels first; the guide fills in after that.'}>
        {#if !catalogue.channels.length && isAdmin()}<a class="btn btn-primary" href={href('setup')}>Find channels</a>{/if}
      </EmptyState>
    {/each}
  </div>
</section>
<p class="muted small foot">{rows.length} channels · {programmeCount.toLocaleString()} programmes{pending ? ' · loading…' : ''}</p>

<style>
  .controls {
    display: flex;
    flex-direction: column;
    gap: var(--space-3);
    margin-bottom: var(--space-4);
  }
  .controls > .row {
    justify-content: space-between;
  }
  .days {
    display: flex;
    gap: var(--space-2);
    overflow-x: auto;
    padding-bottom: 2px;
  }
  .days button {
    display: flex;
    flex-direction: column;
    align-items: center;
    min-width: 64px;
    padding: 6px 10px;
    border: 1px solid var(--border);
    border-radius: var(--radius);
    background: var(--surface);
    color: var(--text-2);
    font: inherit;
    cursor: pointer;
  }
  .days button span {
    font-size: 0.78rem;
  }
  .days button strong {
    font-size: 1.05rem;
  }
  .days button.active {
    border-color: var(--accent);
    background: var(--accent-soft);
    color: var(--accent-text);
  }
  .now-active {
    border-color: var(--accent);
    color: var(--accent-text);
  }
  .search {
    position: relative;
    flex: 1 1 200px;
    max-width: 280px;
  }
  .search :global(.icon) {
    position: absolute;
    left: 11px;
    top: 50%;
    transform: translateY(-50%);
    color: var(--text-3);
  }
  .search .input {
    padding-left: 34px;
  }
  .notice {
    margin-bottom: var(--space-3);
  }
  .detail {
    display: flex;
    gap: var(--space-5);
    padding: var(--space-4) var(--space-5);
    margin-bottom: var(--space-4);
    min-height: 150px;
  }
  .detail h2 {
    font-size: 1.25rem;
  }
  .detail .live {
    color: var(--success);
    font-weight: 600;
  }
  .description {
    color: var(--text-2);
    max-width: 75ch;
    display: -webkit-box;
    -webkit-line-clamp: 3;
    line-clamp: 3;
    -webkit-box-orient: vertical;
    overflow: hidden;
  }
  .detail-actions {
    display: flex;
    flex-direction: column;
    gap: var(--space-2);
    align-items: stretch;
    justify-content: center;
  }
  @media (max-width: 720px) {
    .detail {
      flex-direction: column;
    }
    .detail-actions {
      flex-direction: row;
    }
  }

  .grid {
    --channel-w: 210px;
    --row-h: 58px;
    overflow: hidden;
  }
  .head {
    display: flex;
    border-bottom: 1px solid var(--border);
    background: var(--surface-2);
    height: 36px;
  }
  .corner {
    width: var(--channel-w);
    flex: 0 0 var(--channel-w);
    display: flex;
    align-items: center;
    padding: 0 var(--space-4);
    border-right: 1px solid var(--border);
  }
  .timeline {
    position: relative;
    flex: 1;
  }
  .tick {
    position: absolute;
    top: 0;
    bottom: 0;
    display: flex;
    align-items: center;
    padding-left: 8px;
    border-left: 1px solid var(--border);
    font-size: 0.8rem;
    color: var(--text-3);
    font-variant-numeric: tabular-nums;
  }
  .now-flag {
    position: absolute;
    top: 6px;
    transform: translateX(-50%);
    padding: 1px 6px;
    border-radius: 999px;
    background: var(--danger);
    color: #fff;
    font-size: 0.72rem;
    font-weight: 650;
    z-index: 2;
  }
  .body {
    position: relative;
    max-height: max(360px, calc(100vh - 470px));
    overflow-y: auto;
  }
  .body:focus-visible {
    outline-offset: -2px;
  }
  .now-line {
    position: absolute;
    top: 0;
    bottom: 0;
    width: 2px;
    background: var(--danger);
    z-index: 3;
    pointer-events: none;
  }
  .grid-row {
    display: flex;
    height: var(--row-h);
    border-bottom: 1px solid var(--border);
  }
  .grid-row:last-child {
    border-bottom: 0;
  }
  .channel {
    width: var(--channel-w);
    flex: 0 0 var(--channel-w);
    display: flex;
    align-items: center;
    gap: var(--space-3);
    padding: 0 var(--space-4);
    border: 0;
    border-right: 1px solid var(--border);
    background: var(--surface);
    color: var(--text);
    font: inherit;
    text-align: left;
    cursor: pointer;
  }
  .grid-row.selected .channel {
    background: var(--accent-soft);
    box-shadow: inset 3px 0 0 var(--accent);
  }
  .lcn {
    width: 32px;
    flex: 0 0 32px;
    color: var(--text-3);
    font-weight: 650;
    font-size: 0.9rem;
  }
  .name {
    min-width: 0;
  }
  .name strong,
  .name small {
    display: block;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .name strong {
    font-size: 0.9rem;
  }
  .name small {
    color: var(--text-3);
    font-size: 0.75rem;
  }
  .track {
    position: relative;
    flex: 1;
    background-image: repeating-linear-gradient(to right, var(--border) 0 1px, transparent 1px var(--tick));
  }
  .slot {
    position: absolute;
    top: 4px;
    bottom: 4px;
    display: flex;
    flex-direction: column;
    justify-content: center;
    gap: 1px;
    padding: 0 10px;
    margin-left: 2px;
    border: 1px solid var(--border);
    border-left: 3px solid var(--slot-tone, var(--border-strong));
    border-radius: 7px;
    background: var(--surface);
    color: var(--text);
    font: inherit;
    text-align: left;
    overflow: hidden;
    cursor: pointer;
  }
  .slot strong,
  .slot small {
    display: block;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .slot strong {
    font-size: 0.86rem;
    font-weight: 600;
  }
  .slot small {
    font-size: 0.74rem;
    color: var(--text-3);
  }
  .slot:hover {
    border-color: var(--border-strong);
    background: var(--surface-2);
  }
  .slot.airing {
    background: color-mix(in srgb, var(--slot-tone, var(--accent)) 9%, var(--surface));
  }
  .slot.past {
    opacity: 0.55;
  }
  .slot.chosen {
    border-color: var(--accent);
    box-shadow: 0 0 0 2px var(--accent-soft);
    opacity: 1;
  }
  .slot.narrow {
    padding: 0 4px;
  }
  .slot.narrow small {
    display: none;
  }
  .slot.empty {
    border-style: dashed;
    border-left-width: 1px;
    background: transparent;
    cursor: default;
  }
  .tone-drama { --slot-tone: #8b5cf6; }
  .tone-news { --slot-tone: #3b82f6; }
  .tone-show { --slot-tone: #f59e0b; }
  .tone-sport { --slot-tone: #22c55e; }
  .tone-kids { --slot-tone: #ec4899; }
  .tone-music { --slot-tone: #14b8a6; }
  .tone-arts { --slot-tone: #6366f1; }
  .tone-society { --slot-tone: #64748b; }
  .tone-learning { --slot-tone: #06b6d4; }
  .tone-leisure { --slot-tone: #84cc16; }
  .tone-special { --slot-tone: #f97316; }
  .foot {
    margin-top: var(--space-2);
    text-align: right;
  }
  @media (max-width: 720px) {
    .grid {
      --channel-w: 120px;
    }
    .lcn {
      display: none;
    }
  }
</style>
