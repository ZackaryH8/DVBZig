<script lang="ts">
  import { api, type KnownChannel } from '../../api';
  import Icon from '../../ui/Icon.svelte';
  import Badge from '../../ui/Badge.svelte';
  import EmptyState from '../../ui/EmptyState.svelte';
  import ChannelEditDialog from '../ChannelEditDialog.svelte';
  import { catalogue, refreshCatalogue } from '../../stores/data.svelte';
  import { isAdmin } from '../../stores/session.svelte';
  import { toastError } from '../../stores/toasts.svelte';
  import { logoSrc } from '../../stores/logos.svelte';
  import { ago, isHd, isRadio, isTelevision, mhz } from '../../format';
  import { servicesFilter } from './filter.svelte';

  type Kind = 'all' | 'tv' | 'radio' | 'data';
  type SortKey = 'lcn' | 'name' | 'sid' | 'mux' | 'type';

  let search = $state('');
  let kind = $state<Kind>('all');
  let showStale = $state(false);
  let sortKey = $state<SortKey>('lcn');
  let sortDesc = $state(false);
  let busy = $state('');
  let editOpen = $state(false);
  let editId = $state('');

  /// Channel ids are `service-<onid>-<tsid>-<sid>`.
  function triplet(id: string) {
    const match = /^service-(\d+)-(\d+)-(\d+)$/.exec(id);
    return match ? { onid: Number(match[1]), tsid: Number(match[2]), sid: Number(match[3]) } : null;
  }
  const hex = (value: number) => `0x${value.toString(16)}`;

  function typeLabel(c: KnownChannel) {
    const code = c.service_type === null ? '' : ` (0x${c.service_type.toString(16).padStart(2, '0')})`;
    if (isHd(c.service_type)) return `HD TV${code}`;
    if (isTelevision(c.service_type)) return `SD TV${code}`;
    if (isRadio(c.service_type)) return `Radio${code}`;
    return c.service_type === null ? 'Unknown' : `Data${code}`;
  }

  function status(c: KnownChannel): { label: string; tone: 'neutral' | 'success' | 'warning' } {
    if (c.is_stale) return { label: 'stale', tone: 'warning' };
    if (c.is_hidden) return { label: 'disabled', tone: 'neutral' };
    if (!isTelevision(c.service_type)) return { label: 'not TV', tone: 'neutral' };
    if (c.logical_channel_number === null) return { label: 'no LCN', tone: 'warning' };
    if (!c.broadcast_visible) return { label: 'invisible flag', tone: 'neutral' };
    return catalogue.lineup.some((e) => e.channel_id === c.id) ? { label: 'in lineup', tone: 'success' } : { label: 'other region', tone: 'neutral' };
  }

  const normalise = (value: string) => value.normalize('NFKD').replace(/[̀-ͯ]/g, '').toLowerCase();

  const rows = $derived.by(() => {
    const term = normalise(search.trim());
    const list = catalogue.channels.filter((c) => {
      if (!showStale && c.is_stale) return false;
      if (servicesFilter.mux && c.multiplex_id !== servicesFilter.mux) return false;
      if (kind === 'tv' && !isTelevision(c.service_type)) return false;
      if (kind === 'radio' && !isRadio(c.service_type)) return false;
      if (kind === 'data' && (isTelevision(c.service_type) || isRadio(c.service_type))) return false;
      if (!term) return true;
      const t = triplet(c.id);
      return normalise(`${c.logical_channel_number ?? ''} ${c.name} ${c.broadcast_name} ${c.provider} ${c.multiplex_name} ${c.transmitter_site} ${t ? `${t.sid} ${hex(t.sid)}` : ''}`).includes(term);
    });
    const value = (c: KnownChannel): string | number => {
      switch (sortKey) {
        case 'lcn': return c.logical_channel_number ?? 99999;
        case 'name': return normalise(c.name);
        case 'sid': return triplet(c.id)?.sid ?? 0;
        case 'mux': return c.frequency_hz;
        case 'type': return c.service_type ?? 999;
      }
    };
    return list.sort((a, b) => {
      const x = value(a);
      const y = value(b);
      const order = x < y ? -1 : x > y ? 1 : a.name.localeCompare(b.name);
      return sortDesc ? -order : order;
    });
  });

  const staleCount = $derived(catalogue.channels.filter((c) => c.is_stale).length);

  function sortBy(next: SortKey) {
    if (sortKey === next) sortDesc = !sortDesc;
    else {
      sortKey = next;
      sortDesc = false;
    }
  }
  const arrow = (k: SortKey) => (sortKey === k ? (sortDesc ? ' ▾' : ' ▴') : '');

  async function setEnabled(c: KnownChannel, enabled: boolean) {
    busy = c.id;
    try {
      await (enabled ? api.unhideChannel(c.id) : api.hideChannel(c.id));
    } catch (err) {
      toastError(err);
    } finally {
      busy = '';
      await refreshCatalogue();
    }
  }

  function edit(c: KnownChannel) {
    editId = c.id;
    editOpen = true;
  }
