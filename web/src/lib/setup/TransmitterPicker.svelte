<script lang="ts">
  import type { TransmitterSite } from '../api';
  import Icon from '../ui/Icon.svelte';
  import { config, loadSites, saveSettings, saveTransmitters, siteByKey } from '../stores/data.svelte';
  import { toastError } from '../stores/toasts.svelte';

  let { onSaved, saveLabel = 'Save' }: { onSaved?: () => void; saveLabel?: string } = $props();

  type Ranked = TransmitterSite & { km: number };

  let postcode = $state(config.settings?.default_postcode ?? '');
  let first = $state(config.settings?.transmitter_site_one_key ?? '');
  let second = $state(config.settings?.transmitter_site_two_key ?? '');
  let nearby = $state<Ranked[]>([]);
  let searching = $state(false);
  let lookupError = $state('');
  let browsing = $state(false);
  let filter = $state('');
  let wantSecond = $state(Boolean(config.settings?.transmitter_site_two_key));
  let saving = $state(false);
  let loadError = $state('');

  $effect(() => {
    loadSites().catch(() => (loadError = 'The transmitter list could not be loaded.'));
  });

  function distance(lat: number, lon: number, site: TransmitterSite) {
    const r = Math.PI / 180;
    const a = Math.sin(((site.latitude - lat) * r) / 2) ** 2 + Math.cos(lat * r) * Math.cos(site.latitude * r) * Math.sin(((site.longitude - lon) * r) / 2) ** 2;
    return 6371 * 2 * Math.atan2(Math.sqrt(a), Math.sqrt(1 - a));
  }

  async function lookUp(event?: SubmitEvent) {
    event?.preventDefault();
    const query = postcode.trim().replace(/\s+/g, '');
    if (!query) {
      lookupError = 'Enter a postcode.';
      return;
    }
    lookupError = '';
    searching = true;
    try {
      await loadSites();
      const response = await fetch(`https://api.postcodes.io/postcodes/${encodeURIComponent(query)}`);
      const payload = (await response.json()) as { result?: { postcode: string; latitude: number; longitude: number } };
      if (!response.ok || !payload.result) throw new Error('That postcode was not found. Check it, or choose from the full list instead.');
      const { latitude, longitude } = payload.result;
      postcode = payload.result.postcode;
      const ranked = config.sites.map((site) => ({ ...site, km: distance(latitude, longitude, site) })).sort((a, b) => a.km - b.km);
      // Most homes point at a main transmitter even when a small relay is
      // closer, so the main ones lead and are the default.
      nearby = [...ranked.filter((site) => site.is_primary).slice(0, 3), ...ranked.filter((site) => !site.is_primary).slice(0, 4)];
      if (!first && nearby[0]) first = nearby[0].key;
    } catch (err) {
      lookupError = err instanceof TypeError
        ? 'Could not reach the postcode lookup service (it needs internet access). Choose from the full list instead.'
        : err instanceof Error
          ? err.message
          : 'The lookup failed.';
      browsing = true;
    } finally {
      searching = false;
    }
  }

  const matches = $derived.by(() => {
    const query = filter.trim().toLowerCase();
    const list = query
      ? config.sites.filter((site) => site.site_name.toLowerCase().includes(query) || site.group_name.toLowerCase().includes(query))
      : config.sites.filter((site) => site.is_primary);
    return list.slice(0, 60);
  });

  const describe = (site: TransmitterSite) =>
    site.is_primary ? 'Main transmitter' : `Relay of ${site.group_name}`;

  async function save() {
    if (!first) return;
    saving = true;
    try {
      await saveTransmitters(first, wantSecond && second && second !== first ? second : null);
      if (postcode.trim() && postcode.trim().toUpperCase() !== config.settings?.default_postcode) {
        await saveSettings({ default_postcode: postcode.trim().toUpperCase() });
      }
      onSaved?.();
    } catch (err) {
      toastError(err, 'Could not save the transmitter.');
    } finally {
      saving = false;
    }
  }
</script>

