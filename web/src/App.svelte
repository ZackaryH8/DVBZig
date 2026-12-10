<script lang="ts">
  import Sidebar from './lib/layout/Sidebar.svelte';
  import Icon from './lib/ui/Icon.svelte';
  import Toasts from './lib/ui/Toasts.svelte';
  import ConfirmHost from './lib/ui/ConfirmHost.svelte';
  import SignIn from './lib/views/SignIn.svelte';
  import Home from './lib/views/Home.svelte';
  import Guide from './lib/views/Guide.svelte';
  import Channels from './lib/views/Channels.svelte';
  import Tuners from './lib/views/Tuners.svelte';
  import Settings from './lib/views/settings/Settings.svelte';
  import Setup from './lib/setup/Setup.svelte';
  import { issues } from './lib/health';
  import { navigate, route } from './lib/router.svelte';
  import { catalogue, config, live, startLive, stopLive } from './lib/stores/data.svelte';
  import { loadSession, session } from './lib/stores/session.svelte';
  import { startUpdateChecks, stopUpdateChecks } from './lib/stores/updates.svelte';
  import './lib/stores/theme.svelte';

  let menuOpen = $state(false);
  let started = false;
  let offeredSetup = false;

  void loadSession();

  const signedIn = $derived(session.user !== null && !session.user.must_change_password);

  $effect(() => {
    if (signedIn && !started) {
      started = true;
      void startLive();
      // Only administrators can act on a new release.
      if (session.user?.role === 'admin') startUpdateChecks();
    } else if (!signedIn && started) {
      started = false;
      stopLive();
      stopUpdateChecks();
    }
  });

  // An administrator arriving at an unconfigured server goes straight to the
  // setup steps, once; after that the Home checklist offers them.
  $effect(() => {
    if (!signedIn || offeredSetup || !config.settings || !catalogue.loaded) return;
    offeredSetup = true;
    const unconfigured = !config.settings.transmitter_site_one_key || catalogue.channels.length === 0;
    if (session.user?.role === 'admin' && unconfigured && route.section === 'home') navigate('setup');
  });

  const problems = $derived(
    issues({
      operations: live.operations,
      settings: config.settings,
      channels: catalogue.channels,
      epgSources: catalogue.epgSources,
      epg: live.epg,
      catalogueLoaded: catalogue.loaded,
      isAdmin: session.user?.role === 'admin',
    }),
  );

  const titles: Record<string, string> = { home: 'Home', guide: 'Guide', channels: 'Channels', tuners: 'DVB inputs', settings: 'Settings', setup: 'Set up' };
  $effect(() => {
    document.title = `${titles[route.section] ?? 'DVBZig'} · ${config.settings?.instance_name ?? 'DVBZig'}`;
  });
</script>

{#if !session.checked}
  <div class="splash" aria-busy="true"><span class="spinner"></span></div>
{:else if !signedIn}
  <SignIn />
{:else if route.section === 'setup'}
  <Setup />
{:else}
  <Sidebar bind:open={menuOpen} issueCount={problems.filter((item) => item.tone !== 'info').length} />
  <div class="main">
    <header class="mobile-bar">
      <button class="btn btn-ghost btn-icon" aria-label="Open menu" onclick={() => (menuOpen = true)}><Icon name="menu" /></button>
      <strong>DVBZig</strong>
      <span></span>
    </header>
    {#if live.failingSince}
      <div class="connection alert warning" role="alert">
        <Icon name="wifi-off" />
        <div>
          <div class="alert-title">Can't reach the DVBZig server</div>
          <div class="small">{live.lastUpdate ? `Showing information from ${live.lastUpdate.toLocaleTimeString()}.` : 'Waiting for the server.'} This page updates by itself when the connection returns.</div>
        </div>
      </div>
    {/if}
    <main id="content">
      {#if route.section === 'home'}
        <Home {problems} />
      {:else if route.section === 'guide'}
        <Guide />
      {:else if route.section === 'channels'}
        <Channels />
      {:else if route.section === 'tuners'}
        <Tuners />
      {:else if route.section === 'settings'}
        <Settings />
      {/if}
    </main>
  </div>
{/if}

<Toasts />
<ConfirmHost />

<style>
  .splash {
    min-height: 100vh;
    display: grid;
    place-items: center;
    color: var(--text-3);
  }
  .main {
    margin-left: var(--sidebar-w);
    min-height: 100vh;
  }
  main {
    max-width: 1240px;
    margin: 0 auto;
    padding: var(--space-6) var(--space-6) var(--space-7);
  }
  .connection {
    margin: var(--space-4) var(--space-6) 0;
  }
  .mobile-bar {
    display: none;
  }
  @media (max-width: 900px) {
    .main { margin-left: 0; }
    main { padding: var(--space-4) var(--space-4) var(--space-7); }
    .connection { margin: var(--space-3) var(--space-4) 0; }
    .mobile-bar {
      display: flex;
      align-items: center;
      justify-content: space-between;
      position: sticky;
      top: 0;
      z-index: 20;
      padding: var(--space-2) var(--space-3);
      background: var(--surface);
      border-bottom: 1px solid var(--border);
    }
  }
</style>
