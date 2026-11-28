<script lang="ts">
  import { api, V1, type EpgProgramme, type KnownChannel } from '../api';
  import Icon from '../ui/Icon.svelte';
  import Badge from '../ui/Badge.svelte';
  import Menu from '../ui/Menu.svelte';
  import Dialog from '../ui/Dialog.svelte';
  import EmptyState from '../ui/EmptyState.svelte';
  import PageHeader from '../ui/PageHeader.svelte';
  import { href, navigate, route } from '../router.svelte';
  import Playlists from './Playlists.svelte';
  import { catalogue, refreshCatalogue } from '../stores/data.svelte';
  import { isAdmin } from '../stores/session.svelte';
  import { toast, toastError } from '../stores/toasts.svelte';
  import { clock, copyText, isHd, isRadio, isTelevision, mhz, plural } from '../format';

  type View = 'lineup' | 'all' | 'playlists';
  type Filter = 'all' | 'hd' | 'regional' | 'hidden';

  // Each view has its own address, so the Plex settings can link to playlists.
  const view = $derived<View>(route.sub === 'playlists' ? 'playlists' : route.sub === 'all' ? 'all' : 'lineup');
  const show = (next: View) => navigate(next === 'lineup' ? 'channels' : `channels/${next}`);
  let filter = $state<Filter>('all');
  let search = $state('');
  let nowOn = $state(new Map<string, EpgProgramme>());
  let busy = $state('');

  // What is on now, refreshed each minute.
  $effect(() => {
    let cancelled = false;
    async function load() {
      const now = new Date();
      const to = new Date(now.getTime() + 60_000);
      const iso = (date: Date) => date.toISOString().replace(/\.\d{3}Z$/, 'Z');
      try {
        const { programmes } = await api.guide(iso(now), iso(to));
        if (cancelled) return;
        const map = new Map<string, EpgProgramme>();
        for (const programme of programmes) {
          if (new Date(programme.start_at) <= now && new Date(programme.end_at) > now) map.set(programme.channel_id, programme);
        }
        nowOn = map;
      } catch {
        // The list is still useful without it.
      }
    }
    void load();
    const timer = setInterval(load, 60_000);
    return () => {
      cancelled = true;
      clearInterval(timer);
    };
  });

  const byId = $derived(new Map(catalogue.channels.map((channel) => [channel.id, channel])));

  /// Every TV service that competes for one channel number.
  function variants(lcn: number) {
    return catalogue.channels.filter((channel) => channel.logical_channel_number === lcn && isTelevision(channel.service_type) && !channel.is_stale && channel.broadcast_visible);
  }

  interface Row {
    channel: KnownChannel;
    lcn: number;
    hidden: boolean;
    variantCount: number;
    preferred: boolean;
  }

  const rows = $derived.by(() => {
    const list: Row[] = [];
    for (const entry of catalogue.lineup) {
      const channel = byId.get(entry.channel_id);
      if (channel) list.push({ channel, lcn: entry.logical_channel_number, hidden: false, variantCount: entry.variant_count, preferred: entry.is_preferred_region });
    }
    // Hidden channels are not in the published lineup but must stay listed,
    // or there would be no way to bring them back.
    const shown = new Set(list.map((row) => row.lcn));
    for (const channel of catalogue.channels) {
      if (!channel.is_hidden || channel.logical_channel_number === null || !isTelevision(channel.service_type) || channel.is_stale) continue;
      if (shown.has(channel.logical_channel_number)) continue;
      list.push({ channel, lcn: channel.logical_channel_number, hidden: true, variantCount: variants(channel.logical_channel_number).length, preferred: channel.is_preferred_region });
    }
    return list.sort((a, b) => a.lcn - b.lcn);
  });

  const normalise = (value: string) => value.normalize('NFKD').replace(/[̀-ͯ]/g, '').toLowerCase();
  const matches = (text: string) => !search.trim() || normalise(text).includes(normalise(search.trim()));

  const visibleRows = $derived(
    rows.filter((row) => {
      if (filter === 'hd' && !isHd(row.channel.service_type)) return false;
      if (filter === 'regional' && row.variantCount < 2) return false;
      if (filter === 'hidden' && !row.hidden) return false;
      return matches(`${row.lcn} ${row.channel.name} ${row.channel.transmitter_site}`);
    }),
  );
  const counts = $derived({
    hd: rows.filter((row) => isHd(row.channel.service_type)).length,
    regional: rows.filter((row) => row.variantCount > 1).length,
    hidden: rows.filter((row) => row.hidden).length,
  });

  function kind(channel: KnownChannel) {
    if (isHd(channel.service_type)) return 'HD TV';
    if (isTelevision(channel.service_type)) return 'TV';
    if (isRadio(channel.service_type)) return 'Radio';
    return 'Data';
  }

  function catalogueStatus(channel: KnownChannel): { label: string; tone: 'neutral' | 'success' | 'warning' } {
    if (channel.is_stale) return { label: 'No longer broadcast', tone: 'warning' };
    if (!isTelevision(channel.service_type)) return { label: 'Not offered (not TV)', tone: 'neutral' };
    if (channel.logical_channel_number === null) return { label: 'No channel number', tone: 'warning' };
    if (!channel.broadcast_visible) return { label: 'Hidden by broadcaster', tone: 'neutral' };
    if (channel.is_hidden) return { label: 'Hidden', tone: 'neutral' };
    return catalogue.lineup.some((entry) => entry.channel_id === channel.id) ? { label: 'In lineup', tone: 'success' } : { label: 'Other region', tone: 'neutral' };
  }

  const everything = $derived(
    catalogue.channels
      .filter((channel) => matches(`${channel.logical_channel_number ?? ''} ${channel.name} ${channel.provider} ${channel.multiplex_name} ${channel.transmitter_site}`))
      .slice()
      .sort((a, b) => (a.logical_channel_number ?? 99999) - (b.logical_channel_number ?? 99999) || a.name.localeCompare(b.name)),
  );

  const streamUrl = (channel: KnownChannel) => new URL(`${V1}/channels/${encodeURIComponent(channel.id)}/stream`, window.location.origin).href;
  const playlistHref = (channel: KnownChannel) =>
    `data:audio/x-mpegurl;charset=utf-8,${encodeURIComponent(`#EXTM3U\n#EXTINF:-1,${channel.name}\n${streamUrl(channel)}\n`)}`;
  const playlistName = (channel: KnownChannel) => `${channel.name.replace(/[^a-z0-9]+/gi, '-').replace(/^-|-$/g, '') || 'channel'}.m3u`;

  async function setHidden(channel: KnownChannel, hidden: boolean) {
    busy = channel.id;
    try {
      await (hidden ? api.hideChannel(channel.id) : api.unhideChannel(channel.id));
      await refreshCatalogue();
      toast(hidden ? `${channel.name} is hidden from Plex and apps.` : `${channel.name} is back in Plex and apps.`);
    } catch (err) {
      toastError(err);
    } finally {
      busy = '';
    }
  }

  async function copyStream(channel: KnownChannel) {
    await copyText(streamUrl(channel));
    toast('Stream link copied. Open it in VLC or another player on your network.', 'accent');
  }

  // ---- region dialog -------------------------------------------------

  let regionOpen = $state(false);
  let regionLcn = $state(0);
  let regionChoice = $state('auto');
  const regionOptions = $derived(regionOpen ? variants(regionLcn) : []);

  function chooseRegion(row: Row) {
    regionLcn = row.lcn;
    const preferred = variants(row.lcn).find((channel) => channel.is_preferred_region);
    regionChoice = preferred?.id ?? 'auto';
    regionOpen = true;
  }

  async function saveRegion() {
    try {
      if (regionChoice === 'auto') {
        const preferred = regionOptions.find((channel) => channel.is_preferred_region);
        if (preferred) await api.clearPreferredChannel(preferred.id);
      } else {
        await api.preferChannel(regionChoice);
      }
      await refreshCatalogue();
      regionOpen = false;
      toast(`Channel ${regionLcn} updated.`);
    } catch (err) {
      toastError(err);
    }
  }
