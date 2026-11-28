<script lang="ts">
  import { api, type RestoreResult } from '../../api';
  import Icon from '../../ui/Icon.svelte';
  import { loadSettings, refreshCatalogue } from '../../stores/data.svelte';
  import { toast, toastError } from '../../stores/toasts.svelte';

  let includeUsers = $state(true);
  let file = $state<File | null>(null);
  let busy = $state(false);
  let result = $state<RestoreResult | null>(null);

  function pick(event: Event) {
    file = (event.currentTarget as HTMLInputElement).files?.[0] ?? null;
    result = null;
  }

  async function restore(event: SubmitEvent) {
    event.preventDefault();
    if (!file) return;
    if (!confirm('Replace this server’s settings with the backup? Sections in the backup overwrite what is here now.')) return;
    busy = true;
    try {
      result = await api.restoreBackup(await file.text());
      await Promise.all([loadSettings(), refreshCatalogue()]);
      toast('Backup restored.');
    } catch (err) {
      toastError(err);
    } finally {
      busy = false;
    }
  }
</script>

<section class="card">
  <div class="card-header"><div><h2>Back up</h2><p>Download this server’s configuration as a JSON file.</p></div></div>
  <div class="card-body stack">
    <p class="small">
      The file holds the server name, transmitter plan, guide schedule, the Plex device ID, playlists and which channels you hid.
      It does not hold the channel list or the guide itself; a scan rebuilds those.
    </p>
    <label class="check">
      <input type="checkbox" bind:checked={includeUsers} />
      Include user accounts
    </label>
    {#if includeUsers}
      <p class="alert warning small"><Icon name="shield" />The file will contain every account’s password hash. Keep it somewhere private.</p>
    {/if}
    <div><a class="btn btn-primary" href={api.backupUrl(includeUsers)} download><Icon name="download" />Download backup</a></div>
  </div>
</section>

<section class="card">
  <div class="card-header"><div><h2>Restore</h2><p>Load a backup made by this or an earlier version of DVBZig.</p></div></div>
  <form class="card-body stack" onsubmit={restore}>
    <p class="small">
      Restore after the first channel scan. Playlist entries and channel choices for channels this server has not found yet are skipped.
      If the backup includes accounts, everyone else is signed out.
    </p>
    <input class="input" type="file" accept="application/json,.json" onchange={pick} />
    <div><button class="btn btn-primary" disabled={!file || busy}>Restore backup</button></div>
    {#if result}
      <ul class="small summary">
        <li>Settings: {result.settings ? 'restored' : 'not in the backup'}</li>
        <li>Users: {result.users ?? 'not in the backup'}</li>
        <li>Playlists: {result.playlists ?? 'not in the backup'}{#if result.playlist_channels_skipped} ({result.playlist_channels_skipped} entries skipped: channel not found){/if}</li>
        <li>Channel choices: {result.channels ?? 'not in the backup'}{#if result.channels_skipped} ({result.channels_skipped} skipped: channel not found){/if}</li>
        {#if result.device_id_changed}<li>The Plex device ID changed back to the backup’s, so Plex will see this as the same tuner.</li>{/if}
      </ul>
      {#if result.playlist_channels_skipped || result.channels_skipped}
        <p class="alert warning small"><Icon name="alert" />Some entries were skipped. Run a channel scan, then restore the same file again.</p>
      {/if}
    {/if}
  </form>
</section>

<style>
  .check {
    display: flex;
    gap: var(--space-2);
    align-items: center;
  }
  .summary {
    margin: 0;
    padding-left: 1.2em;
  }
</style>
