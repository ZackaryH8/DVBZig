<script lang="ts">
  import { api } from '../../api';
  import Icon from '../../ui/Icon.svelte';
  import { session } from '../../stores/session.svelte';
  import { toast } from '../../stores/toasts.svelte';

  let current = $state('');
  let next = $state('');
  let confirm = $state('');
  let error = $state('');
  let busy = $state(false);

  async function save(event: SubmitEvent) {
    event.preventDefault();
    error = '';
    if (next.length < 12) {
      error = 'Use at least 12 characters.';
      return;
    }
    if (next !== confirm) {
      error = 'The new passwords do not match.';
      return;
    }
    busy = true;
    try {
      await api.changePassword(current, next);
      current = next = confirm = '';
      toast('Password changed. Your other devices have been signed out.');
    } catch (err) {
      error = err instanceof Error ? err.message : 'Could not change the password.';
    } finally {
      busy = false;
    }
  }
</script>

<section class="card">
  <div class="card-header"><div><h2>Your account</h2><p>Signed in as <strong>{session.user?.username}</strong> ({session.user?.role === 'admin' ? 'administrator' : 'viewer'}).</p></div></div>
  <form class="card-body stack" onsubmit={save}>
    <h3>Change password</h3>
    <div class="field narrow">
      <label class="label" for="current-password">Current password</label>
      <input class="input" id="current-password" type="password" autocomplete="current-password" bind:value={current} required />
    </div>
    <div class="field narrow">
      <label class="label" for="next-password">New password</label>
      <input class="input" id="next-password" type="password" autocomplete="new-password" bind:value={next} required />
      <span class="hint">At least 12 characters. Changing it signs out your other devices.</span>
    </div>
    <div class="field narrow">
      <label class="label" for="confirm-next">Type the new password again</label>
      <input class="input" id="confirm-next" type="password" autocomplete="new-password" bind:value={confirm} required />
    </div>
    {#if error}<p class="alert danger small narrow"><Icon name="alert" />{error}</p>{/if}
    <div><button class="btn btn-primary" disabled={busy}>Change password</button></div>
  </form>
</section>

<style>
  .narrow {
    max-width: 380px;
  }
</style>
