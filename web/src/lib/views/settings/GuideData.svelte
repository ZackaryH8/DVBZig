<script lang="ts">
  import { api, type EpgRefreshMode } from '../../api';
  import Icon from '../../ui/Icon.svelte';
  import Badge from '../../ui/Badge.svelte';
  import { catalogue, config, live, refreshEpgStatus, saveSettings } from '../../stores/data.svelte';
  import { toast, toastError } from '../../stores/toasts.svelte';
  import { ago, dateTime, plural } from '../../format';

  const settings = $derived(config.settings);
  let mode = $state<EpgRefreshMode>(config.settings?.epg_refresh_mode ?? 'off');
  let time = $state(`${String(config.settings?.epg_refresh_hour ?? 3).padStart(2, '0')}:${String(config.settings?.epg_refresh_minute ?? 30).padStart(2, '0')}`);
  let interval = $state(config.settings?.epg_refresh_interval_hours ?? 12);
  let retention = $state(config.settings?.epg_retention_hours ?? 24);
  let saving = $state(false);
  let starting = $state(false);

  const status = $derived(live.epg);
  const running = $derived(status?.status === 'running');

  async function save(event: SubmitEvent) {
    event.preventDefault();
    saving = true;
    const [hour, minute] = time.split(':').map(Number);
    try {
      await saveSettings({
        epg_refresh_mode: mode,
        epg_refresh_hour: Number.isInteger(hour) ? hour : 3,
        epg_refresh_minute: Number.isInteger(minute) ? minute : 30,
        epg_refresh_interval_hours: Number(interval),
        epg_retention_hours: Number(retention),
      });
      await refreshEpgStatus();
      toast('Guide settings saved.');
    } catch (err) {
      toastError(err);
    } finally {
      saving = false;
    }
  }

  async function updateNow() {
    starting = true;
    try {
      live.epg = await api.startEpgRefresh();
    } catch (err) {
      toastError(err, 'The guide update could not start.');
    } finally {
      starting = false;
    }
  }

  async function stop() {
    try {
      live.epg = await api.cancelEpgRefresh();
    } catch (err) {
      toastError(err);
    }
  }
</script>

<section class="card">
  <div class="card-header">
    <div><h2>Programme guide</h2><p>DVBZig reads the guide from the broadcast itself — about 8 days ahead, no internet or subscription needed.</p></div>
  </div>
  <div class="card-body stack">
    {#if running && status}
      <div class="stack-sm">
        <div class="spread"><strong>Updating the guide…</strong><span class="muted small">{status.multiplexes_checked} of {status.multiplexes_total} multiplexes · {status.events_stored.toLocaleString()} programmes</span></div>
        <div class="progress"><span style="width: {status.multiplexes_total ? (status.multiplexes_checked / status.multiplexes_total) * 100 : 5}%"></span></div>
        <p class="muted small">This uses the free tuners for a few minutes. Anyone who starts watching gets one back.</p>
      </div>
      <div><button class="btn" onclick={stop}>Stop</button></div>
    {:else}
      <dl class="facts">
        <dt>Programmes stored</dt><dd>{catalogue.epgSources.reduce((total, source) => total + source.programme_count, 0).toLocaleString()}</dd>
        <dt>Last updated</dt><dd>{ago(catalogue.epgSources[0]?.last_success_at)}</dd>
        <dt>Next update</dt><dd>{status?.schedule.next_refresh_at ? dateTime(status.schedule.next_refresh_at) : 'Only when you ask'}</dd>
        {#if status?.status === 'failed' && status.error}<dt>Last attempt</dt><dd><Badge tone="danger">Failed</Badge> {status.error}</dd>{/if}
      </dl>
      <div><button class="btn" onclick={updateNow} disabled={starting}>{#if starting}<span class="spinner"></span>{:else}<Icon name="refresh" size={16} />{/if}Update guide now</button></div>
    {/if}
  </div>
</section>

<section class="card">
  <div class="card-header"><div><h2>Automatic updates</h2><p>Each update uses the free tuners for a few minutes, so pick a time when nobody is usually watching.</p></div></div>
  <form class="card-body stack-lg" onsubmit={save}>
    <div class="field">
      <span class="label" id="mode-label">Update the guide</span>
      <div class="segmented" role="group" aria-labelledby="mode-label">
        <button type="button" aria-pressed={mode === 'daily'} onclick={() => (mode = 'daily')}>Every day</button>
        <button type="button" aria-pressed={mode === 'interval'} onclick={() => (mode = 'interval')}>Every few hours</button>
        <button type="button" aria-pressed={mode === 'off'} onclick={() => (mode = 'off')}>Only when I ask</button>
      </div>
    </div>
    {#if mode === 'daily'}
      <div class="field narrow">
        <label class="label" for="refresh-time">At</label>
        <input class="input" id="refresh-time" type="time" bind:value={time} required />
        <span class="hint">In the server's local time.</span>
      </div>
    {:else if mode === 'interval'}
      <div class="field narrow">
        <label class="label" for="refresh-interval">Every</label>
        <select class="select" id="refresh-interval" bind:value={interval}>
          {#each [4, 6, 8, 12, 24, 48] as hours}<option value={hours}>{plural(hours, 'hour')}</option>{/each}
        </select>
      </div>
    {/if}
    <div class="field narrow">
      <label class="label" for="retention">Keep finished programmes for</label>
      <select class="select" id="retention" bind:value={retention}>
        {#each [[6, '6 hours'], [12, '12 hours'], [24, '1 day'], [48, '2 days'], [72, '3 days'], [168, '1 week']] as [value, label]}<option {value}>{label}</option>{/each}
        {#if settings && ![6, 12, 24, 48, 72, 168].includes(settings.epg_retention_hours)}<option value={settings.epg_retention_hours}>{plural(settings.epg_retention_hours, 'hour')}</option>{/if}
      </select>
      <span class="hint">Lets the guide show what was on earlier today.</span>
    </div>
    <div class="form-actions"><button class="btn btn-primary" disabled={saving}>Save</button></div>
  </form>
</section>

<style>
  .narrow {
    max-width: 280px;
  }
</style>
