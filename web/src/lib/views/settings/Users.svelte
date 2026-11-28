<script lang="ts">
  import { api, type ManagedUser, type Role } from '../../api';
  import Icon from '../../ui/Icon.svelte';
  import Badge from '../../ui/Badge.svelte';
  import Menu from '../../ui/Menu.svelte';
  import Dialog from '../../ui/Dialog.svelte';
  import { session } from '../../stores/session.svelte';
  import { confirmAction, toast, toastError } from '../../stores/toasts.svelte';
  import { parseTime } from '../../format';

  let users = $state<ManagedUser[]>([]);
  let loaded = $state(false);

  async function load() {
    try {
      users = (await api.users()).users;
    } catch (err) {
      toastError(err);
    } finally {
      loaded = true;
    }
  }
  $effect(() => {
    void load();
  });

  // ---- add -------------------------------------------------------------
  let addOpen = $state(false);
  let newName = $state('');
  let newPassword = $state('');
  let newRole = $state<Role>('viewer');
  let addError = $state('');
  let busy = $state(false);

  async function add(event: SubmitEvent) {
    event.preventDefault();
    addError = '';
    if (!/^[A-Za-z0-9_.-]{1,64}$/.test(newName.trim())) {
      addError = 'Use letters, numbers, dots, dashes or underscores.';
      return;
    }
    if (newPassword.length < 12) {
      addError = 'The temporary password needs at least 12 characters.';
      return;
    }
    busy = true;
    try {
      users = (await api.createUser(newName.trim(), newPassword, newRole)).users;
      toast(`${newName.trim()} can now sign in. They'll be asked to choose their own password.`);
      addOpen = false;
      newName = '';
      newPassword = '';
      newRole = 'viewer';
    } catch (err) {
      addError = err instanceof Error ? err.message : 'Could not add the user.';
    } finally {
      busy = false;
    }
  }

  // ---- reset -----------------------------------------------------------
  let resetFor = $state('');
  let resetOpen = $state(false);
  let resetPassword = $state('');

  async function reset(event: SubmitEvent) {
    event.preventDefault();
    if (resetPassword.length < 12) return;
    busy = true;
    try {
      await api.resetUserPassword(resetFor, resetPassword);
      await load();
      resetOpen = false;
      toast(`${resetFor} has been signed out and must choose a new password.`);
    } catch (err) {
      toastError(err);
    } finally {
      busy = false;
    }
  }

  async function setRole(user: ManagedUser, role: Role) {
    try {
      users = (await api.updateUser(user.username, role)).users;
      toast(`${user.username} is now ${role === 'admin' ? 'an administrator' : 'a viewer'}.`);
    } catch (err) {
      toastError(err);
    }
  }

  async function setDisabled(user: ManagedUser, disabled: boolean) {
    if (disabled && !(await confirmAction({ title: `Disable ${user.username}?`, body: 'They are signed out at once and cannot sign in until you enable the account again.', confirmLabel: 'Disable', danger: true }))) return;
    try {
      users = (await api.setUserDisabled(user.username, disabled)).users;
      toast(`${user.username} ${disabled ? 'disabled' : 'enabled'}.`);
    } catch (err) {
      toastError(err);
    }
  }

  async function signOutEverywhere(user: ManagedUser) {
    try {
      users = (await api.signOutUser(user.username)).users;
      toast(user.username === session.user?.username ? 'Your other devices have been signed out.' : `${user.username} has been signed out everywhere.`);
    } catch (err) {
      toastError(err);
    }
  }
</script>

