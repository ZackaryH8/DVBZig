<script lang="ts">
  import type { TransmitterSite } from '../../api';
  import Icon from '../../ui/Icon.svelte';
  import TransmitterPicker from '../../setup/TransmitterPicker.svelte';
  import ScanPanel from '../../setup/ScanPanel.svelte';
  import { config, loadSites, saveTransmitters } from '../../stores/data.svelte';
  import { isAdmin } from '../../stores/session.svelte';
  import { toastError } from '../../stores/toasts.svelte';

  let lookup = $state(false);
  let saving = $state(false);
  let changed = $state(false);

  $effect(() => {
    void loadSites().catch(() => undefined);
  });

  /// Sites grouped under their main transmitter, main first.
  const groups = $derived.by(() => {
    const map = new Map<string, TransmitterSite[]>();
    for (const site of config.sites) {
      const list = map.get(site.group_name) ?? [];
      list.push(site);
      map.set(site.group_name, list);
    }
    return [...map.entries()]
      .sort(([a], [b]) => a.localeCompare(b))
      .map(([name, sites]) => ({ name, sites: sites.sort((a, b) => Number(b.is_primary) - Number(a.is_primary) || a.site_name.localeCompare(b.site_name)) }));
  });

  const first = $derived(config.settings?.transmitter_site_one_key ?? '');
  const second = $derived(config.settings?.transmitter_site_two_key ?? '');

  async function save(nextFirst: string, nextSecond: string) {
    saving = true;
    try {
      await saveTransmitters(nextFirst || null, nextSecond && nextSecond !== nextFirst ? nextSecond : null);
      changed = true;
    } catch (err) {
      toastError(err, 'Scan plan not saved.');
    } finally {
      saving = false;
    }
  }
</script>

<section class="card">
  <div class="card-header">
    <div>
      <h2>Scan plan</h2>
      <p>Frequencies scanned come from these transmitters. Regional variants from the second site keep their own entries; LCN clashes resolve to the first site unless you pick otherwise in Channels.</p>
    </div>
  </div>
  <div class="card-body">
    <div class="plan">
      <label for="site-one">Primary</label>
      <select id="site-one" class="select-sm" value={first} disabled={!isAdmin() || saving || !config.sitesLoaded} onchange={(e) => save(e.currentTarget.value, second)}>
        <option value="">—</option>
        {#each groups as group (group.name)}
          <optgroup label={group.name}>
            {#each group.sites as site (site.key)}<option value={site.key}>{site.site_name}{site.is_primary ? '' : ' (relay)'}</option>{/each}
          </optgroup>
        {/each}
      </select>
      <label for="site-two">Secondary</label>
      <select id="site-two" class="select-sm" value={second} disabled={!isAdmin() || saving || !first || !config.sitesLoaded} onchange={(e) => save(first, e.currentTarget.value)}>
        <option value="">None</option>
        {#each groups as group (group.name)}
          <optgroup label={group.name}>
            {#each group.sites as site (site.key)}<option value={site.key} disabled={site.key === first}>{site.site_name}{site.is_primary ? '' : ' (relay)'}</option>{/each}
          </optgroup>
        {/each}
      </select>
      {#if isAdmin()}<span></span><button class="btn btn-sm btn-ghost lookup" onclick={() => (lookup = !lookup)}><Icon name="map" size={15} />{lookup ? 'Hide postcode lookup' : 'Find by postcode…'}</button>{/if}
    </div>
    {#if changed}<p class="alert info small"><Icon name="info" />Plan saved. Rescan to pick up the new frequencies.</p>{/if}
    {#if lookup}
      <div class="picker">
        <TransmitterPicker saveLabel="Use these transmitters" onSaved={() => { lookup = false; changed = true; }} />
      </div>
    {/if}
  </div>
</section>

<section class="card section">
  <div class="card-header"><div><h2>Scan</h2></div></div>
  <div class="card-body"><ScanPanel /></div>
</section>

<style>
  .plan {
    display: grid;
    grid-template-columns: max-content minmax(0, 360px);
    gap: var(--space-2) var(--space-3);
    align-items: center;
    font-size: 0.9rem;
  }
  .plan label {
    color: var(--text-2);
  }
  .lookup {
    justify-self: start;
  }
  .picker {
    margin-top: var(--space-4);
    padding-top: var(--space-4);
    border-top: 1px solid var(--border);
  }
  .alert {
    margin-top: var(--space-3);
  }
  .section {
    margin-top: var(--space-4);
  }
</style>
