<script lang="ts">
  import { api, type KnownMultiplex, type ScanTarget } from '../../api';
  import Icon from '../../ui/Icon.svelte';
  import Badge from '../../ui/Badge.svelte';
  import EmptyState from '../../ui/EmptyState.svelte';
  import { navigate } from '../../router.svelte';
  import { catalogue, live, refreshCatalogue, refreshOperations } from '../../stores/data.svelte';
  import { isAdmin } from '../../stores/session.svelte';
  import { toastError } from '../../stores/toasts.svelte';
  import { ago, isRadio, isTelevision, mhz, tunerState } from '../../format';
  import { servicesFilter } from './filter.svelte';

  let targets = $state<ScanTarget[]>([]);
  let loaded = $state(false);
  let busy = $state('');

  const load = () =>
    api
      .scanTargets()
      .then((result) => (targets = result.targets))
      .catch(() => undefined)
      .finally(() => (loaded = true));
  $effect(() => {
    void load();
  });

  const frontends = $derived(live.operations?.frontends ?? []);
  const scanRunning = $derived(live.operations?.scan.status === 'running');
  const scanFree = $derived(live.operations?.capacity.scan_available ?? false);
  const keyOf = (frequency: number, system: string) => `${frequency}/${system}`;

  interface Row {
    key: string;
    target: ScanTarget | null;
    mux: KnownMultiplex | null;
    frequency: number;
    system: string;
  }

  /// Plan targets first, in plan order; then muxes still in the catalogue
  /// that no longer belong to the plan (an old transmitter, a removed mux).
  const rows = $derived.by(() => {
    const byKey = new Map(catalogue.multiplexes.map((mux) => [keyOf(mux.frequency_hz, mux.delivery_system), mux]));
    const list: Row[] = targets.map((target) => {
      const key = keyOf(target.frequency_hz, target.delivery_system);
      return { key, target, mux: byKey.get(key) ?? null, frequency: target.frequency_hz, system: target.delivery_system };
    });
    const planned = new Set(list.map((row) => row.key));
    for (const mux of catalogue.multiplexes) {
      const key = keyOf(mux.frequency_hz, mux.delivery_system);
      if (!planned.has(key)) list.push({ key, target: null, mux, frequency: mux.frequency_hz, system: mux.delivery_system });
    }
    return list;
  });

  function counts(mux: KnownMultiplex | null) {
    const services = mux ? catalogue.channels.filter((c) => c.multiplex_id === mux.id) : [];
    const current = services.filter((c) => !c.is_stale);
    return {
      tv: current.filter((c) => isTelevision(c.service_type)).length,
      radio: current.filter((c) => isRadio(c.service_type)).length,
      other: current.filter((c) => !isTelevision(c.service_type) && !isRadio(c.service_type)).length,
      stale: services.length - current.length,
    };
  }

  async function act(key: string, action: () => Promise<{ targets: ScanTarget[] } | unknown>) {
    busy = key;
    try {
      const result = await action();
      if (result && typeof result === 'object' && 'targets' in result) targets = (result as { targets: ScanTarget[] }).targets;
      await refreshCatalogue();
    } catch (err) {
      toastError(err);
    } finally {
      busy = '';
    }
  }

  const setEnabled = (row: Row, enabled: boolean) => act(row.key, () => api.setScanTargetEnabled(row.frequency, row.system, enabled));
  const remove = (row: Row) => row.target?.manual_id != null && act(row.key, () => api.removeManualMux(row.target!.manual_id!));
  async function scanOne(row: Row) {
    busy = row.key;
    try {
      await api.scanMux(row.frequency, row.system);
      await refreshOperations();
    } catch (err) {
      toastError(err, 'Scan not started.');
    } finally {
      busy = '';
    }
  }

  function openServices(mux: KnownMultiplex) {
    servicesFilter.mux = mux.id;
    navigate('tuners/services');
  }

  // ---- add by hand -------------------------------------------------------
  let addMhz = $state('');
  let addSystem = $state<'DVB-T' | 'DVB-T2'>('DVB-T');
  let addBandwidth = $state(8);
  let addPlp = $state('');
  const addHz = $derived(Math.round(Number(addMhz) * 1_000_000));
  const addValid = $derived(Number.isFinite(addHz) && addHz >= 174_000_000 && addHz <= 862_000_000);

  async function add(event: SubmitEvent) {
    event.preventDefault();
    if (!addValid) return;
    await act('add', () =>
      api.addManualMux({
        frequency_hz: addHz,
        bandwidth_hz: addBandwidth * 1_000_000,
        delivery_system: addSystem,
        plp_id: addSystem === 'DVB-T2' && addPlp.trim() !== '' ? Number(addPlp) : null,
      }),
    );
    addMhz = '';
    addPlp = '';
  }
</script>