{#snippet option(site: TransmitterSite, km: number | null, group: string, selected: string, onpick: (key: string) => void)}
  <label class="choice">
    <input type="radio" name={group} value={site.key} checked={selected === site.key} onchange={() => onpick(site.key)} />
    <span class="choice-body">
      <span class="choice-title">{site.site_name}</span>
      <span class="choice-detail">{describe(site)}{km !== null ? ` · ${km < 10 ? km.toFixed(1) : Math.round(km)} km away` : ''}</span>
    </span>
  </label>
{/snippet}

<div class="stack-lg">
  {#if loadError}<p class="alert danger"><Icon name="alert" />{loadError}</p>{/if}
  <form class="stack" onsubmit={lookUp}>
    <div class="field">
      <label class="label" for="postcode">Your postcode</label>
      <div class="input-group">
        <input class="input" id="postcode" bind:value={postcode} placeholder="e.g. SW1A 1AA" autocomplete="postal-code" maxlength="10" />
        <button class="btn" disabled={searching}>{#if searching}<span class="spinner"></span>{:else}<Icon name="search" size={16} />{/if}Find transmitters</button>
      </div>
      <span class="hint">Used only to list the nearest transmitters. Your browser looks it up at postcodes.io.</span>
    </div>
    {#if lookupError}<p class="alert warning"><Icon name="alert" />{lookupError}</p>{/if}
  </form>

  {#if nearby.length}
    <fieldset class="stack-sm">
      <legend class="label">Choose the transmitter your aerial points at</legend>
      <p class="hint">Most homes use the nearest main transmitter. Some areas are served by a smaller relay instead — if you're not sure, look at which way the rooftop aerials on your street point.</p>
      <p class="group-label">Main transmitters</p>
      {#each nearby.filter((site) => site.is_primary) as site (site.key)}
        {@render option(site, site.km, 'first', first, (key) => (first = key))}
      {/each}
      {#if nearby.some((site) => !site.is_primary)}
        <p class="group-label">Nearby relays</p>
        {#each nearby.filter((site) => !site.is_primary) as site (site.key)}
          {@render option(site, site.km, 'first', first, (key) => (first = key))}
        {/each}
      {/if}
    </fieldset>
  {/if}

  <div class="stack-sm">
    <button class="btn btn-ghost link" type="button" onclick={() => (browsing = !browsing)} aria-expanded={browsing}>
      <Icon name={browsing ? 'chevron-down' : 'chevron-right'} size={16} />Choose from the full list of {config.sites.length || 'UK'} transmitters
    </button>
    {#if browsing}
      <div class="stack-sm browse">
        <input class="input" bind:value={filter} placeholder="Search by transmitter or area name" aria-label="Search transmitters" />
        <div class="list">
          {#each matches as site (site.key)}
            {@render option(site, null, 'first', first, (key) => (first = key))}
          {:else}
            <p class="muted small">No transmitter matches “{filter}”.</p>
          {/each}
        </div>
        {#if !filter}<p class="hint">Showing main transmitters. Type to search relays too.</p>{/if}
      </div>
    {/if}
  </div>

  {#if first}
    <div class="selected">
      <Icon name="check-circle" />
      <span class="grow">Selected: <strong>{siteByKey(first)?.site_name ?? first}</strong> <span class="muted">· {siteByKey(first) ? describe(siteByKey(first)!) : ''}</span></span>
    </div>

    <label class="row-tight second-toggle">
      <input type="checkbox" bind:checked={wantSecond} />
      <span><strong>Also receive a second transmitter</strong> <span class="muted">(optional)</span><br /><span class="hint">If your aerial picks up a neighbouring region too, DVBZig can receive both and you choose which region's BBC and ITV each channel number shows.</span></span>
    </label>
    {#if wantSecond}
      <div class="field">
        <label class="label" for="second-site">Second transmitter</label>
        <select class="select" id="second-site" bind:value={second}>
          <option value="">Choose…</option>
          {#each (nearby.length ? nearby : config.sites.filter((site) => site.is_primary)) as site (site.key)}
            {#if site.key !== first}<option value={site.key}>{site.site_name} — {describe(site)}</option>{/if}
          {/each}
        </select>
      </div>
    {/if}
  {/if}

  <div class="form-actions">
    <button class="btn btn-primary btn-lg" type="button" disabled={!first || saving || (wantSecond && !second)} onclick={save}>
      {#if saving}<span class="spinner"></span>{/if}{saveLabel}
    </button>
  </div>
</div>

<style>
  .group-label {
    margin-top: var(--space-2);
    font-size: 0.78rem;
    font-weight: 600;
    letter-spacing: 0.05em;
    text-transform: uppercase;
    color: var(--text-3);
  }
  fieldset {
    border: 0;
    padding: 0;
    margin: 0;
  }
  .link {
    align-self: flex-start;
    padding-left: 0;
    color: var(--accent-text);
  }
  .list {
    display: flex;
    flex-direction: column;
    gap: var(--space-2);
    max-height: 320px;
    overflow-y: auto;
    padding-right: 4px;
  }
  .selected {
    display: flex;
    align-items: center;
    gap: var(--space-2);
    padding: var(--space-3) var(--space-4);
    border-radius: var(--radius);
    background: var(--success-soft);
    color: var(--text);
  }
  .selected :global(.icon) {
    color: var(--success);
  }
  .second-toggle {
    align-items: flex-start;
    cursor: pointer;
  }
  .second-toggle input {
    margin-top: 4px;
    accent-color: var(--accent);
  }
</style>
