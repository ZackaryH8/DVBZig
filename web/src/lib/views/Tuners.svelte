<script lang="ts">
  import PageHeader from '../ui/PageHeader.svelte';
  import TunersTab from './dvb/TunersTab.svelte';
  import MuxesTab from './dvb/MuxesTab.svelte';
  import ServicesTab from './dvb/ServicesTab.svelte';
  import ScanTab from './dvb/ScanTab.svelte';
  import { href, route } from '../router.svelte';
  import { catalogue, live } from '../stores/data.svelte';
  import { isAdmin } from '../stores/session.svelte';

  type Tab = 'tuners' | 'muxes' | 'services' | 'scan';
  const tabs = $derived<{ id: Tab; label: string; count?: number }[]>([
    { id: 'tuners', label: 'Tuners', count: live.operations?.frontends.length },
    { id: 'muxes', label: 'Muxes', count: catalogue.multiplexes.length },
    { id: 'services', label: 'Services', count: catalogue.channels.filter((c) => !c.is_stale).length },
    ...(isAdmin() ? [{ id: 'scan' as Tab, label: 'Scan' }] : []),
  ]);
  const tab = $derived<Tab>(tabs.some((t) => t.id === route.sub) ? (route.sub as Tab) : 'tuners');
  const scanning = $derived(live.operations?.scan.status === 'running');
</script>

<PageHeader title="DVB inputs" />

<nav class="tabs" aria-label="DVB inputs">
  {#each tabs as t (t.id)}
    <a href={href(t.id === 'tuners' ? 'tuners' : `tuners/${t.id}`)} class:active={tab === t.id} aria-current={tab === t.id ? 'page' : undefined}>
      {t.label}{#if t.count !== undefined}<span>{t.count}</span>{/if}{#if t.id === 'scan' && scanning}<span>running</span>{/if}
    </a>
  {/each}
</nav>

{#if tab === 'tuners'}
  <TunersTab />
{:else if tab === 'muxes'}
  <MuxesTab />
{:else if tab === 'services'}
  <ServicesTab />
{:else}
  <ScanTab />
{/if}
