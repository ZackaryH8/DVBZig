<script lang="ts">
  import Icon, { type IconName } from '../../ui/Icon.svelte';
  import { href, route, type SettingsSection } from '../../router.svelte';
  import { isAdmin } from '../../stores/session.svelte';
  import General from './General.svelte';
  import Transmitter from './Transmitter.svelte';
  import GuideData from './GuideData.svelte';
  import Plex from './Plex.svelte';
  import Users from './Users.svelte';
  import Account from './Account.svelte';
  import About from './About.svelte';
  import Logs from './Logs.svelte';
  import Backup from './Backup.svelte';
  import Updates from './Updates.svelte';

  const sections: { id: SettingsSection; label: string; icon: IconName; admin: boolean }[] = [
    { id: 'general', label: 'General', icon: 'settings', admin: true },
    { id: 'transmitter', label: 'Transmitter & channels', icon: 'tuner', admin: true },
    { id: 'guide', label: 'Guide', icon: 'guide', admin: true },
    { id: 'plex', label: 'Plex & apps', icon: 'link', admin: false },
    { id: 'users', label: 'Users', icon: 'users', admin: true },
    { id: 'backup', label: 'Backup & restore', icon: 'download', admin: true },
    { id: 'account', label: 'Your account', icon: 'user', admin: false },
    { id: 'logs', label: 'Logs', icon: 'list', admin: true },
    { id: 'updates', label: 'Updates', icon: 'download', admin: true },
    { id: 'about', label: 'About', icon: 'info', admin: false },
  ];
  const available = $derived(sections.filter((section) => !section.admin || isAdmin()));
  const current = $derived(available.find((section) => section.id === route.sub) ?? available[0]);
</script>

<header class="page-header">
  <div>
    <h1>Settings</h1>
  </div>
</header>

<div class="settings">
  <nav aria-label="Settings sections">
    {#each available as section (section.id)}
      <a href={href(`settings/${section.id}`)} class:active={current.id === section.id} aria-current={current.id === section.id ? 'page' : undefined}>
        <Icon name={section.icon} size={17} />{section.label}
      </a>
    {/each}
  </nav>
  <div class="content">
    {#if current.id === 'general'}<General />
    {:else if current.id === 'transmitter'}<Transmitter />
    {:else if current.id === 'guide'}<GuideData />
    {:else if current.id === 'plex'}<Plex />
    {:else if current.id === 'users'}<Users />
    {:else if current.id === 'backup'}<Backup />
    {:else if current.id === 'account'}<Account />
    {:else if current.id === 'logs'}<Logs />
    {:else if current.id === 'updates'}<Updates />
    {:else}<About />{/if}
  </div>
</div>

<style>
  .settings {
    display: grid;
    grid-template-columns: 220px minmax(0, 1fr);
    gap: var(--space-6);
    align-items: start;
  }
  nav {
    display: flex;
    flex-direction: column;
    gap: 2px;
    position: sticky;
    top: var(--space-5);
  }
  nav a {
    display: flex;
    align-items: center;
    gap: var(--space-2);
    padding: 8px var(--space-3);
    border-radius: var(--radius);
    color: var(--text-2);
    font-weight: 550;
    font-size: 0.93rem;
    text-decoration: none;
  }
  nav a:hover {
    background: var(--surface);
    color: var(--text);
  }
  nav a.active {
    background: var(--surface);
    color: var(--text);
    box-shadow: var(--shadow);
    border: 1px solid var(--border);
  }
  .content {
    display: flex;
    flex-direction: column;
    gap: var(--space-5);
    min-width: 0;
  }
  @media (max-width: 860px) {
    .settings {
      grid-template-columns: 1fr;
      gap: var(--space-4);
    }
    nav {
      position: static;
      flex-direction: row;
      overflow-x: auto;
      padding-bottom: var(--space-1);
    }
    nav a {
      white-space: nowrap;
    }
  }
</style>
