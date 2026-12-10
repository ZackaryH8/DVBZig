<script lang="ts">
  import { api, type KnownChannel } from '../api';
  import Icon from '../ui/Icon.svelte';
  import Badge from '../ui/Badge.svelte';
  import Dialog from '../ui/Dialog.svelte';
  import { catalogue, refreshCatalogue } from '../stores/data.svelte';
  import { toastError } from '../stores/toasts.svelte';
  import { isHd, isRadio, isTelevision } from '../format';
  import { logoSrc, logos } from '../stores/logos.svelte';

  let { open = $bindable(false), channelId }: { open?: boolean; channelId: string } = $props();

  let editName = $state('');
  let editFallbacks = $state<string[]>([]);
  let addChoice = $state('');
  let saving = $state(false);

  const byId = $derived(new Map(catalogue.channels.map((c) => [c.id, c])));
  const editing = $derived(byId.get(channelId));

  // Load the form each time the dialog opens on a channel.
  let loadedFor = '';
  $effect(() => {
    if (!open) {
      loadedFor = '';
      return;
    }
    const channel = editing;
    if (!channel || loadedFor === channel.id) return;
    loadedFor = channel.id;
    editName = channel.has_display_name ? channel.name : '';
    editFallbacks = [...channel.alternates];
    addChoice = '';
  });

  const normalise = (value: string) => value.normalize('NFKD').replace(/[̀-ͯ]/g, '').toLowerCase();
  const siteOf = (c: KnownChannel) => c.transmitter_site || c.multiplex_name || 'unknown transmitter';
  const stem = (name: string) => normalise(name).replace(/\s*hd$/, '').replace(/[^a-z0-9]/g, '');

  /// The SD or HD version of a channel, matched by name.
  const counterpart = $derived.by(() => {
    if (!editing) return null;
    const wantHd = !isHd(editing.service_type);
    return (
      catalogue.channels.find(
        (c) =>
          c.id !== editing.id &&
          !c.is_stale &&
          isHd(c.service_type) === wantHd &&
          isTelevision(c.service_type) &&
          stem(c.broadcast_name) === stem(editing.broadcast_name) &&
          !editFallbacks.includes(c.id),
      ) ?? null
    );
  });

  const fallbackOptions = $derived(
    editing
      ? catalogue.channels
          .filter((c) => c.id !== editing.id && !c.is_stale && (isTelevision(c.service_type) || isRadio(c.service_type)))
          .filter((c) => !editFallbacks.includes(c.id) && !editing.copies.includes(c.id))
          .slice()
          .sort((a, b) => (a.logical_channel_number ?? 99999) - (b.logical_channel_number ?? 99999) || a.name.localeCompare(b.name))
      : [],
  );

  function moveFallback(index: number, by: number) {
    const next = [...editFallbacks];
    const [item] = next.splice(index, 1);
    next.splice(index + by, 0, item);
    editFallbacks = next;
  }

  async function save() {
    const channel = editing;
    if (!channel) return;
    saving = true;
    try {
      const name = editName.trim();
      if (name && name !== channel.broadcast_name) {
        if (name !== channel.name || !channel.has_display_name) await api.renameChannel(channel.id, name);
      } else if (channel.has_display_name) {
        await api.resetChannelName(channel.id);
      }
      if (editFallbacks.join('\n') !== channel.alternates.join('\n')) await api.setChannelAlternates(channel.id, editFallbacks);
      await refreshCatalogue();
      open = false;
    } catch (err) {
      toastError(err);
    } finally {
      saving = false;
    }
  }

  async function uploadLogo(event: Event) {
    const input = event.currentTarget as HTMLInputElement;
    const file = input.files?.[0];
    input.value = '';
    if (!file || !editing) return;
    try {
      await api.uploadChannelLogo(editing.id, file);
      logos.version = Date.now();
      await refreshCatalogue();
    } catch (err) {
      toastError(err);
    }
  }

  async function removeLogo() {
    if (!editing) return;
    try {
      await api.removeChannelLogo(editing.id);
      logos.version = Date.now();
      await refreshCatalogue();
    } catch (err) {
      toastError(err);
    }
  }
</script>