</script>

<PageHeader title="Channels" description="The channel list Plex and other apps see. Hide channels you don't want, choose which region's version a channel number shows, and build your own playlists.">
  {#snippet actions()}
    <a class="btn" href="/lineup.m3u" download="dvbzig.m3u"><Icon name="download" size={16} />Playlist for VLC &amp; Kodi</a>
    {#if isAdmin()}<a class="btn" href={href('settings/transmitter')}><Icon name="search" size={16} />Find channels</a>{/if}
  {/snippet}
</PageHeader>

<div class="toolbar">
  <div class="segmented" role="group" aria-label="View">
    <button aria-pressed={view === 'lineup'} onclick={() => show('lineup')}>Channel list</button>
    <button aria-pressed={view === 'playlists'} onclick={() => show('playlists')}>Playlists</button>
    <button aria-pressed={view === 'all'} onclick={() => show('all')}>Everything received</button>
  </div>
  {#if view !== 'playlists'}<div class="search">
    <Icon name="search" size={16} />
    <input class="input" placeholder={view === 'lineup' ? 'Search channels' : 'Search everything received'} bind:value={search} aria-label="Search channels" />
  </div>{/if}
</div>

{#if view === 'lineup'}
  <div class="filters" role="group" aria-label="Filter">
    <button class:active={filter === 'all'} onclick={() => (filter = 'all')}>All <span>{rows.length}</span></button>
    <button class:active={filter === 'hd'} onclick={() => (filter = 'hd')}>HD <span>{counts.hd}</span></button>
    {#if counts.regional}<button class:active={filter === 'regional'} onclick={() => (filter = 'regional')}>Choice of region <span>{counts.regional}</span></button>{/if}
    {#if counts.hidden}<button class:active={filter === 'hidden'} onclick={() => (filter = 'hidden')}>Hidden <span>{counts.hidden}</span></button>{/if}
  </div>

  <section class="card">
    {#if !catalogue.loaded}
      <div class="card-body stack-sm">{#each [1, 2, 3, 4, 5] as _}<div class="skeleton" style="height: 38px"></div>{/each}</div>
    {:else if rows.length === 0}
      <EmptyState icon="channels" title="No channels yet" description="Scan for channels to build your channel list.">
        {#if isAdmin()}<a class="btn btn-primary" href={href('setup')}>Find channels</a>{/if}
      </EmptyState>
    {:else if visibleRows.length === 0}
      <EmptyState icon="search" title="No channels match" description="Try a different name or number, or clear the filter." />
    {:else}
      <div class="table-wrap">
        <table class="table">
          <thead><tr><th class="num">No.</th><th>Channel</th><th>On now</th><th class="actions"><span class="sr-only">Actions</span></th></tr></thead>
          <tbody>
            {#each visibleRows as row (row.channel.id)}
              {@const programme = nowOn.get(row.channel.id)}
              <tr class:hidden-row={row.hidden}>
                <td class="num lcn">{row.lcn}</td>
                <td>
                  <div class="row-tight">
                    <strong>{row.channel.name}</strong>
                    {#if isHd(row.channel.service_type)}<Badge tone="accent">HD</Badge>{/if}
                    {#if row.hidden}<Badge><Icon name="eye-off" size={12} />Hidden</Badge>{/if}
                  </div>
                  {#if row.variantCount > 1}
                    <div class="small muted">{row.channel.transmitter_site || row.channel.multiplex_name} · {row.preferred ? 'your choice' : 'automatic'} · {row.variantCount} regions available</div>
                  {/if}
                </td>
                <td class="now">
                  {#if programme}
                    <div class="programme">{programme.title}</div>
                    <div class="small muted">Until {clock.format(new Date(programme.end_at))}</div>
                  {:else}<span class="muted small">—</span>{/if}
                </td>
                <td class="actions"><div class="row-actions">
                  {#if isAdmin() && row.hidden}
                    <button class="btn btn-sm" disabled={busy === row.channel.id} onclick={() => setHidden(row.channel, false)}><Icon name="eye" size={15} />Show</button>
                  {/if}
                  <Menu label={`Actions for ${row.channel.name}`}>
                    {#if isAdmin()}
                      {#if row.hidden}
                        <button onclick={() => setHidden(row.channel, false)}><Icon name="eye" size={16} />Show in Plex and apps</button>
                      {:else}
                        <button onclick={() => setHidden(row.channel, true)}><Icon name="eye-off" size={16} />Hide from Plex and apps</button>
                      {/if}
                      {#if row.variantCount > 1 || row.preferred}
                        <button onclick={() => chooseRegion(row)}><Icon name="map" size={16} />Choose region…</button>
                      {/if}
                      <hr />
                    {/if}
                    <button onclick={() => copyStream(row.channel)}><Icon name="copy" size={16} />Copy stream link</button>
                    <a href={playlistHref(row.channel)} download={playlistName(row.channel)}><Icon name="play" size={16} />Open in VLC</a>
                  </Menu>
                </div></td>
              </tr>
            {/each}
          </tbody>
        </table>
      </div>
      <div class="card-footer muted small">{plural(visibleRows.length, 'channel')} shown</div>
    {/if}
  </section>
{:else if view === 'playlists'}
  <Playlists />
{:else}
  <section class="card">
    <div class="card-header"><div><h2>Everything received</h2><p>Every service your tuners have found, including radio, data services and other regions' versions. Only TV channels with a channel number are offered to Plex.</p></div></div>
    {#if everything.length === 0}
      <EmptyState icon="search" title={catalogue.channels.length ? 'Nothing matches' : 'Nothing received yet'} />
    {:else}
      <div class="table-wrap">
        <table class="table">
          <thead><tr><th class="num">No.</th><th>Name</th><th>Type</th><th>Multiplex</th><th>Status</th></tr></thead>
          <tbody>
            {#each everything as channel (channel.id)}
              {@const status = catalogueStatus(channel)}
              <tr>
                <td class="num">{channel.logical_channel_number ?? '—'}</td>
                <td><strong>{channel.name}</strong><div class="small muted">{channel.provider}</div></td>
                <td>{kind(channel)}</td>
                <td><div>{channel.multiplex_name || mhz(channel.frequency_hz)}</div><div class="small muted">{channel.transmitter_site} · {channel.delivery_system}</div></td>
                <td><Badge tone={status.tone}>{status.label}</Badge></td>
              </tr>
            {/each}
          </tbody>
        </table>
      </div>
      <div class="card-footer muted small">{plural(everything.length, 'service')}</div>
    {/if}
  </section>
{/if}

<Dialog bind:open={regionOpen} title={`Channel ${regionLcn}: choose a region`} description="Your aerial receives this channel from more than one region. Plex and apps get the one you choose here; the others stay available in “Everything received”.">
  <div class="stack-sm">
    <label class="choice">
      <input type="radio" name="region" value="auto" bind:group={regionChoice} />
      <span class="choice-body"><span class="choice-title">Automatic</span><span class="choice-detail">Use the version from your first transmitter.</span></span>
    </label>
    {#each regionOptions as option (option.id)}
      <label class="choice">
        <input type="radio" name="region" value={option.id} bind:group={regionChoice} />
        <span class="choice-body"><span class="choice-title">{option.name}</span><span class="choice-detail">From {option.transmitter_site || 'unknown transmitter'} · {option.multiplex_name}</span></span>
      </label>
    {/each}
  </div>
  {#snippet footer()}
    <button class="btn" onclick={() => (regionOpen = false)}>Cancel</button>
    <button class="btn btn-primary" onclick={saveRegion}>Save</button>
  {/snippet}
</Dialog>

<style>
  .toolbar {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: var(--space-3);
    flex-wrap: wrap;
    margin-bottom: var(--space-3);
  }
  .search {
    position: relative;
    flex: 0 1 340px;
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
  .filters {
    display: flex;
    gap: var(--space-2);
    flex-wrap: wrap;
    margin-bottom: var(--space-3);
  }
  .filters button {
    display: inline-flex;
    align-items: center;
    gap: 6px;
    height: 30px;
    padding: 0 var(--space-3);
    border-radius: 999px;
    border: 1px solid var(--border-strong);
    background: var(--surface);
    color: var(--text-2);
    font: inherit;
    font-size: 0.86rem;
    font-weight: 550;
    cursor: pointer;
  }
  .filters button span {
    color: var(--text-3);
    font-variant-numeric: tabular-nums;
  }
  .filters button.active {
    background: var(--text);
    border-color: var(--text);
    color: var(--surface);
  }
  .filters button.active span {
    color: inherit;
    opacity: 0.7;
  }
  .lcn {
    font-weight: 650;
    color: var(--text-2);
  }
  .now {
    max-width: 360px;
  }
  .programme {
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .hidden-row td {
    color: var(--text-3);
  }
  .hidden-row strong {
    color: var(--text-2);
  }
  .row-actions {
    display: flex;
    gap: var(--space-2);
    justify-content: flex-end;
    align-items: center;
  }
  @media (max-width: 720px) {
    .now {
      display: none;
    }
    th:nth-child(3) {
      display: none;
    }
  }
</style>
