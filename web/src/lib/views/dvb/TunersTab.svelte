<script lang="ts">
  import { api, type Adapter, type OperationalFrontend, type SignalHistorySample, type TunerMode, type TunerPin, type TunerSystems } from '../../api';
  import Icon from '../../ui/Icon.svelte';
  import Badge from '../../ui/Badge.svelte';
  import EmptyState from '../../ui/EmptyState.svelte';
  import SignalChart from '../../ui/SignalChart.svelte';
  import { catalogue, live, refreshOperations } from '../../stores/data.svelte';
  import { isAdmin } from '../../stores/session.svelte';
  import { toastError } from '../../stores/toasts.svelte';
  import { mhz, tunerState, usedElsewhere } from '../../format';
  import { ber, blocks, cnr } from '../../signal';

  let adapters = $state<Adapter[]>([]);
  let pins = $state<TunerPin[]>([]);
  let history = $state<SignalHistorySample[]>([]);
  let hours = $state(24);
  let chartTuner = $state('');
  let expanded = $state(new Set<string>());
  let busy = $state(new Set<string>());

  const loadPins = () => api.tunerPins().then((result) => (pins = result.pins)).catch(() => undefined);

  $effect(() => {
    const load = () => api.adapters().then((result) => (adapters = result.adapters)).catch(() => undefined);
    void load();
    void loadPins();
    const timer = setInterval(load, 30_000);
    return () => clearInterval(timer);
  });

  $effect(() => {
    const range = hours;
    const load = () => api.signalHistory(range).then((result) => (history = result.samples)).catch(() => undefined);
    void load();
    const timer = setInterval(load, 60_000);
    return () => clearInterval(timer);
  });

  const frontends = $derived(live.operations?.frontends ?? []);
  const key = (f: { adapter_index: number; frontend_index: number }) => `${f.adapter_index}:${f.frontend_index}`;
  const device = (f: { adapter_index: number; frontend_index: number }) => `adapter${f.adapter_index}/frontend${f.frontend_index}`;
  $effect(() => {
    if (!chartTuner && frontends[0]) chartTuner = key(frontends[0]);
  });

  const hardware = (f: OperationalFrontend) => adapters.find((a) => a.index === f.adapter_index)?.frontends.find((item) => item.index === f.frontend_index);
  const adapterOf = (f: OperationalFrontend) => adapters.find((a) => a.index === f.adapter_index);
  const signalFor = (f: OperationalFrontend) =>
    live.metrics?.tuners.signals.find((s) => s.adapter_index === f.adapter_index && s.frontend_index === f.frontend_index) ?? null;
  const pinFor = (f: OperationalFrontend) => pins.find((p) => p.adapter_index === f.adapter_index && p.frontend_index === f.frontend_index);
  const chartSamples = $derived(history.filter((s) => `${s.adapter_index}:${s.frontend_index}` === chartTuner));

  function product(f: OperationalFrontend) {
    const item = hardware(f);
    if (!item) return '';
    return item.usb.product || item.name;
  }


  function toggle(set: Set<string>, id: string, on: boolean) {
    const next = new Set(set);
    if (on) next.add(id);
    else next.delete(id);
    return next;
  }

  async function run(f: OperationalFrontend, action: () => Promise<unknown>, failure: string) {
    const id = key(f);
    busy = toggle(busy, id, true);
    try {
      await action();
    } catch (err) {
      toastError(err, failure);
    } finally {
      busy = toggle(busy, id, false);
      await Promise.all([refreshOperations(), loadPins()]);
    }
  }

  const setMode = (f: OperationalFrontend, mode: TunerMode) =>
    run(f, () => api.setTunerMode(f.adapter_index, f.frontend_index, mode), `${device(f)}: mode not changed.`);

  const setSystems = (f: OperationalFrontend, systems: TunerSystems) =>
    run(f, () => api.setTunerSystems(f.adapter_index, f.frontend_index, systems), `${device(f)}: systems not changed.`);

  const setPin = (f: OperationalFrontend, muxId: string) =>
    run(
      f,
      () => (muxId ? api.setWarmPin(f.adapter_index, f.frontend_index, muxId) : api.clearWarmPin(f.adapter_index, f.frontend_index)),
      `${device(f)}: pin not changed.`,
    );

  // A mux can be pinned to one tuner at a time.
  const pinnedElsewhere = (f: OperationalFrontend, muxId: string) => pins.some((p) => p.multiplex_id === muxId && key(p) !== key(f));

  const lingerOptions = [[0, 'off'], [30, '30 s'], [120, '2 min'], [600, '10 min'], [1800, '30 min'], [3600, '1 h']] as const;
  const linger = $derived(live.operations?.hdhomerun.linger_seconds ?? null);
  async function saveLinger(seconds: number) {
    try {
      await api.setTunerLinger(seconds);
    } catch (err) {
      toastError(err);
    }
    await refreshOperations();
  }
