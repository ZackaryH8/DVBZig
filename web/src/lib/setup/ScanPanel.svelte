<script lang="ts">
  import { api } from '../api';
  import Icon from '../ui/Icon.svelte';
  import { catalogue, config, live, refreshOperations, siteByKey } from '../stores/data.svelte';
  import { isAdmin } from '../stores/session.svelte';
  import { toastError } from '../stores/toasts.svelte';
  import { plural } from '../format';

  let { onFinished }: { onFinished?: () => void } = $props();

  const scan = $derived(live.operations?.scan ?? null);
  const running = $derived(scan?.status === 'running');
  const capacity = $derived(live.operations?.capacity ?? null);
  const hasTransmitter = $derived(Boolean(config.settings?.transmitter_site_one_key));
  let starting = $state(false);
  let startedHere = $state(false);

  const percent = $derived.by(() => {
    if (!scan) return 0;
    // The frequency pass is quick; the channel pass is most of the work.
    if (scan.phase === 'services' && scan.services_total) return 35 + Math.round((scan.services_checked / scan.services_total) * 65);
    if (scan.frequencies_total) return Math.round((scan.frequencies_checked / scan.frequencies_total) * 35);
    return 3;
  });

  $effect(() => {
    if (startedHere && scan?.status === 'complete') {
      startedHere = false;
      onFinished?.();
    }
  });

  async function start() {
    starting = true;
    try {
      await api.startScan(config.settings?.default_postcode ?? '');
      startedHere = true;
      await refreshOperations();
    } catch (err) {
      toastError(err, 'The scan could not start.');
    } finally {
      starting = false;
    }
  }

  async function cancel() {
    try {
      await api.cancelScan();
      await refreshOperations();
    } catch (err) {
      toastError(err);
    }
  }

  const sites = $derived([siteByKey(config.settings?.transmitter_site_one_key), siteByKey(config.settings?.transmitter_site_two_key)].filter(Boolean).map((site) => site!.site_name).join(' and '));
</script>

<div class="stack">
  {#if running && scan}
    <div class="stack-sm" aria-live="polite">
      <div class="spread">
        <strong>{scan.phase === 'services' ? 'Reading the channel list' : 'Checking frequencies'}</strong>
        <span class="muted small tabular">{percent}%</span>
      </div>
      <div class="progress"><span style="width: {percent}%"></span></div>
      <p class="muted small">
        {#if scan.phase === 'services'}
          Multiplex {Math.min(scan.services_checked + 1, scan.services_total)} of {scan.services_total}{scan.current_frequency_hz ? ` · ${Math.round(scan.current_frequency_hz / 1_000_000)} MHz` : ''}. Each one can take up to 15 seconds.
        {:else}
          {scan.frequencies_checked} of {scan.frequencies_total} frequencies checked · {plural(scan.locked_multiplexes, 'signal')} found so far
        {/if}
      </p>
    </div>
    {#if isAdmin()}<div><button class="btn" onclick={cancel}>Stop scan</button></div>{/if}
  {:else}
    {#if scan?.status === 'complete'}
      <div class="alert success">
        <Icon name="check-circle" />
        <div>
          <div class="alert-title">Found {plural(scan.services_found, 'channel')} on {plural(scan.locked_multiplexes, 'multiplex', 'multiplexes')}</div>
          <div class="small">{catalogue.lineup.length} TV channels are ready for Plex and other apps.</div>
        </div>
      </div>
      {#if scan.services_without_lcn > 0 || scan.incomplete_multiplexes > 0}
        <div class="alert warning">
          <Icon name="alert" />
          <div class="small">
            {#if scan.incomplete_multiplexes > 0}{plural(scan.incomplete_multiplexes, 'frequency', 'frequencies')} had a weak signal and did not send a complete channel list. {/if}
            {#if scan.services_without_lcn > 0}{plural(scan.services_without_lcn, 'channel')} arrived without a channel number, so {scan.services_without_lcn === 1 ? 'it is' : 'they are'} not offered to Plex yet. {/if}
            Scanning again often fills the gaps; channel numbers already found are kept.
          </div>
        </div>
      {/if}
      {#if scan.services_newly_stale > 0}
        <p class="alert info"><Icon name="info" /><span class="small">{plural(scan.services_newly_stale, 'channel')} {scan.services_newly_stale === 1 ? 'is' : 'are'} no longer broadcast and {scan.services_newly_stale === 1 ? 'has' : 'have'} been removed from the lineup.</span></p>
      {/if}
    {:else if scan?.status === 'failed'}
      <p class="alert danger"><Icon name="alert" /><span><strong>The scan failed.</strong> {scan.error}</span></p>
    {:else if scan?.status === 'cancelled'}
      <p class="alert info"><Icon name="info" />The scan was stopped. Channels found before it stopped were not saved.</p>
    {/if}

    {#if !hasTransmitter}
      <p class="muted">Choose your transmitter first.</p>
    {:else}
      <p class="secondary">
        DVBZig tunes to each frequency used by <strong>{sites || 'your transmitter'}</strong>, then reads the list of channels from each one. It takes a minute or two.
      </p>
      {#if capacity && !capacity.scan_available}
        <p class="alert warning"><Icon name="alert" />{capacity.scan_blocked_reason ?? 'No tuner is free to scan right now.'}</p>
      {/if}
      {#if isAdmin()}
        <div>
          <button class="btn {scan?.status === 'complete' ? '' : 'btn-primary'} btn-lg" onclick={start} disabled={starting || (capacity !== null && !capacity.scan_available)}>
            {#if starting}<span class="spinner"></span>{:else}<Icon name="search" size={16} />{/if}{scan?.status === 'complete' || catalogue.channels.length ? 'Scan again' : 'Start scan'}
          </button>
        </div>
      {/if}
    {/if}
  {/if}
</div>