<section class="card">
  {#if !loaded}
    <div class="card-body"><div class="skeleton" style="height: 160px"></div></div>
  {:else if rows.length === 0}
    <EmptyState icon="signal" title="No muxes" description="Pick a transmitter on the Scan tab, or add a mux by hand below." />
  {:else}
    <div class="table-wrap">
      <table class="table dense">
        <thead>
          <tr>
            <th class="check" title="Unticked muxes are not scanned or tuned, and their services are left out of every lineup.">On</th>
            <th>Name</th>
            <th class="num">Frequency</th>
            <th class="num">BW</th>
            <th>System</th>
            <th>Source</th>
            <th class="num">TV</th>
            <th class="num">Radio</th>
            <th class="num">Data</th>
            <th class="num" title="Services a complete rescan no longer lists">Stale</th>
            <th>Tuned by</th>
            <th>Last seen</th>
            <th class="actions"><span class="sr-only">Actions</span></th>
          </tr>
        </thead>
        <tbody>
          {#each rows as row (row.key)}
            {@const n = counts(row.mux)}
            {@const on = row.target?.enabled ?? false}
            {@const tuners = frontends.filter((f) => f.mux?.frequency_hz === row.frequency && f.mux?.delivery_system === row.system)}
            <tr class:off={!on}>
              <td class="check">
                {#if row.target}
                  <input type="checkbox" checked={on} disabled={!isAdmin() || busy === row.key} aria-label={`Enable ${mhz(row.frequency)}`} onchange={(e) => setEnabled(row, e.currentTarget.checked)} />
                {/if}
              </td>
              <td class="nowrap">
                {#if row.mux}<button class="link" title="Show this mux's services" onclick={() => openServices(row.mux!)}>{row.mux.name || row.target?.label || 'Unnamed'}</button>
                {:else}<span class="muted">{row.target?.label || '—'}</span>{/if}
              </td>
              <td class="num">{mhz(row.frequency)}</td>
              <td class="num">{row.target ? row.target.bandwidth_hz / 1_000_000 : row.mux ? row.mux.bandwidth_hz / 1_000_000 : '—'} MHz</td>
              <td class="nowrap">{row.system}{row.target?.plp_id != null ? ` PLP ${row.target.plp_id}` : ''}</td>
              <td class="nowrap">
                {#if !row.target}<Badge tone="warning">not in plan</Badge>
                {:else if row.target.manual_id != null}<Badge tone="accent">manual</Badge>
                {:else}{row.target.transmitter_site || '—'}{/if}
              </td>
              <td class="num">{row.mux ? n.tv : '—'}</td>
              <td class="num">{row.mux ? n.radio : '—'}</td>
              <td class="num">{row.mux ? n.other : '—'}</td>
              <td class="num">{n.stale || '—'}</td>
              <td class="nowrap">
                {#each tuners as f (`${f.adapter_index}:${f.frontend_index}`)}
                  <Badge tone={tunerState(f.state).tone}><span class="mono">a{f.adapter_index}/f{f.frontend_index}</span> {tunerState(f.state).label}</Badge>
                {:else}<span class="muted">—</span>{/each}
              </td>
              <td class="muted nowrap">{row.mux ? ago(row.mux.last_seen_at) : 'never scanned'}</td>
              <td class="actions">
                {#if isAdmin() && row.target}
                  <span class="row-tight">
                    <button class="btn btn-sm btn-ghost" title="Scan only this mux" disabled={!on || scanRunning || !scanFree || busy === row.key} onclick={() => scanOne(row)}><Icon name="refresh" size={14} />Scan</button>
                    {#if row.target.manual_id != null}
                      <button class="btn btn-sm btn-ghost btn-icon" title="Remove this mux" aria-label="Remove" disabled={busy === row.key} onclick={() => remove(row)}><Icon name="trash" size={14} /></button>
                    {/if}
                  </span>
                {/if}
              </td>
            </tr>
          {/each}
        </tbody>
      </table>
    </div>
  {/if}
  {#if isAdmin()}
    <form class="card-footer add" onsubmit={add}>
      <span class="small strong">Add mux</span>
      <input class="input-sm freq" inputmode="decimal" placeholder="MHz, e.g. 562" bind:value={addMhz} aria-label="Frequency in MHz" />
      <select class="select-sm" bind:value={addSystem} aria-label="Delivery system">
        <option value="DVB-T">DVB-T</option>
        <option value="DVB-T2">DVB-T2</option>
      </select>
      <select class="select-sm" bind:value={addBandwidth} aria-label="Bandwidth">
        <option value={8}>8 MHz</option>
        <option value={7}>7 MHz</option>
        <option value={6}>6 MHz</option>
      </select>
      {#if addSystem === 'DVB-T2'}<input class="input-sm plp" inputmode="numeric" placeholder="PLP (auto)" bind:value={addPlp} aria-label="PLP id" />{/if}
      <button class="btn btn-sm" type="submit" disabled={!addValid || busy === 'add'}><Icon name="plus" size={14} />Add</button>
      <span class="muted tiny">Tuned with auto FEC/QAM/guard. Scan it afterwards to read its services.</span>
    </form>
  {/if}
</section>

<style>
  .link {
    background: none;
    border: 0;
    padding: 0;
    font: inherit;
    font-weight: 600;
    color: var(--accent-text);
    cursor: pointer;
    text-align: left;
  }
  .link:hover {
    text-decoration: underline;
  }
  .add {
    justify-content: flex-start;
    gap: var(--space-2);
    flex-wrap: wrap;
  }
  .freq {
    width: 130px;
  }
  .plp {
    width: 100px;
  }
</style>