</script>

{#if frontends.length === 0}
  <section class="card">
    <EmptyState icon="tuner" title={live.operations ? 'No frontends found' : 'Loading…'} description={live.operations ? 'Nothing under /dev/dvb. In Docker, pass the device through (devices: - /dev/dvb:/dev/dvb).' : ''} />
  </section>
{:else}
  <section class="card">
    <div class="table-wrap">
      <table class="table dense">
        <thead>
          <tr>
            <th class="check"><span class="sr-only">Details</span></th>
            <th class="check" title="Unticked = disabled: DVBZig never opens this frontend and doesn't offer it to Plex.">On</th>
            <th>Device</th>
            <th>Hardware</th>
            <th title="Which delivery systems DVBZig may use this frontend for. A DVB-T-only frontend is never given a T2 mux, and vice versa.">Use for</th>
            <th title="Shared: released to other programs while idle. Reserved: DVBZig holds dvr0 while idle (frontend stays asleep).">Mode</th>
            <th>State</th>
            <th>Tuned to</th>
            <th class="num" title="Strength · signal-to-noise">Signal</th>
            <th class="num" title="Bit error rate · uncorrected blocks">BER · UNC</th>
            <th title="Keep this frontend tuned to one mux permanently.">Pinned mux</th>
          </tr>
        </thead>
        <tbody>
          {#each frontends as f (key(f))}
            {@const state = f.in_use_elsewhere ? usedElsewhere : tunerState(f.state)}
            {@const signal = signalFor(f)}
            {@const info = hardware(f)}
            {@const pin = pinFor(f)}
            {@const open = expanded.has(key(f))}
            {@const disabled = f.mode === 'disabled'}
            {@const locked = !!signal?.locked}
            <tr class:off={disabled || !f.present} class:expanded={open}>
              <td class="check">
                <button class="btn btn-ghost btn-icon btn-sm" aria-expanded={open} aria-label={`Details for ${device(f)}`} onclick={() => (expanded = toggle(expanded, key(f), !open))}>
                  <Icon name={open ? 'chevron-down' : 'chevron-right'} size={15} />
                </button>
              </td>
              <td class="check">
                <input type="checkbox" checked={!disabled} disabled={!isAdmin() || !f.present || busy.has(key(f))} aria-label={`Enable ${device(f)}`}
                  onchange={(e) => setMode(f, e.currentTarget.checked ? 'shared' : 'disabled')} />
              </td>
              <td class="mono nowrap">{device(f)}</td>
              <td class="nowrap" title={info ? `${info.usb.manufacturer} ${info.usb.product} · ${info.name} · ${info.delivery_systems.join(', ')}` : ''}>{product(f) || '—'}</td>
              <td>
                <select class="select-sm" value={f.systems ?? 'all'} disabled={!isAdmin() || disabled || !f.present || busy.has(key(f))} aria-label={`Delivery systems for ${device(f)}`}
                  onchange={(e) => setSystems(f, e.currentTarget.value as TunerSystems)}>
                  <option value="all">T + T2</option>
                  <option value="DVB-T" disabled={!!info && !info.delivery_systems.includes('DVB-T')}>T only</option>
                  <option value="DVB-T2" disabled={!!info && !info.delivery_systems.includes('DVB-T2')}>T2 only</option>
                </select>
              </td>
              <td>
                <select class="select-sm" value={disabled ? 'shared' : f.mode} disabled={!isAdmin() || disabled || !f.present || busy.has(key(f))} aria-label={`Mode for ${device(f)}`}
                  onchange={(e) => setMode(f, e.currentTarget.value as TunerMode)}>
                  <option value="shared">Shared</option>
                  <option value="reserved">Reserved</option>
                </select>
                {#if f.mode === 'reserved' && f.hold === 'blocked'}<span class="warn" title="Another program holds dvr0; DVBZig keeps retrying."><Icon name="alert" size={14} /></span>{/if}
              </td>
              <td class="nowrap">
                <Badge tone={state.tone} dot>{state.label}{f.client_count ? ` ×${f.client_count}` : ''}</Badge>
                {#if disabled && f.state !== 'disabled'}<span class="muted tiny" title="Disables once the current subscribers stop.">pending</span>{/if}
                {#if f.error && (f.state === 'failed' || f.state === 'recovering')}<span class="warn" title={f.error}><Icon name="alert" size={14} /></span>{/if}
              </td>
              <td class="nowrap" title={f.mux ? `${mhz(f.mux.frequency_hz)} ${f.mux.delivery_system}` : ''}>{#if f.mux}{f.mux.name || mhz(f.mux.frequency_hz)}{:else}<span class="muted">—</span>{/if}</td>
              <td class="num">{#if locked && signal}{signal.strength_percent != null ? `${signal.strength_percent}%` : '—'} · {cnr(signal)}{:else}—{/if}</td>
              <td class="num">{#if locked && signal}{ber(signal)} · {blocks(signal)}{:else}—{/if}</td>
              <td>
                <select class="select-sm pin" value={pin?.multiplex_id ?? ''} disabled={!isAdmin() || disabled || !f.present || busy.has(key(f)) || !catalogue.multiplexes.length} aria-label={`Pinned mux for ${device(f)}`}
                  onchange={(e) => setPin(f, e.currentTarget.value)}>
                  <option value="">—</option>
                  {#each catalogue.multiplexes as mux (mux.id)}
                    <option value={mux.id} disabled={pinnedElsewhere(f, mux.id)}>{mux.name || mhz(mux.frequency_hz)}</option>
                  {/each}
                </select>
              </td>
            </tr>
            {#if open}
              {@const nodes = adapterOf(f)?.nodes}
              <tr class="expanded">
                <td></td>
                <td colspan="10">
                  {#if info}
                    <dl class="kv">
                      <dt>Path</dt><dd class="mono">/dev/dvb/{device(f)}</dd>
                      <dt>Driver</dt><dd>{info.name} <span class="muted">({info.legacy_type})</span></dd>
                      <dt>Product</dt><dd>{[info.usb.manufacturer, info.usb.product].filter(Boolean).join(' ') || '—'}</dd>
                      <dt>Systems</dt><dd>{info.delivery_systems.join(', ') || '—'}</dd>
                      <dt>USB</dt><dd class="mono">{info.usb.vendor_id ? `${info.usb.vendor_id}:${info.usb.product_id}` : '—'}{info.usb.bus ? ` bus ${info.usb.bus} port ${info.usb.port_path}` : ''}{info.usb.speed_mbps ? ` · ${info.usb.speed_mbps} Mbit/s` : ''}</dd>
                      <dt>Serial</dt><dd class="mono">{info.usb.serial || '—'}</dd>
                      <dt>Range</dt><dd class="tabular">{mhz(info.frequency_min_hz)} – {mhz(info.frequency_max_hz)}{info.frequency_step_hz ? `, step ${info.frequency_step_hz / 1000} kHz` : ''}</dd>
                      <dt>DVB API</dt><dd class="tabular">{info.dvb_api_version.major}.{info.dvb_api_version.minor}</dd>
                      <dt>Nodes</dt><dd class="mono">{['frontend', nodes?.demux && 'demux', nodes?.dvr && 'dvr', nodes?.network && 'net'].filter(Boolean).join(' ')}</dd>
                      <dt>Hold</dt><dd class="mono">{f.mode}{f.hold !== 'none' ? ` · dvr ${f.hold}` : ''}{f.holding_frontend ? ' · frontend open' : ''}{f.in_use_elsewhere ? ' · busy elsewhere' : ''}</dd>
                      <dt>Lock</dt><dd class="mono">rf {f.rf_locked ? 'yes' : 'no'} · psi {f.psi_ready ? 'yes' : 'no'}{f.scan_eligible ? '' : ' · not scan-eligible'}</dd>
                      {#if f.error}<dt>Error</dt><dd class="err">{f.error}</dd>{/if}
                      <dt>Caps</dt><dd class="caps">{info.capabilities.features.join(' ') || '—'}</dd>
                    </dl>
                  {:else}
                    <span class="muted">Hardware details unavailable{f.present ? '' : ' (device not present)'}.</span>
                  {/if}
                  {#if f.mux?.services.some((s) => s.active_clients > 0)}
                    <p class="small subs">Subscriptions: {f.mux.services.filter((s) => s.active_clients > 0).map((s) => `${s.name} ×${s.active_clients}`).join(', ')}</p>
                  {/if}
                </td>
              </tr>
            {/if}
          {/each}
        </tbody>
      </table>
    </div>
    {#if isAdmin() && linger !== null}
      <div class="card-footer options">
        <label class="row-tight small" title="How long a frontend stays tuned after its last subscriber leaves. DVBZig takes it back immediately for another mux, a scan or EPG.">
          Linger after last subscriber
          <select class="select-sm" value={linger} onchange={(e) => saveLinger(Number(e.currentTarget.value))}>
            {#if !lingerOptions.some(([s]) => s === linger)}<option value={linger}>{linger} s</option>{/if}
            {#each lingerOptions as [seconds, label] (seconds)}<option value={seconds}>{label}</option>{/each}
          </select>
        </label>
      </div>
    {/if}
  </section>

  <section class="card section">
    <div class="card-header">
      <div><h2>Signal history</h2></div>
      <div class="row">
        {#if frontends.length > 1}
          <select class="select-sm" bind:value={chartTuner} aria-label="Frontend">
            {#each frontends as f (key(f))}<option value={key(f)}>{device(f)}</option>{/each}
          </select>
        {/if}
        <div class="segmented" role="group" aria-label="Time range">
          {#each [[6, '6 h'], [24, '24 h'], [168, '7 d']] as [value, label]}
            <button aria-pressed={hours === value} onclick={() => (hours = value as number)}>{label}</button>
          {/each}
        </div>
      </div>
    </div>
    <div class="card-body">
      {#if chartSamples.some((s) => s.locked)}
        <SignalChart samples={chartSamples} {hours} />
      {:else}
        <p class="muted small">No locked samples for this frontend in this period (sampled once a minute while tuned).</p>
      {/if}
    </div>
  </section>
{/if}

<style>
  .pin {
    max-width: 120px;
  }
  .warn {
    color: var(--warning);
    margin-left: 4px;
    vertical-align: middle;
  }
  .kv {
    display: grid;
    grid-template-columns: max-content minmax(0, 1fr);
    gap: 3px var(--space-4);
    margin: 0;
    padding: var(--space-2) 0;
    font-size: 0.84rem;
  }
  .kv dt {
    color: var(--text-3);
  }
  .kv dd {
    margin: 0;
    overflow-wrap: anywhere;
  }
  .err {
    color: var(--danger);
  }
  .caps {
    color: var(--text-2);
  }
  .subs {
    margin: 0 0 var(--space-2);
  }
  .options {
    justify-content: flex-start;
  }
  .section {
    margin-top: var(--space-4);
  }
</style>
