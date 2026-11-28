<script lang="ts">
  import PlexPanel from '../../setup/PlexPanel.svelte';
  import CopyField from '../../ui/CopyField.svelte';
  import { api } from '../../api';
  import { catalogue, live } from '../../stores/data.svelte';
  import { isAdmin } from '../../stores/session.svelte';
  import { confirmAction, toast, toastError } from '../../stores/toasts.svelte';
  import { href } from '../../router.svelte';

  const origin = window.location.origin;
  const hd = $derived(live.operations?.hdhomerun ?? null);
  const list = $derived(catalogue.playlists);
  const current = $derived(list?.default_playlist_id === null || list?.default_playlist_id === undefined ? '' : String(list.default_playlist_id));
  const nameOf = (value: string) => (value === '' ? (list?.builtin.name ?? 'Freeview') : (list?.playlists.find((playlist) => String(playlist.id) === value)?.name ?? 'playlist'));

  async function choose(event: Event & { currentTarget: HTMLSelectElement }) {
    const select = event.currentTarget;
    const value = select.value;
    const ok = await confirmAction({
      title: `Give Plex ${nameOf(value)}?`,
      body: 'Plex picks up the new channel list and numbers on its next guide refresh. Recordings scheduled by channel number may need checking.',
      confirmLabel: 'Use for Plex',
    });
    if (!ok) {
      select.value = current;
      return;
    }
    try {
      catalogue.playlists = await api.setDefaultPlaylist(value === '' ? null : Number(value));
      toast(`Plex now gets ${nameOf(value)}.`);
    } catch (err) {
      select.value = current;
      toastError(err);
    }
  }
</script>

<section class="card">
  <div class="card-header"><div><h2>Plex</h2><p>Plex sees DVBZig as an HDHomeRun network tuner, so Live TV and DVR work as they would with one.</p></div></div>
  <div class="card-body"><PlexPanel /></div>
</section>

<section class="card">
  <div class="card-header"><div><h2>Channels Plex gets</h2><p>Plex, and the playlist and guide links below, use one channel list. Most people keep the Freeview lineup so the numbers match a TV. You can give Plex one of <a href={href('channels/playlists')}>your playlists</a> instead.</p></div></div>
  <div class="card-body">
    <label class="field">
      <span class="label">Channel list</span>
      <select class="select" value={current} onchange={choose} disabled={!isAdmin() || !list}>
        <option value="">{list?.builtin.name ?? 'Freeview'}: every channel at its Freeview number ({list?.builtin.channel_count ?? '…'})</option>
        {#each list?.playlists ?? [] as playlist (playlist.id)}
          <option value={String(playlist.id)}>{playlist.name} ({playlist.items.length})</option>
        {/each}
      </select>
      {#if list && list.playlists.length === 0}<span class="hint">You haven't made any playlists yet.</span>{/if}
    </label>
  </div>
</section>

<section class="card">
  <div class="card-header"><div><h2>Other apps</h2><p>VLC, Kodi, Jellyfin, Emby, Channels DVR and other IPTV apps can use these addresses.</p></div></div>
  <div class="card-body">
    <dl class="facts">
      <dt>Channel playlist (M3U)</dt><dd><CopyField value={`${origin}/lineup.m3u`} label="playlist address" /></dd>
      <dt>Programme guide (XMLTV)</dt><dd><CopyField value={`${origin}/xmltv.xml`} label="guide address" /></dd>
      <dt>Every playlist</dt><dd><CopyField value={`${origin}/playlists.m3u`} label="playlist index address" /></dd>
      <dt>HDHomeRun address</dt><dd><CopyField value={window.location.host} label="HDHomeRun address" /></dd>
    </dl>
  </div>
</section>

<section class="card">
  <div class="card-header"><div><h2>Who can connect</h2><p>Plex and media apps can't sign in, so they are allowed in by network instead.</p></div></div>
  <div class="card-body stack">
    <dl class="facts">
      <dt>Allowed networks</dt><dd><code>{hd?.trusted_networks ?? '—'}</code></dd>
      <dt>Refused so far</dt><dd>{hd ? (hd.rejected_total ? `${hd.rejected_total} requests, most recently from ${hd.last_rejected_client}` : 'None') : '—'}</dd>
    </dl>
    <p class="hint">Change this with the <code>DVBZIG_TRUSTED_NETWORKS</code> environment variable. Never expose these addresses to the internet.</p>
  </div>
</section>
