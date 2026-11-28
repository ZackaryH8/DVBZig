<script lang="ts">
  import { api, type KnownChannel, type Playlist, type PlaylistInput, type PlaylistMember } from '../api';
  import Dialog from '../ui/Dialog.svelte';
  import Icon from '../ui/Icon.svelte';
  import Badge from '../ui/Badge.svelte';
  import { catalogue } from '../stores/data.svelte';
  import { toast, toastError } from '../stores/toasts.svelte';
  import { isHd, isRadio, isTelevision, plural } from '../format';

  let {
    open = $bindable(false),
    editing = null,
    template = null,
  }: {
    open?: boolean;
    /** The playlist being changed; null creates a new one. */
    editing?: Playlist | null;
    /** Starting values for a new playlist. */
    template?: Partial<PlaylistInput> | null;
  } = $props();

  const blank = (): PlaylistInput => ({
    slug: '',
    name: '',
    kind: 'manual',
    numbering: 'broadcast',
    number_start: 1,
    include_sd: true,
    include_hd: true,
    include_radio: false,
    lcn_from: null,
    lcn_to: null,
    match_text: '',
    members: [],
  });

  let draft = $state<PlaylistInput>(blank());
  let slugEdited = $state(false);
  let saving = $state(false);
  let search = $state('');
  let dragIndex = $state<number | null>(null);

  // Load a fresh copy each time the dialog opens.
  $effect(() => {
    if (!open) return;
    const source = editing ?? { ...blank(), ...template };
    draft = {
      slug: source.slug ?? '',
      name: source.name ?? '',
      kind: source.kind ?? 'manual',
      numbering: source.numbering ?? 'broadcast',
      number_start: source.number_start ?? 1,
      include_sd: source.include_sd ?? true,
      include_hd: source.include_hd ?? true,
      include_radio: source.include_radio ?? false,
      lcn_from: source.lcn_from ?? null,
      lcn_to: source.lcn_to ?? null,
      match_text: source.match_text ?? '',
      members: (source.members ?? []).map((member) => ({ ...member })),
    };
    slugEdited = !!editing;
    search = '';
  });

  const slugify = (name: string) =>
    name
      .toLowerCase()
      .normalize('NFKD')
      .replace(/[̀-ͯ]/g, '')
      .replace(/[^a-z0-9]+/g, '-')
      .replace(/^-+|-+$/g, '')
      .slice(0, 40)
      .replace(/-+$/g, '');

  $effect(() => {
    if (!slugEdited) draft.slug = slugify(draft.name);
  });

  const origin = window.location.origin;
  const byId = $derived(new Map(catalogue.channels.map((channel) => [channel.id, channel])));

  /// Services a playlist can carry: TV or radio with a channel number that are
  /// still broadcast and not hidden.
  const usable = (channel: KnownChannel) =>
    (isTelevision(channel.service_type) || isRadio(channel.service_type)) &&
    channel.logical_channel_number !== null &&
    !channel.is_stale &&
    channel.broadcast_visible &&
    !channel.is_hidden;

  const pickable = $derived(
    catalogue.channels
      .filter(usable)
      .slice()
      .sort((a, b) => a.logical_channel_number! - b.logical_channel_number! || a.name.localeCompare(b.name)),
  );

  /// LCNs received from more than one region, so the picker names the region.
  const shared = $derived.by(() => {
    const counts = new Map<number, number>();
    for (const channel of pickable) counts.set(channel.logical_channel_number!, (counts.get(channel.logical_channel_number!) ?? 0) + 1);
    return new Set([...counts].filter(([, count]) => count > 1).map(([lcn]) => lcn));
  });

  const normalise = (value: string) => value.normalize('NFKD').replace(/[̀-ͯ]/g, '').toLowerCase();
  const chosen = $derived(new Set(draft.members.map((member) => member.channel_id)));
  const available = $derived(
    pickable.filter((channel) => {
      if (chosen.has(channel.id)) return false;
      const term = normalise(search.trim());
      return !term || normalise(`${channel.logical_channel_number} ${channel.name} ${channel.provider} ${channel.transmitter_site}`).includes(term);
    }),
  );

  // ---- previews: the server has the final word once saved ---------------

  /// What a rule playlist would publish, from the lineup the console already
  /// holds. Radio is resolved here by first-seen, which matches the server for
  /// every single-region radio service.
  const ruleMatches = $derived.by(() => {
    if (draft.kind !== 'rules') return [];
    const services: KnownChannel[] = [];
    for (const entry of catalogue.lineup) {
      const channel = byId.get(entry.channel_id);
      if (channel) services.push(channel);
    }
    if (draft.include_radio) {
      const seen = new Set<number>();
      for (const channel of catalogue.channels) {
        if (!isRadio(channel.service_type) || !usable(channel) || seen.has(channel.logical_channel_number!)) continue;
        seen.add(channel.logical_channel_number!);
        services.push(channel);
      }
    }
    const term = normalise(draft.match_text.trim());
    return services
      .filter((channel) => {
        const lcn = channel.logical_channel_number!;
        const wanted = isRadio(channel.service_type) ? draft.include_radio : isHd(channel.service_type) ? draft.include_hd : draft.include_sd;
        if (!wanted) return false;
        if (draft.lcn_from !== null && lcn < draft.lcn_from) return false;
        if (draft.lcn_to !== null && lcn > draft.lcn_to) return false;
        return !term || normalise(channel.name).includes(term) || normalise(channel.provider).includes(term);
      })
      .sort((a, b) => a.logical_channel_number! - b.logical_channel_number!);
  });

  /// The numbers a manual playlist would get, mirroring the server: typed-in
  /// numbers are claimed first, a clash moves the later entry past the end.
  const numbered = $derived.by(() => {
    if (draft.kind !== 'manual') return new Map<string, { number: number; moved: boolean }>();
    const kept = draft.members.filter((member) => {
      const channel = byId.get(member.channel_id);
      return channel && usable(channel);
    });
    const wanted = kept.map((member, index) => ({
      id: member.channel_id,
      pinned: member.number !== null,
      number: member.number ?? (draft.numbering === 'broadcast' ? byId.get(member.channel_id)!.logical_channel_number! : draft.number_start + index),
    }));
    const taken = new Set<number>();
    const assigned = new Map<string, number>();
    let highest = 0;
    for (const pass of [true, false]) {
      for (const entry of wanted) {
        if (entry.pinned !== pass || assigned.has(entry.id) || taken.has(entry.number)) continue;
        taken.add(entry.number);
        assigned.set(entry.id, entry.number);
        highest = Math.max(highest, entry.number);
      }
    }
    const result = new Map<string, { number: number; moved: boolean }>();
    for (const entry of wanted) {
      const number = assigned.get(entry.id);
      if (number !== undefined) result.set(entry.id, { number, moved: false });
      else result.set(entry.id, { number: ++highest, moved: true });
    }
    return result;
  });

  // ---- editing ---------------------------------------------------------

  function add(channel: KnownChannel) {
    draft.members.push({ channel_id: channel.id, number: null });
  }

  function addAllShown() {
    for (const channel of available) draft.members.push({ channel_id: channel.id, number: null });
  }

  function removeAt(index: number) {
    draft.members.splice(index, 1);
  }

  function move(from: number, to: number) {
    if (to < 0 || to >= draft.members.length || from === to) return;
    const [member] = draft.members.splice(from, 1);
    draft.members.splice(to, 0, member);
  }

  function setNumber(member: PlaylistMember, value: string) {
    const parsed = Number.parseInt(value, 10);
    member.number = Number.isFinite(parsed) && parsed >= 1 && parsed <= 9999 ? parsed : null;
  }

  function setKind(kind: PlaylistInput['kind']) {
    // Switching a rule playlist to hand-picked starts from what it matches
    // today, so the operator can tweak a rule rather than rebuild it.
    if (kind === 'manual' && draft.kind === 'rules' && draft.members.length === 0) {
      draft.members = ruleMatches.map((channel) => ({ channel_id: channel.id, number: null }));
    }
    draft.kind = kind;
  }

  const optionalNumber = (value: string) => {
    const parsed = Number.parseInt(value, 10);
    return Number.isFinite(parsed) ? parsed : null;
  };

  const canSave = $derived(
    draft.name.trim().length > 0 && draft.slug.length > 0 && (draft.kind === 'manual' || draft.include_sd || draft.include_hd || draft.include_radio),
  );

  async function save() {
    saving = true;
    try {
      const body = { ...draft, name: draft.name.trim(), members: draft.kind === 'manual' ? draft.members : [] };
      catalogue.playlists = editing ? await api.updatePlaylist(editing.id, body) : await api.createPlaylist(body);
      toast(editing ? `${body.name} saved.` : `${body.name} created.`);
      open = false;
    } catch (err) {
      toastError(err);
    } finally {
      saving = false;
    }
  }

  /// Named only where the same number arrives from more than one region.
  const region = (channel: KnownChannel) => (shared.has(channel.logical_channel_number!) ? `From ${channel.transmitter_site || channel.multiplex_name}` : '');
