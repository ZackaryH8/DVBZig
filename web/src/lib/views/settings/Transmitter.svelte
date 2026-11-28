<script lang="ts">
  import Icon from '../../ui/Icon.svelte';
  import TransmitterPicker from '../../setup/TransmitterPicker.svelte';
  import ScanPanel from '../../setup/ScanPanel.svelte';
  import { config, loadSites, siteByKey } from '../../stores/data.svelte';
  import { toast } from '../../stores/toasts.svelte';

  let changing = $state(false);
  $effect(() => {
    void loadSites().catch(() => undefined);
  });
  const first = $derived(siteByKey(config.settings?.transmitter_site_one_key));
  const second = $derived(siteByKey(config.settings?.transmitter_site_two_key));
</script>

<section class="card">
  <div class="card-header">
    <div><h2>Transmitter</h2><p>The transmitter your aerial points at decides which frequencies DVBZig tunes.</p></div>
    {#if !changing}<button class="btn btn-sm" onclick={() => (changing = true)}>Change</button>{/if}
  </div>
  <div class="card-body">
    {#if changing}
      <TransmitterPicker saveLabel="Save transmitter" onSaved={() => { changing = false; toast('Transmitter saved. Scan again to update your channels.', 'accent', 6000); }} />
      <div class="form-actions cancel"><button class="btn btn-ghost" onclick={() => (changing = false)}>Cancel</button></div>
    {:else if first}
      <dl class="facts">
        <dt>Main</dt><dd><strong>{first.site_name}</strong> <span class="muted">· {first.is_primary ? 'main transmitter' : `relay of ${first.group_name}`}</span></dd>
        <dt>Second</dt><dd>{#if second}<strong>{second.site_name}</strong> <span class="muted">· {second.is_primary ? 'main transmitter' : `relay of ${second.group_name}`}</span>{:else}<span class="muted">None</span>{/if}</dd>
      </dl>
    {:else if config.settings?.transmitter_site_one_key}
      <p class="muted">Loading…</p>
    {:else}
      <p class="alert warning"><Icon name="alert" />No transmitter chosen yet.</p>
    {/if}
  </div>
</section>

<section class="card">
  <div class="card-header"><div><h2>Channel scan</h2><p>Scan again after changing transmitter, after a Freeview retune, or if channels go missing.</p></div></div>
  <div class="card-body"><ScanPanel /></div>
</section>

<style>
  .cancel {
    margin-top: calc(-1 * var(--space-6));
    justify-content: flex-start;
  }
</style>
