<script lang="ts">
  import { api, type Adapter, type OperationalFrontend, type SignalHistorySample, type TunerMode } from '../api';
  import Icon from '../ui/Icon.svelte';
  import Badge from '../ui/Badge.svelte';
  import Dialog from '../ui/Dialog.svelte';
  import EmptyState from '../ui/EmptyState.svelte';
  import PageHeader from '../ui/PageHeader.svelte';
  import SignalMeter from '../ui/SignalMeter.svelte';
  import SignalChart from '../ui/SignalChart.svelte';
  import { catalogue, live, refreshOperations } from '../stores/data.svelte';
  import { isAdmin } from '../stores/session.svelte';
  import { confirmAction, toast, toastError } from '../stores/toasts.svelte';
  import { ago, cnrText, mhz, plural, tunerState, usedElsewhere } from '../format';

  let adapters = $state<Adapter[]>([]);
  let history = $state<SignalHistorySample[]>([]);
  let hours = $state(24);
  let chartTuner = $state('');

  $effect(() => {
    const load = () => api.adapters().then((result) => (adapters = result.adapters)).catch(() => undefined);
    void load();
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
  const key = (frontend: { adapter_index: number; frontend_index: number }) => `${frontend.adapter_index}:${frontend.frontend_index}`;
  $effect(() => {
    if (!chartTuner && frontends[0]) chartTuner = key(frontends[0]);
  });

  const hardware = (frontend: OperationalFrontend) =>
    adapters.find((adapter) => adapter.index === frontend.adapter_index)?.frontends.find((item) => item.index === frontend.frontend_index);
  const adapterOf = (frontend: OperationalFrontend) => adapters.find((adapter) => adapter.index === frontend.adapter_index);
  const signalFor = (frontend: OperationalFrontend) =>
    live.metrics?.tuners.signals.find((item) => item.adapter_index === frontend.adapter_index && item.frontend_index === frontend.frontend_index) ?? null;
  const chartSamples = $derived(history.filter((sample) => `${sample.adapter_index}:${sample.frontend_index}` === chartTuner));

  function productName(frontend: OperationalFrontend) {
    const item = hardware(frontend);
    if (!item) return '';
    const usb = [item.usb.manufacturer, item.usb.product].filter(Boolean).join(' ');
    return usb || item.name;
  }

  // ---- technical details dialog ------------------------------------

  let detailsKey = $state('');
  let detailsOpen = $state(false);
  const detailsFrontend = $derived(frontends.find((item) => key(item) === detailsKey) ?? null);
  const detailsInfo = $derived(detailsFrontend ? hardware(detailsFrontend) : undefined);
  const detailsSignal = $derived(detailsFrontend ? signalFor(detailsFrontend) : null);

  function openDetails(frontend: OperationalFrontend) {
    detailsKey = key(frontend);
    detailsOpen = true;
  }

  // ---- how a tuner may be used --------------------------------------

  const modes: { value: TunerMode; title: string; detail: string }[] = [
    { value: 'shared', title: 'Shared', detail: 'DVBZig uses it when needed. While it is idle, other programs on the server can use it.' },
    { value: 'reserved', title: 'Reserved', detail: "Discourages other programs: DVBZig holds the tuner's stream output while it sleeps, so most can't stream from it. Another program can still open the tuner and block it, so the sure way is not to give other programs access to /dev/dvb." },
    { value: 'disabled', title: 'Disabled', detail: "DVBZig never opens it and doesn't offer it to Plex. Anyone watching can finish first. A multiplex it was kept ready on is remembered." },
  ];
  let modeFor = $state<OperationalFrontend | null>(null);
  let modeOpen = $state(false);
  let modeChoice = $state<TunerMode>('shared');
  let modeSaving = $state(false);

  function openMode(frontend: OperationalFrontend) {
    modeFor = frontend;
    modeChoice = frontend.mode;
    modeOpen = true;
  }

  async function saveMode() {
    if (!modeFor) return;
    modeSaving = true;
    try {
      await api.setTunerMode(modeFor.adapter_index, modeFor.frontend_index, modeChoice);
      await refreshOperations();
      modeOpen = false;
      const name = `Tuner ${modeFor.adapter_index + 1}`;
      const busy = modeChoice === 'disabled' && modeFor.client_count > 0;
      toast(busy ? `${name} will be disabled once its viewers stop. You can end their streams from Home.` : `${name} is now ${modeChoice}.`);
    } catch (err) {
      toastError(err, 'The tuner could not be changed.');
    } finally {
      modeSaving = false;
    }
  }

  // ---- linger -------------------------------------------------------

  const lingerOptions = [[0, 'Not at all'], [30, '30 seconds'], [120, '2 minutes'], [600, '10 minutes'], [1800, '30 minutes'], [3600, '1 hour']] as const;
  const linger = $derived(live.operations?.hdhomerun.linger_seconds ?? null);

  async function saveLinger(seconds: number) {
    try {
      await api.setTunerLinger(seconds);
      toast('Saved.');
    } catch (err) {
      toastError(err);
    }
    await refreshOperations();
  }

  // ---- keep ready (warm pin) ----------------------------------------

  let pinFor = $state<OperationalFrontend | null>(null);
  let pinOpen = $state(false);
  let pinMux = $state('');
  let pinning = $state(false);
  const pinnedMuxes = $derived(new Set(frontends.filter((item) => item.desired_warm_pin && item.mux).map((item) => item.mux!.id)));

  function openPin(frontend: OperationalFrontend) {
    pinFor = frontend;
    pinMux = catalogue.multiplexes.find((mux) => !pinnedMuxes.has(mux.id))?.id ?? '';
    pinOpen = true;
  }

  async function savePin() {
    if (!pinFor || !pinMux) return;
    pinning = true;
    try {
      await api.setWarmPin(pinFor.adapter_index, pinFor.frontend_index, pinMux);
      await refreshOperations();
      pinOpen = false;
      toast(`Tuner ${pinFor.adapter_index + 1} will stay ready on that multiplex.`);
    } catch (err) {
      toastError(err, 'The tuner could not be kept ready.');
    } finally {
      pinning = false;
    }
  }

  async function stopPin(frontend: OperationalFrontend) {
    const ok = await confirmAction({
      title: `Stop keeping Tuner ${frontend.adapter_index + 1} ready?`,
      body: 'Anyone watching keeps watching. The tuner becomes free for other channels once they stop.',
      confirmLabel: 'Stop keeping ready',
    });
    if (!ok) return;
    try {
      await api.clearWarmPin(frontend.adapter_index, frontend.frontend_index);
      await refreshOperations();
      toast(`Tuner ${frontend.adapter_index + 1} is back in the shared pool.`);
    } catch (err) {
      toastError(err);
    }
  }
</script>

<PageHeader title="Tuners" description="Your TV tuners and what each one is doing. A tuner receives one multiplex — a bundle of channels — at a time, so any number of people can watch channels from the same multiplex on one tuner." />

{#if frontends.length === 0}
  <section class="card">
    <EmptyState icon="tuner" title={live.operations ? 'No tuners found' : 'Loading…'} description={live.operations ? 'Plug in a DVB-T or DVB-T2 USB tuner. DVBZig notices it within a second. In Docker, /dev/dvb must be passed to the container.' : ''} />
  </section>
{:else}
  <div class="tuner-grid">
    {#each frontends as frontend (key(frontend))}
      {@const state = frontend.in_use_elsewhere ? usedElsewhere : tunerState(frontend.state)}
      {@const signal = signalFor(frontend)}
      {@const info = hardware(frontend)}
      {@const watched = frontend.mux?.services.filter((service) => service.active_clients > 0) ?? []}
      <article class="card tuner">
        <div class="card-header">
          <div>
            <h2>Tuner {frontend.adapter_index + 1}{frontend.frontend_index ? ` · input ${frontend.frontend_index + 1}` : ''}</h2>
            <p>{productName(frontend) || 'DVB tuner'}</p>
          </div>
          <Badge tone={state.tone} dot>{state.label}</Badge>
        </div>
        <div class="card-body stack">
          <p class="secondary">{state.description}</p>
          {#if frontend.error && (frontend.state === 'failed' || frontend.state === 'recovering')}
            <p class="alert danger small"><Icon name="alert" />{frontend.error}</p>
          {/if}
          <dl class="facts">
            <dt>Receiving</dt>
            <dd>{#if frontend.mux}{frontend.mux.name || 'Multiplex'} <span class="muted">· {mhz(frontend.mux.frequency_hz)} · {frontend.mux.delivery_system}</span>{:else}<span class="muted">Nothing</span>{/if}</dd>
            <dt>Watching</dt>
            <dd>{#if watched.length}{watched.map((service) => `${service.name}${service.active_clients > 1 ? ` (${service.active_clients})` : ''}`).join(', ')}{:else}<span class="muted">Nobody</span>{/if}</dd>
          </dl>
          <div class="signal">
            <span class="muted small">Signal</span>
            {#if !signal?.locked}<span class="muted small">{frontend.state === 'idle' ? 'Measured while the tuner is in use' : 'No signal lock'}</span>{:else}<SignalMeter {signal} />{/if}
          </div>

          {#if frontend.mode === 'disabled' && frontend.state !== 'disabled'}
            <p class="muted small">Being disabled: it stops when its current use ends.</p>
          {:else if frontend.mode === 'reserved'}
            <p class="muted small">{frontend.hold === 'blocked' ? 'Reserved, but another program has its stream output. DVBZig keeps trying.' : 'Reserved: most other programs cannot stream from it.'}</p>
          {/if}
          {#if frontend.desired_warm_pin && frontend.mode === 'disabled'}
            <p class="muted small">Will be kept ready on {frontend.mux?.name ?? 'a multiplex'} again when enabled.</p>
          {:else if frontend.desired_warm_pin}
            <div class="ready">
              <Icon name="bolt" size={16} />
              <span class="grow small">Kept ready on <strong>{frontend.mux?.name ?? 'a multiplex'}</strong>: its channels start instantly, but this tuner stays on and can't be used for others.</span>
              {#if isAdmin()}<button class="btn btn-sm" onclick={() => stopPin(frontend)}>Stop</button>{/if}
            </div>
          {/if}

        </div>
        <div class="card-footer">
          <button class="btn btn-sm btn-ghost" onclick={() => openDetails(frontend)} disabled={!info}><Icon name="info" size={15} />Details</button>
          <span class="grow"></span>
          {#if isAdmin() && frontend.present}<button class="btn btn-sm btn-ghost" onclick={() => openMode(frontend)}>Usage…</button>{/if}
          {#if isAdmin() && !frontend.desired_warm_pin && frontend.present && frontend.mode !== 'disabled'}
            <button class="btn btn-sm" onclick={() => openPin(frontend)} disabled={!catalogue.multiplexes.length}><Icon name="bolt" size={15} />Keep ready…</button>
          {/if}
        </div>
      </article>
    {/each}
  </div>
{/if}

{#if isAdmin() && linger !== null}
  <section class="card section">
    <div class="card-header">
      <div>
        <h2>After the last viewer leaves</h2>
        <p>How long a tuner stays on its multiplex, so going back to it is instant. It stays powered and closed to other programs meanwhile, but DVBZig takes it back at once for another channel, a scan or a guide update.</p>
      </div>
      <select class="select linger" aria-label="Stay tuned for" value={linger} onchange={(event) => saveLinger(Number(event.currentTarget.value))}>
        {#if !lingerOptions.some(([seconds]) => seconds === linger)}<option value={linger}>{linger} seconds</option>{/if}
        {#each lingerOptions as [seconds, label] (seconds)}<option value={seconds}>{label}</option>{/each}
      </select>
    </div>
  </section>
{/if}

<section class="card section">
  <div class="card-header">
    <div>
      <h2>Signal history</h2>
      <p>Recorded every minute. A falling or patchy line points to an aerial, cable or weather problem.</p>
    </div>
    <div class="row">
      {#if frontends.length > 1}
        <div class="segmented" role="group" aria-label="Tuner">
          {#each frontends as frontend (key(frontend))}
            <button aria-pressed={chartTuner === key(frontend)} onclick={() => (chartTuner = key(frontend))}>Tuner {frontend.adapter_index + 1}</button>
          {/each}
        </div>
      {/if}
      <div class="segmented" role="group" aria-label="Time range">
        {#each [[6, '6 h'], [24, '24 h'], [168, '7 days']] as [value, label]}
          <button aria-pressed={hours === value} onclick={() => (hours = value as number)}>{label}</button>
        {/each}
      </div>
    </div>
  </div>
  <div class="card-body">
    {#if chartSamples.some((sample) => sample.locked)}
      <SignalChart samples={chartSamples} {hours} />
    {:else}
      <p class="muted">No signal readings for this tuner in this period yet. Readings are taken while it is tuned.</p>
    {/if}
  </div>
</section>

<section class="card section">
  <div class="card-header">
    <div>
      <h2>Multiplexes</h2>
      <p>The frequencies your transmitter broadcasts on, each carrying several channels.</p>
    </div>
  </div>
  {#if catalogue.multiplexes.length === 0}
    <EmptyState icon="signal" title="None received yet" description="Scan for channels to find them." />
  {:else}
    <div class="table-wrap">
      <table class="table">
        <thead><tr><th>Name</th><th>Frequency</th><th>Standard</th><th class="num">Channels</th><th>Now</th><th>Last seen</th></tr></thead>
        <tbody>
          {#each catalogue.multiplexes as mux (mux.id)}
            {@const tuner = frontends.find((item) => item.mux?.id === mux.id)}
            <tr>
              <td><strong>{mux.name || 'Unnamed'}</strong></td>
              <td class="tabular">{mhz(mux.frequency_hz)}</td>
              <td>{mux.delivery_system}{mux.delivery_system === 'DVB-T2' ? ' (HD)' : ''}</td>
              <td class="num">{mux.channel_count}</td>
              <td>{#if tuner}<Badge tone={tunerState(tuner.state).tone}>Tuner {tuner.adapter_index + 1} · {tunerState(tuner.state).label}</Badge>{:else}<span class="muted">—</span>{/if}</td>
              <td class="muted small">{ago(mux.last_seen_at)}</td>
            </tr>
          {/each}
        </tbody>
      </table>
    </div>
  {/if}
</section>

<Dialog bind:open={detailsOpen} title={`Tuner ${(detailsFrontend?.adapter_index ?? 0) + 1} details`} description={detailsFrontend ? productName(detailsFrontend) : ''}>
  {#if detailsFrontend && detailsInfo}
    {@const f = detailsFrontend}
    {@const info = detailsInfo}
    {@const signal = detailsSignal}
    {@const nodes = adapterOf(f)?.nodes}
    <div class="details">
      <section>
        <h3>Hardware</h3>
        <dl>
          <dt>Driver</dt><dd>{info.name} <span class="muted">({info.legacy_type})</span></dd>
          <dt>Device</dt><dd class="mono">/dev/dvb/adapter{f.adapter_index}/frontend{f.frontend_index}</dd>
          {#if info.usb.vendor_id}<dt>USB</dt><dd><span class="mono">{info.usb.vendor_id}:{info.usb.product_id}</span>{#if info.usb.speed_mbps}<span class="muted">{` · ${info.usb.speed_mbps} Mbit/s`}</span>{/if}</dd>{/if}
          {#if info.usb.serial}<dt>Serial number</dt><dd class="mono">{info.usb.serial}</dd>{/if}
          <dt>Standards</dt><dd>{info.delivery_systems.join(', ') || '—'}</dd>
          <dt>Frequency range</dt><dd class="tabular">{mhz(info.frequency_min_hz)} – {mhz(info.frequency_max_hz)}</dd>
          <dt>Linux DVB API</dt><dd class="tabular">{info.dvb_api_version.major}.{info.dvb_api_version.minor}</dd>
          <dt>Device nodes</dt><dd>{[nodes?.demux && 'demux', nodes?.dvr && 'dvr'].filter(Boolean).join(', ') || '—'}</dd>
        </dl>
      </section>
      <section>
        <h3>Signal readings</h3>
        {#if signal?.locked}
          <dl>
            <dt>Strength</dt><dd class="tabular">{signal.strength_percent !== null ? `${signal.strength_percent}%` : '—'}</dd>
            <dt>Signal-to-noise</dt><dd class="tabular">{cnrText(signal)}</dd>
            <dt>Bit error rate</dt><dd class="tabular">{signal.bit_error_rate_ppb !== null ? `${signal.bit_error_rate_ppb} ppb` : '—'}</dd>
            {#if signal.uncorrected_blocks !== null && signal.uncorrected_blocks !== undefined}
              <dt>Uncorrectable blocks</dt><dd><span class="tabular">{signal.uncorrected_blocks.toLocaleString()}</span><span class="hint">A steadily rising count means picture break-up.</span></dd>
            {/if}
          </dl>
        {:else}
          <p class="muted small">Readings are taken while the tuner is locked to a multiplex.</p>
        {/if}
      </section>
      <section>
        <h3>Driver capabilities</h3>
        <p class="caps">{info.capabilities.features.join(' · ') || '—'}</p>
      </section>
    </div>
  {/if}
  {#snippet footer()}
    <button class="btn" onclick={() => (detailsOpen = false)}>Close</button>
  {/snippet}
</Dialog>

<Dialog bind:open={modeOpen} title={`How Tuner ${(modeFor?.adapter_index ?? 0) + 1} is used`} description="Saved for this device, so it still applies if it moves to another port or Linux renumbers it.">
  <div class="stack-sm">
    {#each modes as mode (mode.value)}
      <label class="choice">
        <input type="radio" name="tuner-mode" value={mode.value} bind:group={modeChoice} />
        <span class="choice-body">
          <span class="choice-title">{mode.title}</span>
          <span class="choice-detail">{mode.detail}</span>
        </span>
      </label>
    {/each}
  </div>
  {#snippet footer()}
    <button class="btn" onclick={() => (modeOpen = false)}>Cancel</button>
    <button class="btn btn-primary" disabled={modeSaving || modeChoice === modeFor?.mode} onclick={saveMode}>{#if modeSaving}<span class="spinner"></span>{/if}Save</button>
  {/snippet}
</Dialog>

<Dialog bind:open={pinOpen} title={`Keep Tuner ${(pinFor?.adapter_index ?? 0) + 1} ready`} description="Keeps this tuner on one multiplex all the time, so every channel on it starts instantly. Useful for the channels you watch most. While it's kept ready, this tuner can't be used for channels on other multiplexes.">
  <div class="stack-sm">
    {#each catalogue.multiplexes as mux (mux.id)}
      <label class="choice">
        <input type="radio" name="pin-mux" value={mux.id} bind:group={pinMux} disabled={pinnedMuxes.has(mux.id)} />
        <span class="choice-body">
          <span class="choice-title">{mux.name || mhz(mux.frequency_hz)}</span>
          <span class="choice-detail">{plural(mux.channel_count, 'channel')} · {mux.delivery_system}{pinnedMuxes.has(mux.id) ? ' · already kept ready on another tuner' : ''}</span>
          <span class="choice-detail">{catalogue.channels.filter((channel) => channel.multiplex_id === mux.id && channel.logical_channel_number !== null).slice(0, 6).map((channel) => channel.name).join(', ')}</span>
        </span>
      </label>
    {/each}
  </div>
  {#snippet footer()}
    <button class="btn" onclick={() => (pinOpen = false)}>Cancel</button>
    <button class="btn btn-primary" disabled={!pinMux || pinning} onclick={savePin}>{#if pinning}<span class="spinner"></span>{/if}Keep ready</button>
  {/snippet}
</Dialog>

<style>
  .tuner-grid {
    display: grid;
    grid-template-columns: repeat(auto-fill, minmax(360px, 1fr));
    gap: var(--space-4);
    align-items: stretch;
  }
  /* Every tuner card is the same height whatever it holds; the footer sits at the bottom. */
  .tuner {
    display: flex;
    flex-direction: column;
  }
  .tuner > .card-body {
    flex: 1;
  }
  @media (max-width: 460px) {
    .tuner-grid {
      grid-template-columns: 1fr;
    }
  }
  .signal {
    display: flex;
    flex-direction: column;
    gap: 4px;
    padding: var(--space-3);
    border-radius: var(--radius);
    background: var(--surface-2);
  }
  .ready {
    display: flex;
    align-items: center;
    gap: var(--space-2);
    padding: var(--space-2) var(--space-3);
    border-radius: var(--radius);
    background: var(--accent-soft);
  }
  .ready > :global(.icon) {
    color: var(--accent-text);
  }
  .details {
    display: flex;
    flex-direction: column;
    gap: var(--space-5);
  }
  .details h3 {
    margin-bottom: var(--space-2);
    font-size: 0.75rem;
    font-weight: 650;
    letter-spacing: 0.05em;
    text-transform: uppercase;
    color: var(--text-3);
  }
  .details dl {
    display: grid;
    grid-template-columns: 170px minmax(0, 1fr);
    margin: 0;
    font-size: 0.9rem;
  }
  .details dt,
  .details dd {
    margin: 0;
    padding: 7px 0;
    border-bottom: 1px solid var(--border);
  }
  .details dt {
    color: var(--text-3);
  }
  .details dd {
    min-width: 0;
    overflow-wrap: anywhere;
  }
  .details dt:last-of-type,
  .details dd:last-of-type {
    border-bottom: 0;
  }
  .hint {
    display: block;
    margin-top: 2px;
    color: var(--text-3);
    font-size: 0.8rem;
  }
  .caps {
    color: var(--text-2);
    font-size: 0.88rem;
    line-height: 1.6;
  }
  @media (max-width: 520px) {
    .details dl {
      grid-template-columns: 1fr;
    }
    .details dt {
      padding-bottom: 0;
      border-bottom: 0;
    }
  }
  .linger {
    width: auto;
    flex: none;
  }
  .section {
    margin-top: var(--space-5);
  }
</style>