<section class="card">
  <div class="card-header">
    <div><h2>Users</h2><p>Administrators can change settings. Viewers can see channels, the guide and tuners, but not change anything.</p></div>
    <button class="btn btn-primary btn-sm" onclick={() => (addOpen = true)}><Icon name="plus" size={15} />Add user</button>
  </div>
  {#if !loaded}
    <div class="card-body"><div class="skeleton" style="height: 80px"></div></div>
  {:else}
    <div class="table-wrap">
      <table class="table">
        <thead><tr><th>User</th><th>Role</th><th>Status</th><th>Signed in on</th><th class="actions"><span class="sr-only">Actions</span></th></tr></thead>
        <tbody>
          {#each users as user (user.username)}
            {@const self = user.username === session.user?.username}
            <tr>
              <td><strong>{user.username}</strong>{#if self} <span class="muted small">(you)</span>{/if}<div class="small muted">Added {parseTime(user.created_at)?.toLocaleDateString() ?? ''}</div></td>
              <td>{user.role === 'admin' ? 'Administrator' : 'Viewer'}</td>
              <td>
                {#if user.disabled}<Badge>Disabled</Badge>
                {:else if user.must_change_password}<Badge tone="warning">Must choose a password</Badge>
                {:else}<Badge tone="success">Active</Badge>{/if}
              </td>
              <td class="small">{user.active_sessions ? `${user.active_sessions} device${user.active_sessions === 1 ? '' : 's'}` : '—'}</td>
              <td class="actions">
                <Menu label={`Actions for ${user.username}`}>
                  {#if !self}
                    {#if user.role === 'admin'}<button onclick={() => setRole(user, 'viewer')}><Icon name="user" size={16} />Make viewer</button>
                    {:else}<button onclick={() => setRole(user, 'admin')}><Icon name="shield" size={16} />Make administrator</button>{/if}
                  {/if}
                  {#if !user.disabled}<button onclick={() => { resetFor = user.username; resetPassword = ''; resetOpen = true; }}><Icon name="key" size={16} />Reset password…</button>{/if}
                  {#if user.active_sessions}<button onclick={() => signOutEverywhere(user)}><Icon name="logout" size={16} />{self ? 'Sign out my other devices' : 'Sign out everywhere'}</button>{/if}
                  {#if !self}
                    <hr />
                    {#if user.disabled}<button onclick={() => setDisabled(user, false)}><Icon name="check" size={16} />Enable account</button>
                    {:else}<button class="danger" onclick={() => setDisabled(user, true)}><Icon name="x" size={16} />Disable account</button>{/if}
                  {/if}
                </Menu>
              </td>
            </tr>
          {/each}
        </tbody>
      </table>
    </div>
  {/if}
</section>

<Dialog bind:open={addOpen} title="Add a user" description="Give them a temporary password. They choose their own the first time they sign in.">
  <form id="add-user" class="stack" onsubmit={add}>
    <div class="field">
      <label class="label" for="new-username">Username</label>
      <input class="input" id="new-username" bind:value={newName} autocomplete="off" maxlength="64" required />
    </div>
    <div class="field">
      <label class="label" for="new-user-password">Temporary password</label>
      <input class="input" id="new-user-password" type="password" bind:value={newPassword} autocomplete="new-password" minlength="12" required />
      <span class="hint">At least 12 characters.</span>
    </div>
    <fieldset class="stack-sm plain">
      <legend class="label">Role</legend>
      <label class="choice"><input type="radio" name="role" value="viewer" bind:group={newRole} /><span class="choice-body"><span class="choice-title">Viewer</span><span class="choice-detail">Can see channels, the guide and tuners.</span></span></label>
      <label class="choice"><input type="radio" name="role" value="admin" bind:group={newRole} /><span class="choice-body"><span class="choice-title">Administrator</span><span class="choice-detail">Can also change settings, scan and manage users.</span></span></label>
    </fieldset>
    {#if addError}<p class="alert danger small"><Icon name="alert" />{addError}</p>{/if}
  </form>
  {#snippet footer()}
    <button class="btn" onclick={() => (addOpen = false)}>Cancel</button>
    <button class="btn btn-primary" form="add-user" disabled={busy}>Add user</button>
  {/snippet}
</Dialog>

<Dialog bind:open={resetOpen} title={`Reset ${resetFor}'s password`} description="They are signed out everywhere and must choose a new password when they next sign in." size="sm">
  <form id="reset-user" class="stack" onsubmit={reset}>
    <div class="field">
      <label class="label" for="reset-password">Temporary password</label>
      <input class="input" id="reset-password" type="password" bind:value={resetPassword} autocomplete="new-password" minlength="12" required />
      <span class="hint">At least 12 characters.</span>
    </div>
  </form>
  {#snippet footer()}
    <button class="btn" onclick={() => (resetOpen = false)}>Cancel</button>
    <button class="btn btn-primary" form="reset-user" disabled={busy || resetPassword.length < 12}>Reset password</button>
  {/snippet}
</Dialog>

<style>
  .plain {
    border: 0;
    padding: 0;
    margin: 0;
  }
</style>
