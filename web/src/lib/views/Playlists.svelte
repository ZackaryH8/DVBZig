<script lang="ts">
  import { api, type Playlist, type PlaylistInput } from '../api';
  import Icon from '../ui/Icon.svelte';
  import Badge from '../ui/Badge.svelte';
  import Menu from '../ui/Menu.svelte';
  import EmptyState from '../ui/EmptyState.svelte';
  import PlaylistEditor from './PlaylistEditor.svelte';
  import { catalogue } from '../stores/data.svelte';
  import { isAdmin } from '../stores/session.svelte';
  import { confirmAction, toast, toastError } from '../stores/toasts.svelte';
  import { copyText, plural } from '../format';

  const origin = window.location.origin;
  const list = $derived(catalogue.playlists);
  const defaultId = $derived(list?.default_playlist_id ?? null);

  let editorOpen = $state(false);
  let editing = $state<Playlist | null>(null);
  let template = $state<Partial<PlaylistInput> | null>(null);

  const templates: { label: string; detail: string; input: Partial<PlaylistInput> }[] = [
    { label: 'Favourites', detail: 'Pick channels and put them in your order', input: { name: 'Favourites', kind: 'manual', numbering: 'sequential' } },
    { label: 'HD channels', detail: 'Every HD channel, kept up to date', input: { name: 'HD', kind: 'rules', include_sd: false } },
    { label: 'Radio', detail: 'Every radio station', input: { name: 'Radio', kind: 'rules', include_sd: false, include_hd: false, include_radio: true } },
    { label: 'By channel number', detail: 'A range such as 200–299', input: { name: '', kind: 'rules', lcn_from: 200, lcn_to: 299 } },
  ];

  function create(start: Partial<PlaylistInput> | null) {
    editing = null;
    template = start;
    editorOpen = true;
  }

  function edit(playlist: Playlist) {
    editing = playlist;
    template = null;
    editorOpen = true;
  }

  const m3u = (slug: string) => `${origin}/playlists/${slug}.m3u`;
  const xml = (slug: string) => `${origin}/playlists/${slug}.xml`;

  async function copy(text: string, what: string) {
    await copyText(text);
    toast(`${what} copied.`, 'accent');
  }

  function summary(playlist: Playlist) {
    if (playlist.kind === 'manual') return 'Hand-picked';
    const parts: string[] = [];
    const kinds = [playlist.include_sd && 'SD', playlist.include_hd && 'HD', playlist.include_radio && 'radio'].filter(Boolean) as string[];
    parts.push(kinds.length === 3 ? 'TV and radio' : kinds.join(' + '));
    if (playlist.lcn_from !== null || playlist.lcn_to !== null) parts.push(`numbers ${playlist.lcn_from ?? 1}–${playlist.lcn_to ?? '…'}`);
    if (playlist.match_text) parts.push(`“${playlist.match_text}”`);
    return `Automatic · ${parts.join(' · ')}`;
  }

  const numbering = (playlist: Playlist) => (playlist.numbering === 'broadcast' ? 'Freeview numbers' : `Numbered from ${playlist.number_start}`);

  async function makeDefault(playlist: Playlist | null) {
    const name = playlist?.name ?? 'the Freeview lineup';
    const ok = await confirmAction({
      title: `Give Plex ${playlist ? playlist.name : 'the Freeview lineup'}?`,
      body: `Plex, ${origin}/lineup.m3u and ${origin}/xmltv.xml will serve ${name}. Plex will see its channel numbers on its next guide refresh, and recordings scheduled by channel number may need checking.`,
      confirmLabel: 'Use for Plex',
    });
    if (!ok) return;
    try {
      catalogue.playlists = await api.setDefaultPlaylist(playlist?.id ?? null);
      toast(`Plex now gets ${name}.`);
    } catch (err) {
      toastError(err);
    }
  }

  async function remove(playlist: Playlist) {
    const isDefault = playlist.id === defaultId;
    const ok = await confirmAction({
      title: `Delete ${playlist.name}?`,
      body: isDefault
        ? 'Plex is using this playlist. Deleting it gives Plex the Freeview lineup again. Apps using its link will stop finding it.'
        : 'Apps using its link will stop finding it. The channels themselves are not affected.',
      confirmLabel: 'Delete',
      danger: true,
    });
    if (!ok) return;
    try {
      catalogue.playlists = await api.deletePlaylist(playlist.id);
      toast(`${playlist.name} deleted.`);
    } catch (err) {
      toastError(err);
    }
  }

  async function shift(index: number, by: number) {
    if (!list) return;
    const ids = list.playlists.map((playlist) => playlist.id);
    const target = index + by;
    if (target < 0 || target >= ids.length) return;
    [ids[index], ids[target]] = [ids[target], ids[index]];
    try {
      catalogue.playlists = await api.reorderPlaylists(ids);
    } catch (err) {
      toastError(err);
    }
  }
</script>