<Dialog bind:open size="lg" title={editing ? `${editing.broadcast_name}` : 'Channel'} description={editing ? `${editing.id} · ${editing.multiplex_name || ''} · ${siteOf(editing)}` : ''}>
  {#if editing}
    <div class="stack">
      <div class="field">
        <label class="label" for="channel-name">Name override</label>
        <input id="channel-name" class="input" maxlength="60" placeholder={editing.broadcast_name} bind:value={editName} />
        <p class="small muted">Empty = broadcast name. Applies to M3U, XMLTV and the HDHomeRun lineup. LCNs are not editable here; renumber with a playlist.</p>
      </div>

      <div class="field">
        <span class="label">Logo</span>
        <div class="logo-row">
          <div class="logo-preview">
            {#if logoSrc(editing)}<img src={logoSrc(editing)} alt={`${editing.name} logo`} />{:else}<span class="muted small">None</span>{/if}
          </div>
          <div class="stack-sm">
            <label class="btn btn-sm">
              <Icon name="plus" size={15} />Upload…
              <input class="sr-only" type="file" accept="image/png,image/jpeg,image/webp" onchange={uploadLogo} />
            </label>
            {#if editing.logo_url}<button class="btn btn-sm" onclick={removeLogo}><Icon name="trash" size={15} />Remove upload</button>{/if}
          </div>
        </div>
        <p class="small muted">PNG/JPEG/WebP ≤ 512 KB. Otherwise <span class="mono">&lt;data_dir&gt;/picons/&lt;folded name&gt;.png</span>, e.g. <span class="mono">bbctwohd.png</span>.</p>
      </div>

      <div class="field">
        <span class="label">Failover order</span>
        {#if editing.copies.length}
          <ul class="fallbacks">
            {#each editing.copies as id (id)}
              {@const copy = byId.get(id)}
              {#if copy}<li><span class="grow">{copy.name} <span class="muted small">{siteOf(copy)}</span></span><Badge>auto: same service</Badge></li>{/if}
            {/each}
          </ul>
        {/if}
        {#if editFallbacks.length}
          <ul class="fallbacks">
            {#each editFallbacks as id, index (id)}
              {@const fallback = byId.get(id)}
              <li>
                <span class="grow">{fallback?.name ?? id} {#if fallback}<span class="muted small">{fallback.logical_channel_number ?? '—'} · {siteOf(fallback)}</span>{/if}</span>
                <button class="btn btn-sm btn-icon" aria-label="Move up" disabled={index === 0} onclick={() => moveFallback(index, -1)}><Icon name="chevron-up" size={15} /></button>
                <button class="btn btn-sm btn-icon" aria-label="Move down" disabled={index === editFallbacks.length - 1} onclick={() => moveFallback(index, 1)}><Icon name="chevron-down" size={15} /></button>
                <button class="btn btn-sm btn-icon" aria-label="Remove" onclick={() => (editFallbacks = editFallbacks.filter((item) => item !== id))}><Icon name="x" size={15} /></button>
              </li>
            {/each}
          </ul>
        {:else if !editing.copies.length}
          <p class="small muted">None. Tune failure returns an error to the client.</p>
        {/if}
        {#if editFallbacks.length < 8}
          <div class="row-tight">
            {#if counterpart}
              <button class="btn btn-sm" onclick={() => (editFallbacks = [...editFallbacks, counterpart.id])}><Icon name="plus" size={15} />{counterpart.name} ({isHd(counterpart.service_type) ? 'HD' : 'SD'})</button>
            {/if}
            <select class="input grow" bind:value={addChoice} aria-label="Add a fallback">
              <option value="">Add service…</option>
              {#each fallbackOptions as option (option.id)}
                <option value={option.id}>{option.logical_channel_number ?? '—'} {option.name} · {siteOf(option)}</option>
              {/each}
            </select>
            <button class="btn btn-sm" disabled={!addChoice} onclick={() => { editFallbacks = [...editFallbacks, addChoice]; addChoice = ''; }}>Add</button>
          </div>
        {/if}
        <p class="small muted">Same service on another transmitter is tried automatically first; regional variants are only used if listed here.</p>
      </div>
    </div>
  {/if}
  {#snippet footer()}
    <button class="btn" onclick={() => (open = false)}>Cancel</button>
    <button class="btn btn-primary" disabled={saving} onclick={save}>Save</button>
  {/snippet}
</Dialog>

<style>
  .logo-row {
    display: flex;
    align-items: center;
    gap: var(--space-3);
  }
  .logo-preview {
    width: 96px;
    height: 64px;
    display: grid;
    place-items: center;
    border: 1px solid var(--border);
    border-radius: 8px;
    background: var(--surface-2, var(--surface));
  }
  .logo-preview img {
    max-width: 88px;
    max-height: 56px;
    object-fit: contain;
  }
  .fallbacks {
    list-style: none;
    margin: 0 0 var(--space-2);
    padding: 0;
    display: grid;
    gap: 4px;
  }
  .fallbacks li {
    display: flex;
    align-items: center;
    gap: var(--space-2);
    padding: 6px var(--space-2);
    border: 1px solid var(--border);
    border-radius: 8px;
  }
</style>
