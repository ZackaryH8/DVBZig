<script lang="ts">
  import Icon, { type IconName } from '../ui/Icon.svelte';
  import { href, route, type Section } from '../router.svelte';
  import { live, config } from '../stores/data.svelte';
  import { session, signOut } from '../stores/session.svelte';
  import { newerReleases, updates } from '../stores/updates.svelte';
  import { setTheme, theme, type ThemeChoice } from '../stores/theme.svelte';

  let { open = $bindable(false), issueCount = 0 }: { open?: boolean; issueCount?: number } = $props();

  const items: { section: Section; label: string; icon: IconName }[] = [
    { section: 'home', label: 'Home', icon: 'home' },
    { section: 'guide', label: 'Guide', icon: 'guide' },
    { section: 'channels', label: 'Channels', icon: 'channels' },
    { section: 'tuners', label: 'DVB inputs', icon: 'tuner' },
    { section: 'settings', label: 'Settings', icon: 'settings' },
  ];

  const watching = $derived(live.streams.length);
  const update = $derived(session.user?.role === 'admin' && updates.enabled ? newerReleases(live.metrics?.process.version)[0] : undefined);
  const tunersInUse = $derived(live.operations?.frontends.filter((item) => item.state === 'serving' || item.state === 'scanning').length ?? 0);
  const tunerTotal = $derived(live.operations?.frontends.filter((item) => item.present).length ?? 0);
  const themes: { value: ThemeChoice; label: string; icon: IconName }[] = [
    { value: 'system', label: 'System', icon: 'monitor' },
    { value: 'light', label: 'Light', icon: 'sun' },
    { value: 'dark', label: 'Dark', icon: 'moon' },
  ];
</script>