<section class="card">
  <div class="card-header">
    <div>
      <h2>Playlists</h2>
      <p>Your own channel lists beside the Freeview lineup, such as Kids, Sport or Favourites. Each has a link for VLC, Kodi and other apps, and its own guide. You choose which one Plex gets.</p>
    </div>
    {#if isAdmin()}<button class="btn btn-primary" onclick={() => create(null)}><Icon name="plus" size={16} />New playlist</button>{/if}
  </div>

  {#if !list}
    <div class="card-body stack-sm">{#each [1, 2, 3] as _}<div class="skeleton" style="height: 52px"></div>{/each}</div>
  {:else}
    <div class="table-wrap">
      <table class="table">
        <thead><tr><th>Playlist</th><th class="num">Channels</th><th>Numbering</th><th class="actions"><span class="sr-only">Actions</span></th></tr></thead>
        <tbody>
          <tr>
            <td>
              <div class="row-tight"><strong>{list.builtin.name}</strong><Badge>Built in</Badge>{#if defaultId === null}<Badge tone="success">Plex</Badge>{/if}</div>
              <div class="small muted">Every TV channel, one region per number. Change it with Hide and Choose region.</div>
            </td>
            <td class="num">{list.builtin.channel_count}</td>
            <td>Freeview numbers</td>
            <td class="actions"><div class="row-actions">
              <Menu label="Actions for Freeview">
                <button onclick={() => copy(m3u(list.builtin.slug), 'Playlist link')}><Icon name="copy" size={16} />Copy playlist link</button>
                <button onclick={() => copy(xml(list.builtin.slug), 'Guide link')}><Icon name="copy" size={16} />Copy guide link</button>
                <a href={m3u(list.builtin.slug)} download="freeview.m3u"><Icon name="download" size={16} />Download playlist</a>
                {#if isAdmin() && defaultId !== null}
                  <hr />
                  <button onclick={() => makeDefault(null)}><Icon name="star" size={16} />Use for Plex</button>
                {/if}
              </Menu>
            </div></td>
          </tr>
          {#each list.playlists as playlist, index (playlist.id)}
            <tr>
              <td>
                <div class="row-tight"><strong>{playlist.name}</strong>{#if playlist.id === defaultId}<Badge tone="success">Plex</Badge>{/if}</div>
                <div class="small muted">{summary(playlist)} · <span class="mono">/playlists/{playlist.slug}.m3u</span></div>
              </td>
              <td class="num">{playlist.items.length}{#if playlist.kind === 'manual' && playlist.items.length < playlist.members.length}<span class="small muted" title="Some listed channels are not being received right now"> / {playlist.members.length}</span>{/if}</td>
              <td>{numbering(playlist)}</td>
              <td class="actions"><div class="row-actions">
                {#if isAdmin()}<button class="btn btn-sm" onclick={() => edit(playlist)}>Edit</button>{/if}
                <Menu label={`Actions for ${playlist.name}`}>
                  <button onclick={() => copy(m3u(playlist.slug), 'Playlist link')}><Icon name="copy" size={16} />Copy playlist link</button>
                  <button onclick={() => copy(xml(playlist.slug), 'Guide link')}><Icon name="copy" size={16} />Copy guide link</button>
                  <a href={m3u(playlist.slug)} download={`${playlist.slug}.m3u`}><Icon name="download" size={16} />Download playlist</a>
                  {#if isAdmin()}
                    <hr />
                    {#if playlist.id !== defaultId}<button onclick={() => makeDefault(playlist)}><Icon name="star" size={16} />Use for Plex</button>{/if}
                    {#if index > 0}<button onclick={() => shift(index, -1)}><Icon name="chevron-up" size={16} />Move up</button>{/if}
                    {#if index < list.playlists.length - 1}<button onclick={() => shift(index, 1)}><Icon name="chevron-down" size={16} />Move down</button>{/if}
                    <button class="danger" onclick={() => remove(playlist)}><Icon name="trash" size={16} />Delete</button>
                  {/if}
                </Menu>
              </div></td>
            </tr>
          {/each}
        </tbody>
      </table>
    </div>
    {#if list.playlists.length === 0}
      {#if isAdmin()}
        <div class="card-body">
          <p class="small muted">Start from one of these, or make your own:</p>
          <div class="templates">
            {#each templates as item (item.label)}
              <button class="choice" onclick={() => create(item.input)}>
                <span class="choice-body"><span class="choice-title">{item.label}</span><span class="choice-detail">{item.detail}</span></span>
                <Icon name="chevron-right" size={16} />
              </button>
            {/each}
          </div>
        </div>
      {:else}
        <EmptyState icon="list" title="No playlists yet" description="An administrator can create playlists here." />
      {/if}
    {:else}
      <div class="card-footer muted small">
        {plural(list.playlists.length, 'playlist')} · All playlists in one link: <button class="link" onclick={() => copy(`${origin}/playlists.m3u`, 'Link')}>{origin}/playlists.m3u</button>
      </div>
    {/if}
  {/if}
</section>

<PlaylistEditor bind:open={editorOpen} {editing} {template} />

<style>
  .row-actions {
    display: flex;
    gap: var(--space-2);
    justify-content: flex-end;
    align-items: center;
  }
  .templates {
    display: grid;
    grid-template-columns: repeat(2, minmax(0, 1fr));
    gap: var(--space-2);
    margin-top: var(--space-2);
  }
  @media (max-width: 720px) {
    .templates {
      grid-template-columns: 1fr;
    }
  }
  .templates .choice {
    align-items: center;
    text-align: left;
    font: inherit;
    color: inherit;
  }
  .link {
    border: 0;
    padding: 0;
    background: none;
    color: var(--accent-text);
    font: inherit;
    cursor: pointer;
  }
</style>
