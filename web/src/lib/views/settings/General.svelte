<script lang="ts">
  import { config, saveSettings } from '../../stores/data.svelte';
  import { toast, toastError } from '../../stores/toasts.svelte';

  let name = $state(config.settings?.instance_name ?? '');
  let saving = $state(false);
  const dirty = $derived(name.trim() !== (config.settings?.instance_name ?? '') && name.trim().length > 0);

  $effect(() => {
    // Pick up the stored value once it has loaded.
    if (config.settings && !name) name = config.settings.instance_name;
  });

  async function save(event: SubmitEvent) {
    event.preventDefault();
    saving = true;
    try {
      await saveSettings({ instance_name: name.trim() });
      toast('Saved.');
    } catch (err) {
      toastError(err);
    } finally {
      saving = false;
    }
  }
</script>

<section class="card">
  <div class="card-header"><div><h2>Server</h2><p>How this DVBZig server appears to you and to Plex.</p></div></div>
  <form class="card-body stack" onsubmit={save}>
    <div class="field">
      <label class="label" for="instance-name">Server name</label>
      <input class="input" id="instance-name" bind:value={name} maxlength="80" required />
      <span class="hint">Shown in Plex as the tuner's name, and at the top of this page. For example “Living room aerial”.</span>
    </div>
    <div class="form-actions"><button class="btn btn-primary" disabled={!dirty || saving}>Save</button></div>
  </form>
</section>