</script>

<div class="toolbar">
  <div class="search">
    <Icon name="search" size={16} />
    <input class="input-sm" placeholder="Name, provider, SID…" bind:value={search} aria-label="Search services" />
  </div>
  <select class="select-sm" bind:value={servicesFilter.mux} aria-label="Mux">
    <option value="">All muxes</option>
    {#each catalogue.multiplexes as mux (mux.id)}<option value={mux.id}>{mux.name || 'mux'} · {mhz(mux.frequency_hz)}</option>{/each}
  </select>
  <select class="select-sm" bind:value={kind} aria-label="Type">
    <option value="all">All types</option>
    <option value="tv">TV</option>
    <option value="radio">Radio</option>
    <option value="data">Data/other</option>
  </select>
  {#if staleCount}<label class="row-tight small"><input type="checkbox" bind:checked={showStale} />Show stale ({staleCount})</label>{/if}
</div>

<section class="card">
  {#if !catalogue.loaded}
    <div class="card-body"><div class="skeleton" style="height: 200px"></div></div>
  {:else if rows.length === 0}
    <EmptyState icon="search" title={catalogue.channels.length ? 'No services match' : 'No services yet'} description={catalogue.channels.length ? '' : 'Run a scan.'} />
  {:else}
    <div class="table-wrap">
      <table class="table dense">
        <thead>
          <tr>
            <th class="check" title="Unticked services are left out of every exported lineup (HDHomeRun, M3U, XMLTV).">On</th>
            <th class="num sortable" onclick={() => sortBy('lcn')}>LCN{arrow('lcn')}</th>
            <th class="sortable" onclick={() => sortBy('name')}>Name{arrow('name')}</th>
            <th>Provider</th>
            <th class="sortable" onclick={() => sortBy('type')}>Type{arrow('type')}</th>
            <th class="num sortable" onclick={() => sortBy('sid')}>SID{arrow('sid')}</th>
            <th class="num">ONID</th>
            <th class="num">TSID</th>
            <th class="sortable" onclick={() => sortBy('mux')}>Mux{arrow('mux')}</th>
            <th>Transmitter</th>
            <th>Status</th>
            <th>Last seen</th>
          </tr>
        </thead>
        <tbody>
          {#each rows as c (c.id)}
            {@const t = triplet(c.id)}
            {@const s = status(c)}
            <tr class:off={c.is_hidden || c.is_stale}>
              <td class="check"><input type="checkbox" checked={!c.is_hidden} disabled={!isAdmin() || busy === c.id} aria-label={`Enable ${c.name}`} onchange={(e) => setEnabled(c, e.currentTarget.checked)} /></td>
              <td class="num">{c.logical_channel_number ?? '—'}</td>
              <td class="nowrap">
                <span class="row-tight">
                  {#if logoSrc(c)}<img class="logo" src={logoSrc(c)} alt="" loading="lazy" />{/if}
                  {#if isAdmin()}<button class="link" onclick={() => edit(c)}>{c.name}</button>{:else}{c.name}{/if}
                  {#if c.has_display_name}<span class="muted tiny" title="Broadcast name">({c.broadcast_name})</span>{/if}
                </span>
              </td>
              <td class="muted nowrap">{c.provider || '—'}</td>
              <td class="nowrap">{typeLabel(c)}</td>
              <td class="num mono" title={t ? String(t.sid) : ''}>{t ? `${t.sid}` : '—'}</td>
              <td class="num mono">{t ? t.onid : '—'}</td>
              <td class="num mono">{t ? t.tsid : '—'}</td>
              <td class="nowrap">{c.multiplex_name || '—'} <span class="muted">{mhz(c.frequency_hz)}</span></td>
              <td class="nowrap">{c.transmitter_site || '—'}</td>
              <td><Badge tone={s.tone}>{s.label}</Badge></td>
              <td class="muted nowrap">{ago(c.last_seen_at)}</td>
            </tr>
          {/each}
        </tbody>
      </table>
    </div>
    <div class="card-footer muted small">{rows.length} of {catalogue.channels.length} services</div>
  {/if}
</section>

<ChannelEditDialog bind:open={editOpen} channelId={editId} />

<style>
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
</style>