</script>

<Dialog bind:open title={editing ? `Edit ${editing.name}` : 'New playlist'} size="lg" description="A playlist is your own channel list, with its own link for VLC, Kodi and other apps. The Freeview lineup is left as it is.">
  <div class="stack-lg">
    <div class="form-grid">
      <label class="field">
        <span class="label">Name</span>
        <input class="input" bind:value={draft.name} maxlength="60" placeholder="e.g. Kids, Sport, Favourites" />
      </label>
      <label class="field">
        <span class="label">Web address</span>
        <input class="input mono" value={draft.slug} maxlength="40" oninput={(event) => { slugEdited = true; draft.slug = event.currentTarget.value.toLowerCase().replace(/[^a-z0-9-]/g, ''); }} />
        <span class="hint">{origin}/playlists/{draft.slug || '…'}.m3u</span>
      </label>
    </div>

    <div class="field">
      <span class="label">Channels</span>
      <div class="segmented" role="group" aria-label="How channels are chosen">
        <button aria-pressed={draft.kind === 'manual'} onclick={() => setKind('manual')}>Pick channels</button>
        <button aria-pressed={draft.kind === 'rules'} onclick={() => setKind('rules')}>Automatic</button>
      </div>
      <span class="hint">
        {draft.kind === 'manual'
          ? 'Choose exactly which channels, in your order. You can include both regions’ versions of a channel.'
          : 'Channels are picked by the rules below and kept up to date after every scan.'}
      </span>
    </div>

    {#if draft.kind === 'rules'}
      <div class="form-grid">
        <div class="field">
          <span class="label">Include</span>
          <label class="row-tight"><input type="checkbox" bind:checked={draft.include_sd} />Standard-definition TV</label>
          <label class="row-tight"><input type="checkbox" bind:checked={draft.include_hd} />HD TV</label>
          <label class="row-tight"><input type="checkbox" bind:checked={draft.include_radio} />Radio</label>
        </div>
        <div class="stack">
          <div class="field">
            <span class="label">Channel numbers</span>
            <div class="row-tight">
              <input class="input narrow" type="number" min="1" max="9999" placeholder="From" value={draft.lcn_from ?? ''} oninput={(event) => (draft.lcn_from = optionalNumber(event.currentTarget.value))} aria-label="From channel number" />
              <span class="muted">to</span>
              <input class="input narrow" type="number" min="1" max="9999" placeholder="To" value={draft.lcn_to ?? ''} oninput={(event) => (draft.lcn_to = optionalNumber(event.currentTarget.value))} aria-label="To channel number" />
            </div>
            <span class="hint">Leave empty for any number.</span>
          </div>
          <label class="field">
            <span class="label">Name or broadcaster contains</span>
            <input class="input" bind:value={draft.match_text} maxlength="60" placeholder="e.g. BBC" />
          </label>
        </div>
      </div>
    {/if}

    <div class="field">
      <span class="label">Numbering</span>
      <div class="stack-sm">
        <label class="choice">
          <input type="radio" name="numbering" value="broadcast" bind:group={draft.numbering} />
          <span class="choice-body"><span class="choice-title">Freeview numbers</span><span class="choice-detail">BBC ONE stays 1, CBBC stays 201, and so on.</span></span>
        </label>
        <label class="choice">
          <input type="radio" name="numbering" value="sequential" bind:group={draft.numbering} />
          <span class="choice-body">
            <span class="choice-title">Number in order</span>
            <span class="choice-detail row-tight">Starting from <input class="input narrow" type="number" min="1" max="9999" bind:value={draft.number_start} aria-label="First number" /></span>
          </span>
        </label>
      </div>
      {#if draft.kind === 'manual'}<span class="hint">You can also type a number next to any channel below.</span>{/if}
    </div>

    {#if draft.kind === 'rules'}
      <div class="field">
        <span class="label">Matches now <span class="muted">({plural(ruleMatches.length, 'channel')})</span></span>
        <div class="preview">
          {#each ruleMatches as channel, index (channel.id)}
            <span class="chip"><b>{draft.numbering === 'broadcast' ? channel.logical_channel_number : draft.number_start + index}</b>{channel.name}</span>
          {:else}
            <span class="muted small">Nothing matches these rules yet.</span>
          {/each}
        </div>
      </div>
    {:else}
      <div class="picker">
        <section class="pane">
          <header class="spread">
            <strong>Available</strong>
            <button class="btn btn-sm btn-ghost" disabled={available.length === 0} onclick={addAllShown}><Icon name="plus" size={14} />Add all {available.length}</button>
          </header>
          <div class="search"><Icon name="search" size={15} /><input class="input" bind:value={search} placeholder="Search name or number" aria-label="Search available channels" /></div>
          <ul class="list">
            {#each available as channel (channel.id)}
              <li>
                <span class="num">{channel.logical_channel_number}</span>
                <span class="grow name"><span class="title">{channel.name}</span>{#if region(channel)}<span class="sub">{region(channel)}</span>{/if}</span>
                {#if isHd(channel.service_type)}<Badge tone="accent">HD</Badge>{:else if isRadio(channel.service_type)}<Badge>Radio</Badge>{/if}
                <button class="btn btn-sm btn-icon" aria-label={`Add ${channel.name}`} onclick={() => add(channel)}><Icon name="plus" size={15} /></button>
              </li>
            {:else}
              <li class="muted small">{pickable.length ? 'Nothing else matches.' : 'Scan for channels first.'}</li>
            {/each}
          </ul>
        </section>
        <section class="pane">
          <header class="spread">
            <strong>In this playlist <span class="muted">({draft.members.length})</span></strong>
            {#if draft.members.length}<button class="btn btn-sm btn-ghost" onclick={() => (draft.members = [])}>Clear</button>{/if}
          </header>
          <ul class="list chosen">
            {#each draft.members as member, index (member.channel_id)}
              {@const channel = byId.get(member.channel_id)}
              {@const result = numbered.get(member.channel_id)}
              <li
                draggable="true"
                class:dragging={dragIndex === index}
                ondragstart={() => (dragIndex = index)}
                ondragover={(event) => event.preventDefault()}
                ondrop={() => { if (dragIndex !== null) move(dragIndex, index); dragIndex = null; }}
                ondragend={() => (dragIndex = null)}
              >
                <span class="grip" aria-hidden="true">⋮⋮</span>
                <input
                  class="input number"
                  type="number"
                  min="1"
                  max="9999"
                  value={member.number ?? ''}
                  placeholder={result ? String(result.number) : '—'}
                  oninput={(event) => setNumber(member, event.currentTarget.value)}
                  aria-label={`Number for ${channel?.name ?? 'channel'}`}
                />
                <span class="grow name">
                  <span class="title">{channel?.name ?? 'Unknown channel'}</span>
                  {#if !channel || !usable(channel)}<span class="sub">Not available right now</span>
                  {:else}
                    {#if region(channel)}<span class="sub">{region(channel)}</span>{/if}
                    {#if result?.moved}<span class="sub warn" title="Another channel in this playlist already has that number">Number in use, gets {result.number}</span>{/if}
                  {/if}
                </span>
                <button class="btn btn-sm btn-icon btn-ghost" aria-label="Move up" disabled={index === 0} onclick={() => move(index, index - 1)}><Icon name="chevron-up" size={15} /></button>
                <button class="btn btn-sm btn-icon btn-ghost" aria-label="Move down" disabled={index === draft.members.length - 1} onclick={() => move(index, index + 1)}><Icon name="chevron-down" size={15} /></button>
                <button class="btn btn-sm btn-icon btn-ghost" aria-label={`Remove ${channel?.name ?? 'channel'}`} onclick={() => removeAt(index)}><Icon name="x" size={15} /></button>
              </li>
            {:else}
              <li class="muted small">Add channels from the left. Drag to reorder.</li>
            {/each}
          </ul>
        </section>
      </div>
    {/if}
  </div>
  {#snippet footer()}
    <button class="btn" onclick={() => (open = false)}>Cancel</button>
    <button class="btn btn-primary" disabled={!canSave || saving} onclick={save}>{editing ? 'Save' : 'Create playlist'}</button>
  {/snippet}
</Dialog>

<style>
  .narrow {
    width: 96px;
    min-height: 32px;
  }
  .preview {
    display: flex;
    flex-wrap: wrap;
    gap: 6px;
    max-height: 180px;
    overflow: auto;
    padding: var(--space-2);
    border: 1px solid var(--border);
    border-radius: var(--radius);
  }
  .chip {
    display: inline-flex;
    gap: 6px;
    padding: 2px 8px;
    border-radius: 999px;
    background: var(--surface-2);
    font-size: 0.83rem;
  }
  .chip b {
    color: var(--text-3);
    font-variant-numeric: tabular-nums;
  }
  .picker {
    display: grid;
    grid-template-columns: repeat(2, minmax(0, 1fr));
    gap: var(--space-3);
  }
  @media (max-width: 720px) {
    .picker {
      grid-template-columns: 1fr;
    }
  }
  .pane {
    display: flex;
    flex-direction: column;
    gap: var(--space-2);
    min-width: 0;
  }
  .search {
    position: relative;
  }
  .search :global(.icon) {
    position: absolute;
    left: 10px;
    top: 50%;
    transform: translateY(-50%);
    color: var(--text-3);
  }
  .search .input {
    padding-left: 32px;
  }
  .list {
    list-style: none;
    margin: 0;
    padding: 0;
    height: 320px;
    overflow: auto;
    border: 1px solid var(--border);
    border-radius: var(--radius);
  }
  .list li {
    display: flex;
    align-items: center;
    gap: var(--space-2);
    padding: 4px var(--space-2);
    border-bottom: 1px solid var(--border);
  }
  .list li:last-child {
    border-bottom: 0;
  }
  .chosen li {
    cursor: grab;
  }
  .chosen li.dragging {
    opacity: 0.4;
  }
  .num {
    width: 3.2em;
    text-align: right;
    color: var(--text-3);
    font-variant-numeric: tabular-nums;
  }
  .name {
    display: flex;
    flex-direction: column;
    line-height: 1.25;
    padding: 2px 0;
  }
  .name .title {
    overflow-wrap: anywhere;
  }
  .name .sub {
    font-size: 0.78rem;
    color: var(--text-3);
  }
  .name .sub.warn {
    color: var(--warning);
  }
  .grip {
    color: var(--text-3);
    letter-spacing: -3px;
  }
  .number {
    width: 64px;
    min-height: 30px;
    padding: 0 6px;
  }
</style>
