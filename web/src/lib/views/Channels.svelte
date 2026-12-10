<script lang="ts">
  import { api, V1, type EpgProgramme, type KnownChannel, type ScanTarget } from '../api';
  import Icon from '../ui/Icon.svelte';
  import Badge from '../ui/Badge.svelte';
  import Menu from '../ui/Menu.svelte';
  import EmptyState from '../ui/EmptyState.svelte';
  import PageHeader from '../ui/PageHeader.svelte';
  import ChannelEditDialog from './ChannelEditDialog.svelte';
  import { href, navigate, route } from '../router.svelte';
  import Playlists from './Playlists.svelte';
  import { catalogue, refreshCatalogue } from '../stores/data.svelte';
  import { isAdmin } from '../stores/session.svelte';
  import { toast, toastError } from '../stores/toasts.svelte';
  import { logoSrc } from '../stores/logos.svelte';
  import { clock, copyText, isHd, isTelevision, mhz, type Tone } from '../format';

  type View = 'lineup' | 'playlists';
  type Filter = 'all' | 'hd' | 'regional' | 'disabled';

  // "Everything received" became DVB inputs → Services.
  $effect(() => {
    if (route.sub === 'all') navigate('tuners/services');
  });
  const view = $derived<View>(route.sub === 'playlists' ? 'playlists' : 'lineup');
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

  // ---- the model ---------------------------------------------------------
  // A channel is a number. Every received TV service carrying that number can
  // feed it. Services that are the same broadcast on another transmitter
  // (same network, service id, type and name) form one edition: they are
  // automatic backups for each other. Different editions of one number are
  // regional versions, of which the lineup carries one.

  let targets = $state<ScanTarget[]>([]);
  $effect(() => {
    void catalogue.multiplexes.length;
    api.scanTargets().then((result) => (targets = result.targets)).catch(() => undefined);
  });
  const keyOf = (frequency: number, system: string) => `${frequency}/${system}`;
  const planIndex = $derived(new Map(targets.map((target, index) => [keyOf(target.frequency_hz, target.delivery_system), index])));
  const targetFor = (channel: KnownChannel) => targets.find((t) => t.frequency_hz === channel.frequency_hz && t.delivery_system === channel.delivery_system);
  const rank = (channel: KnownChannel) => planIndex.get(keyOf(channel.frequency_hz, channel.delivery_system)) ?? Number.MAX_SAFE_INTEGER;

  function editionKey(channel: KnownChannel) {
    // Ids are service-<onid>-<tsid>-<sid>; the tsid differs between transmitters.
    const parts = channel.id.split('-');
    return [parts[1], parts[3], channel.service_type, channel.broadcast_name || channel.name].join('|');
  }

  type Role = 'used' | 'backup' | 'region' | 'off' | 'mux-off' | 'no-plan';
  interface Source {
    channel: KnownChannel;
    edition: string;
    role: Role;
  }
  interface Row {
    lcn: number;
    /// The service the lineup carries, or the best candidate when none is.
    channel: KnownChannel;
    published: boolean;
    sources: Source[];
    editions: number;
    backups: number;
    allOff: boolean;
    someOff: boolean;
    pinned: KnownChannel | undefined;
  }

  const lineupByLcn = $derived(new Map(catalogue.lineup.map((entry) => [entry.logical_channel_number, entry.channel_id])));

  const rows = $derived.by(() => {
    const byLcn = new Map<number, KnownChannel[]>();
    for (const channel of catalogue.channels) {
      const lcn = channel.logical_channel_number;
      if (lcn === null || !isTelevision(channel.service_type) || channel.is_stale || !channel.broadcast_visible) continue;
      (byLcn.get(lcn) ?? byLcn.set(lcn, []).get(lcn)!).push(channel);
    }
    const list: Row[] = [];
    for (const [lcn, services] of byLcn) {
      const usedId = lineupByLcn.get(lcn);
      const used = services.find((channel) => channel.id === usedId);
      services.sort((a, b) => rank(a) - rank(b) || a.id.localeCompare(b.id));
      const head = used ?? services.find((channel) => !channel.is_hidden) ?? services[0];
      const headEdition = editionKey(head);
      const sources: Source[] = services.map((channel) => {
        const edition = editionKey(channel);
        const target = targetFor(channel);
        let role: Role;
        if (channel.id === used?.id) role = 'used';
        else if (channel.is_hidden) role = 'off';
        else if (!target) role = 'no-plan';
        else if (!target.enabled) role = 'mux-off';
        else role = edition === headEdition ? 'backup' : 'region';
        return { channel, edition, role };
      });
      // In use, then its backups, then other regions, then what cannot be used.
      const order: Record<Role, number> = { used: 0, backup: 1, region: 2, off: 3, 'mux-off': 4, 'no-plan': 5 };
      sources.sort((a, b) => order[a.role] - order[b.role] || rank(a.channel) - rank(b.channel));
      list.push({
        lcn,
        channel: head,
        published: !!used,
        sources,
        editions: new Set(sources.map((source) => source.edition)).size,
        backups: sources.filter((source) => source.role === 'backup').length,
        allOff: services.every((channel) => channel.is_hidden),
        someOff: services.some((channel) => channel.is_hidden),
        pinned: services.find((channel) => channel.is_preferred_region),
      });
    }
    return list.sort((a, b) => a.lcn - b.lcn);
  });

  const normalise = (value: string) => value.normalize('NFKD').replace(/[̀-ͯ]/g, '').toLowerCase();
  const matches = (text: string) => !search.trim() || normalise(text).includes(normalise(search.trim()));

  const visibleRows = $derived(
    rows.filter((row) => {
      if (filter === 'hd' && !isHd(row.channel.service_type)) return false;
      if (filter === 'regional' && row.editions < 2) return false;
      if (filter === 'disabled' && row.published) return false;
      return matches(`${row.lcn} ${row.sources.map((s) => `${s.channel.name} ${s.channel.transmitter_site} ${s.channel.multiplex_name}`).join(' ')}`);
    }),
  );
  const counts = $derived({
    hd: rows.filter((row) => isHd(row.channel.service_type)).length,
    regional: rows.filter((row) => row.editions > 1).length,
    disabled: rows.filter((row) => !row.published).length,
    total: rows.filter((row) => row.published).length,
  });

  let expanded = $state(new Set<number>());
  function toggleRow(lcn: number) {
    const next = new Set(expanded);
    if (!next.delete(lcn)) next.add(lcn);
    expanded = next;
  }

  const streamUrl = (channel: KnownChannel) => new URL(`${V1}/channels/${encodeURIComponent(channel.id)}/stream`, window.location.origin).href;
  const playlistHref = (channel: KnownChannel) =>
    `data:audio/x-mpegurl;charset=utf-8,${encodeURIComponent(`#EXTM3U\n#EXTINF:-1,${channel.name}\n${streamUrl(channel)}\n`)}`;
  const playlistName = (channel: KnownChannel) => `${channel.name.replace(/[^a-z0-9]+/gi, '-').replace(/^-|-$/g, '') || 'channel'}.m3u`;

  async function run(key: string, work: () => Promise<unknown>) {
    busy = key;
    try {
      await work();
    } catch (err) {
      toastError(err);
    } finally {
      busy = '';
      await refreshCatalogue();
    }
  }

  /// The number as a whole: every service that could feed it.
  const setRowEnabled = (row: Row, enabled: boolean) =>
    run(`lcn-${row.lcn}`, async () => {
      for (const { channel } of row.sources) {
        if (channel.is_hidden === !enabled) continue;
        await (enabled ? api.unhideChannel(channel.id) : api.hideChannel(channel.id));
      }
    });
  const setSourceEnabled = (row: Row, channel: KnownChannel, enabled: boolean) =>
    run(`lcn-${row.lcn}`, () => (enabled ? api.unhideChannel(channel.id) : api.hideChannel(channel.id)));
  const useSource = (row: Row, choice: string) =>
    run(`lcn-${row.lcn}`, async () => {
      if (choice === 'auto') {
        if (row.pinned) await api.clearPreferredChannel(row.pinned.id);
      } else {
        await api.preferChannel(choice);
      }
    });

  const roleLabel: Record<Role, { text: string; tone: Tone }> = {
    used: { text: 'in use', tone: 'success' },
    backup: { text: 'backup', tone: 'accent' },
    region: { text: 'other region', tone: 'neutral' },
    off: { text: 'off', tone: 'neutral' },
    'mux-off': { text: 'mux off', tone: 'warning' },
    'no-plan': { text: 'not in scan plan', tone: 'warning' },
  };
  const where = (channel: KnownChannel) => [channel.transmitter_site, channel.multiplex_name].filter(Boolean).join(' · ') || mhz(channel.frequency_hz);

  let editOpen = $state(false);
  let editId = $state('');
  function editChannel(channel: KnownChannel) {
    editId = channel.id;
    editOpen = true;
  }

  async function copyStream(channel: KnownChannel) {
    await copyText(streamUrl(channel));
    toast('Stream URL copied.', 'accent');
  }
