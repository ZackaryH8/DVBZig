<script lang="ts">
  import Icon from '../ui/Icon.svelte';
  import { session, setFirstPassword, signIn } from '../stores/session.svelte';

  const choosing = $derived(session.user?.must_change_password === true);

  let username = $state('');
  let password = $state('');
  let confirm = $state('');
  let error = $state('');
  let busy = $state(false);

  $effect(() => {
    if (session.bootstrapPending && !username) username = 'admin';
  });

  async function submitSignIn(event: SubmitEvent) {
    event.preventDefault();
    error = '';
    busy = true;
    try {
      await signIn(username.trim(), password);
      password = '';
    } catch (err) {
      const message = err instanceof Error ? err.message : '';
      error = /too many|another sign-in/i.test(message) ? message : 'That username and password did not match. Please try again.';
    } finally {
      busy = false;
    }
  }

  async function submitPassword(event: SubmitEvent) {
    event.preventDefault();
    error = '';
    if (password.length < 12) {
      error = 'Use at least 12 characters.';
      return;
    }
    if (password !== confirm) {
      error = 'The two passwords do not match.';
      return;
    }
    busy = true;
    try {
      await setFirstPassword(password);
      password = '';
      confirm = '';
    } catch (err) {
      error = err instanceof Error ? err.message : 'Could not save the password.';
    } finally {
      busy = false;
    }
  }
</script>

<div class="page">
  <div class="card panel">
    <div class="brand">
      <span class="logo"><Icon name="tuner" size={22} /></span>
      <strong>DVBZig</strong>
    </div>

    {#if choosing}
      <div class="stack-sm">
        <h1>Choose your password</h1>
        <p class="secondary">This replaces the default password. You will use it to sign in from now on.</p>
      </div>
      <form class="stack" onsubmit={submitPassword}>
        <div class="field">
          <label class="label" for="new-password">New password</label>
          <input class="input" id="new-password" type="password" autocomplete="new-password" bind:value={password} required />
          <span class="hint">At least 12 characters. A short phrase is easier to remember than a jumble.</span>
        </div>
        <div class="field">
          <label class="label" for="confirm-password">Type it again</label>
          <input class="input" id="confirm-password" type="password" autocomplete="new-password" bind:value={confirm} required />
        </div>
        {#if error}<p class="alert danger" role="alert"><Icon name="alert" />{error}</p>{/if}
        <button class="btn btn-primary btn-lg btn-block" disabled={busy}>{#if busy}<span class="spinner"></span>{/if}Save and continue</button>
      </form>
    {:else}
      <div class="stack-sm">
        <h1>Sign in</h1>
        <p class="secondary">Manage your TV tuners, channels and guide.</p>
      </div>
      {#if session.notice}<p class="alert info"><Icon name="info" />{session.notice}</p>{/if}
      {#if session.bootstrapPending}
        <p class="alert info"><Icon name="info" /><span><strong>First time here?</strong> Sign in as <code>admin</code> with the password <code>admin</code>. You will choose your own password next.</span></p>
      {/if}
      <form class="stack" onsubmit={submitSignIn}>
        <div class="field">
          <label class="label" for="username">Username</label>
          <input class="input" id="username" autocomplete="username" bind:value={username} required />
        </div>
        <div class="field">
          <label class="label" for="password">Password</label>
          <input class="input" id="password" type="password" autocomplete="current-password" bind:value={password} required />
        </div>
        {#if error}<p class="alert danger" role="alert"><Icon name="alert" />{error}</p>{/if}
        <button class="btn btn-primary btn-lg btn-block" disabled={busy}>{#if busy}<span class="spinner"></span>{/if}Sign in</button>
      </form>
    {/if}
  </div>
</div>

<style>
  .page {
    min-height: 100vh;
    display: grid;
    place-items: center;
    padding: var(--space-5);
  }
  .panel {
    width: min(420px, 100%);
    padding: var(--space-6);
    display: flex;
    flex-direction: column;
    gap: var(--space-5);
  }
  .brand {
    display: flex;
    align-items: center;
    gap: var(--space-3);
    font-size: 1.1rem;
  }
  .logo {
    display: grid;
    place-items: center;
    width: 40px;
    height: 40px;
    border-radius: 11px;
    background: var(--accent);
    color: var(--on-accent);
  }
</style>