<aside class="sidebar" class:open aria-label="Main">
  <a class="brand" href={href('home')} onclick={() => (open = false)}>
    <span class="logo" aria-hidden="true"><Icon name="tuner" size={20} /></span>
    <span>
      <strong>DVBZig</strong>
      <small>{config.settings?.instance_name ?? 'Live TV server'}</small>
    </span>
  </a>

  <nav>
    {#each items as item}
      <a href={href(item.section)} class:active={route.section === item.section} aria-current={route.section === item.section ? 'page' : undefined} onclick={() => (open = false)}>
        <Icon name={item.icon} />
        <span class="grow">{item.label}</span>
        {#if item.section === 'home' && issueCount > 0}<span class="count warn" title="Things that need attention">{issueCount}</span>{/if}
        {#if item.section === 'tuners' && tunerTotal > 0}<span class="count" title="Tuners in use">{tunersInUse}/{tunerTotal}</span>{/if}
      </a>
    {/each}
  </nav>

  <div class="foot">
    {#if update}
      <a class="update" href={href('settings/updates')} onclick={() => (open = false)}><Icon name="download" size={16} /><span class="grow">Update available<small>DVBZig {update.version}</small></span></a>
    {/if}
    {#if session.user?.role === 'admin' && watching > 0}
      <a class="watching" href={href('home')}><span class="pulse"></span>{watching} watching now</a>
    {/if}
    <div class="themes" role="group" aria-label="Appearance">
      {#each themes as option}
        <button aria-pressed={theme.choice === option.value} title={`${option.label} theme`} onclick={() => setTheme(option.value)}><Icon name={option.icon} size={16} /><span class="sr-only">{option.label}</span></button>
      {/each}
    </div>
    <div class="user">
      <span class="avatar" aria-hidden="true">{session.user?.username.slice(0, 1).toUpperCase()}</span>
      <span class="grow">
        <strong>{session.user?.username}</strong>
        <small>{session.user?.role === 'admin' ? 'Administrator' : 'Viewer'}</small>
      </span>
      <a class="btn btn-ghost btn-icon btn-sm" href={href('settings/account')} title="Your account" onclick={() => (open = false)}><Icon name="user" size={16} /><span class="sr-only">Your account</span></a>
      <button class="btn btn-ghost btn-icon btn-sm" title="Sign out" onclick={() => void signOut()}><Icon name="logout" size={16} /><span class="sr-only">Sign out</span></button>
    </div>
  </div>
</aside>
{#if open}<button class="scrim" aria-label="Close menu" onclick={() => (open = false)}></button>{/if}

<style>
  .sidebar {
    position: fixed;
    inset: 0 auto 0 0;
    width: var(--sidebar-w);
    display: flex;
    flex-direction: column;
    gap: var(--space-4);
    padding: var(--space-4) var(--space-3);
    background: var(--surface);
    border-right: 1px solid var(--border);
    z-index: 40;
  }
  .brand {
    display: flex;
    align-items: center;
    gap: var(--space-3);
    padding: var(--space-2) var(--space-2);
    color: var(--text);
    text-decoration: none;
  }
  .brand strong { display: block; font-size: 1.05rem; }
  .brand small {
    display: block;
    color: var(--text-3);
    font-size: 0.8rem;
    max-width: 160px;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .logo {
    display: grid;
    place-items: center;
    width: 36px;
    height: 36px;
    border-radius: 10px;
    background: var(--accent);
    color: var(--on-accent);
  }
  nav {
    display: flex;
    flex-direction: column;
    gap: 2px;
  }
  nav a {
    display: flex;
    align-items: center;
    gap: var(--space-3);
    padding: 9px var(--space-3);
    border-radius: var(--radius);
    color: var(--text-2);
    font-weight: 550;
    text-decoration: none;
  }
  nav a:hover { background: var(--surface-2); color: var(--text); }
  nav a.active { background: var(--accent-soft); color: var(--accent-text); }
  .count {
    font-size: 0.74rem;
    font-weight: 650;
    padding: 1px 7px;
    border-radius: 999px;
    background: var(--surface-3);
    color: var(--text-2);
    font-variant-numeric: tabular-nums;
  }
  .count.warn { background: var(--warning-soft); color: var(--warning); }
  .foot {
    margin-top: auto;
    display: flex;
    flex-direction: column;
    gap: var(--space-3);
  }
  .watching {
    display: flex;
    align-items: center;
    gap: var(--space-2);
    padding: var(--space-2) var(--space-3);
    border-radius: var(--radius);
    background: var(--accent-soft);
    color: var(--accent-text);
    font-size: 0.86rem;
    font-weight: 600;
  }
  .update {
    display: flex;
    align-items: center;
    gap: var(--space-2);
    padding: var(--space-2) var(--space-3);
    border-radius: var(--radius);
    background: var(--success-soft);
    color: var(--success);
    font-size: 0.86rem;
    font-weight: 600;
    text-decoration: none;
  }
  .update small {
    display: block;
    font-weight: 500;
    opacity: 0.85;
  }
  .pulse {
    width: 8px;
    height: 8px;
    border-radius: 50%;
    background: var(--accent);
    box-shadow: 0 0 0 0 color-mix(in srgb, var(--accent) 60%, transparent);
    animation: pulse 2s infinite;
  }
  @keyframes pulse {
    70% { box-shadow: 0 0 0 7px transparent; }
  }
  .themes {
    display: flex;
    gap: 2px;
    padding: 3px;
    border-radius: var(--radius);
    background: var(--surface-2);
    border: 1px solid var(--border);
  }
  .themes button {
    flex: 1;
    display: grid;
    place-items: center;
    height: 28px;
    border: 0;
    border-radius: 7px;
    background: transparent;
    color: var(--text-3);
    cursor: pointer;
  }
  .themes button[aria-pressed='true'] { background: var(--surface); color: var(--text); box-shadow: var(--shadow-sm); }
  .user {
    display: flex;
    align-items: center;
    gap: var(--space-2);
    padding: var(--space-2);
    border-top: 1px solid var(--border);
    padding-top: var(--space-3);
  }
  .user strong { display: block; font-size: 0.9rem; overflow: hidden; text-overflow: ellipsis; }
  .user small { display: block; color: var(--text-3); font-size: 0.78rem; }
  .avatar {
    display: grid;
    place-items: center;
    width: 32px;
    height: 32px;
    border-radius: 50%;
    background: var(--surface-3);
    font-weight: 650;
    flex: 0 0 auto;
  }
  .scrim { display: none; }
  @media (max-width: 900px) {
    .sidebar {
      transform: translateX(-100%);
      transition: transform 180ms ease;
      box-shadow: var(--shadow-lg);
    }
    .sidebar.open { transform: none; }
    .scrim {
      display: block;
      position: fixed;
      inset: 0;
      z-index: 39;
      border: 0;
      background: var(--overlay);
    }
  }
</style>