</script>

<PageHeader title="Channels" description="What Plex (HDHomeRun), lineup.m3u and xmltv.xml carry: one channel per number, fed by the services received on it.">
  {#snippet actions()}
    <a class="btn btn-sm" href="/lineup.m3u" download="dvbzig.m3u"><Icon name="download" size={15} />lineup.m3u</a>
  {/snippet}
</PageHeader>

<nav class="tabs" aria-label="Channels">
  <a href={href('channels')} class:active={view === 'lineup'} aria-current={view === 'lineup' ? 'page' : undefined}>Lineup<span>{counts.total}</span></a>
  <a href={href('channels/playlists')} class:active={view === 'playlists'} aria-current={view === 'playlists' ? 'page' : undefined}>Playlists<span>{catalogue.playlists?.playlists.length ?? 0}</span></a>
</nav>

{#if view === 'lineup'}
  <div class="toolbar">
    <div class="search">
      <Icon name="search" size={16} />
      <input class="input-sm" placeholder="Name, number, transmitter, mux…" bind:value={search} aria-label="Search channels" />
    </div>
    <div class="segmented" role="group" aria-label="Filter">
      <button aria-pressed={filter === 'all'} onclick={() => (filter = 'all')}>All</button>
      <button aria-pressed={filter === 'hd'} onclick={() => (filter = 'hd')}>HD {counts.hd}</button>
      {#if counts.regional}<button aria-pressed={filter === 'regional'} onclick={() => (filter = 'regional')}>Regional {counts.regional}</button>{/if}
      {#if counts.disabled}<button aria-pressed={filter === 'disabled'} onclick={() => (filter = 'disabled')}>Not carried {counts.disabled}</button>{/if}
    </div>
  </div>

  <section class="card">
    {#if !catalogue.loaded}
      <div class="card-body stack-sm">{#each [1, 2, 3, 4, 5] as _}<div class="skeleton" style="height: 28px"></div>{/each}</div>
    {:else if rows.length === 0}
      <EmptyState icon="channels" title="No channels" description="Nothing with a channel number has been received yet.">
        {#if isAdmin()}<a class="btn btn-primary" href={href('tuners/scan')}>Scan</a>{/if}
      </EmptyState>
    {:else if visibleRows.length === 0}
      <EmptyState icon="search" title="No channels match" />
    {:else}
      <div class="table-wrap">
        <table class="table dense">
          <thead>
            <tr>
              <th class="check"><span class="sr-only">Sources</span></th>
              <th class="check" title="Unticked channels are left out of the lineup.">On</th>
              <th class="num">No.</th>
              <th>Name</th>
              <th>Source</th>
              <th class="num" title="Received services that can feed this number">Sources</th>
              <th class="now">On now</th>
              <th class="actions"><span class="sr-only">Actions</span></th>
            </tr>
          </thead>
          <tbody>
            {#each visibleRows as row (row.lcn)}
              {@const programme = row.published ? nowOn.get(row.channel.id) : undefined}
              {@const open = expanded.has(row.lcn)}
              {@const key = `lcn-${row.lcn}`}
              <tr class:off={!row.published} class:expanded={open}>
                <td class="check">
                  <button class="btn btn-ghost btn-icon btn-sm" aria-expanded={open} aria-label={`Sources for ${row.lcn}`} onclick={() => toggleRow(row.lcn)}>
                    <Icon name={open ? 'chevron-down' : 'chevron-right'} size={15} />
                  </button>
                </td>
                <td class="check">
                  <input type="checkbox" checked={!row.allOff} indeterminate={row.someOff && !row.allOff} disabled={!isAdmin() || busy === key} aria-label={`Carry channel ${row.lcn}`} onchange={(e) => setRowEnabled(row, e.currentTarget.checked)} />
                </td>
                <td class="num lcn">{row.lcn}</td>
                <td class="nowrap">
                  <span class="row-tight">
                    {#if logoSrc(row.channel)}<img class="logo" src={logoSrc(row.channel)} alt="" loading="lazy" />{/if}
                    {#if isAdmin()}<button class="link" onclick={() => editChannel(row.channel)}>{row.channel.name}</button>{:else}<strong>{row.channel.name}</strong>{/if}
                    {#if isHd(row.channel.service_type)}<Badge tone="accent">HD</Badge>{/if}
                  </span>
                </td>
                <td class="nowrap">
                  {#if row.published}
                    {where(row.channel)}
                    {#if row.pinned}<span class="muted tiny" title="Chosen by hand; otherwise the first transmitter in the scan plan wins.">· chosen</span>{/if}
                  {:else}<span class="muted">not carried</span>{/if}
                </td>
                <td class="num nowrap">
                  <button class="link plain" onclick={() => toggleRow(row.lcn)} title="Show sources">
                    {row.sources.length}{#if row.editions > 1}<span class="muted tiny">&nbsp;· {row.editions} regions</span>{/if}
                  </button>
                </td>
                <td class="now">
                  {#if programme}<span class="programme">{programme.title}</span> <span class="muted small">→ {clock.format(new Date(programme.end_at))}</span>{:else}<span class="muted">—</span>{/if}
                </td>
                <td class="actions">
                  <Menu label={`Actions for ${row.channel.name}`}>
                    {#if isAdmin()}
                      <button onclick={() => editChannel(row.channel)}><Icon name="settings" size={16} />Name, logo, fallbacks…</button>
                      <hr />
                    {/if}
                    <button onclick={() => copyStream(row.channel)}><Icon name="copy" size={16} />Copy stream URL</button>
                    <a href={playlistHref(row.channel)} download={playlistName(row.channel)}><Icon name="play" size={16} />Open in VLC</a>
                  </Menu>
                </td>
              </tr>
              {#if open}
                <tr class="expanded">
                  <td></td>
                  <td colspan="7">
                    <table class="sources">
                      <thead>
                        <tr>
                          <th class="check" title="Which source the lineup carries">Use</th>
                          <th class="check" title="Unticked services are never used">On</th>
                          <th>Service</th>
                          <th>Transmitter · mux</th>
                          <th>Role</th>
                        </tr>
                      </thead>
                      <tbody>
                        <tr>
                          <td class="check"><input type="radio" name={`use-${row.lcn}`} checked={!row.pinned} disabled={!isAdmin() || busy === key} onchange={() => useSource(row, 'auto')} aria-label="Automatic" /></td>
                          <td></td>
                          <td colspan="3" class="muted">Automatic: first transmitter in the scan plan</td>
                        </tr>
                        {#each row.sources as source (source.channel.id)}
                          {@const role = roleLabel[source.role]}
                          {@const usable = source.role === 'used' || source.role === 'backup' || source.role === 'region'}
                          <tr class:off={!usable}>
                            <td class="check"><input type="radio" name={`use-${row.lcn}`} checked={row.pinned?.id === source.channel.id} disabled={!isAdmin() || busy === key || !usable} onchange={() => useSource(row, source.channel.id)} aria-label={`Use ${source.channel.name} from ${where(source.channel)}`} /></td>
                            <td class="check"><input type="checkbox" checked={!source.channel.is_hidden} disabled={!isAdmin() || busy === key} onchange={(e) => setSourceEnabled(row, source.channel, e.currentTarget.checked)} aria-label={`Enable ${source.channel.name} from ${where(source.channel)}`} /></td>
                            <td class="nowrap">{source.channel.name} <span class="muted mono tiny">{source.channel.id.replace(/^service-/, '')}</span></td>
                            <td class="nowrap">{where(source.channel)} <span class="muted">{mhz(source.channel.frequency_hz)}</span></td>
                            <td class="nowrap">
                              <Badge tone={role.tone}>{role.text}</Badge>
                              {#if source.role === 'mux-off' || source.role === 'no-plan'}<a class="tiny" href={href('tuners/muxes')}>muxes</a>{/if}
                            </td>
                          </tr>
                        {/each}
                      </tbody>
                    </table>
                    <p class="muted tiny legend">Backups carry the same programmes and are tried automatically when the source in use cannot be tuned. Other regions are only tried if listed under fallbacks.</p>
                  </td>
                </tr>
              {/if}
            {/each}
          </tbody>
        </table>
      </div>
      <div class="card-footer muted small">{visibleRows.length} of {rows.length} channels · {counts.total} carried</div>
    {/if}
  </section>
{:else}
  <Playlists />
{/if}

<ChannelEditDialog bind:open={editOpen} channelId={editId} />

<style>
  .logo {
    width: 24px;
    height: 16px;
    object-fit: contain;
  }
  .link {
    background: none;
    border: 0;
    padding: 0;
    font: inherit;
    font-weight: 600;
    color: inherit;
    cursor: pointer;
    text-align: left;
  }
  .link:hover {
    text-decoration: underline;
  }
  .toolbar {
    display: flex;
    align-items: center;
    gap: var(--space-2);
    flex-wrap: wrap;
    margin-bottom: var(--space-3);
  }
  .search {
    position: relative;
    flex: 0 1 280px;
  }
  .search :global(.icon) {
    position: absolute;
    left: 8px;
    top: 50%;
    transform: translateY(-50%);
    color: var(--text-3);
  }
  .search .input-sm {
    width: 100%;
    padding-left: 28px;
  }
  .link.plain {
    font-weight: 400;
    color: inherit;
  }
  .sources {
    width: auto;
    border-collapse: collapse;
    font-size: 0.84rem;
  }
  .sources th {
    text-align: left;
    font-weight: 600;
    color: var(--text-3);
    padding: 2px var(--space-3) 4px 0;
  }
  .sources td {
    padding: 3px var(--space-3) 3px 0;
    background: transparent;
  }
  .sources tr.off td {
    color: var(--text-3);
  }
  .legend {
    margin: var(--space-2) 0 0;
  }
  .lcn {
    font-weight: 650;
    color: var(--text-2);
  }
  .now {
    max-width: 320px;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  @media (max-width: 900px) {
    .now {
      display: none;
    }
  }
</style>
