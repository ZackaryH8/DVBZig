<script lang="ts">
  import Icon from '../ui/Icon.svelte';
  import TransmitterPicker from './TransmitterPicker.svelte';
  import ScanPanel from './ScanPanel.svelte';
  import PlexPanel from './PlexPanel.svelte';
  import { navigate } from '../router.svelte';
  import { catalogue, config, live } from '../stores/data.svelte';

  type Step = 'transmitter' | 'scan' | 'plex';
  const steps: { id: Step; label: string }[] = [
    { id: 'transmitter', label: 'Your transmitter' },
    { id: 'scan', label: 'Find channels' },
    { id: 'plex', label: 'Connect Plex' },
  ];

  let step = $state<Step>(
    !config.settings?.transmitter_site_one_key ? 'transmitter' : catalogue.channels.length === 0 ? 'scan' : 'plex',
  );
  const index = $derived(steps.findIndex((item) => item.id === step));
  const scanDone = $derived(live.operations?.scan.status === 'complete' || catalogue.lineup.length > 0);
</script>

<div class="setup">
  <header class="top">
    <div class="brand"><span class="logo"><Icon name="tuner" size={18} /></span><strong>Set up DVBZig</strong></div>
    <a class="btn btn-ghost" href="#/home">{step === 'plex' ? 'Finish' : 'Skip for now'}</a>
  </header>

  <ol class="progress-steps" aria-label="Setup steps">
    {#each steps as item, position}
      <li class:current={item.id === step} class:done={position < index}>
        <button onclick={() => (step = item.id)} disabled={position > index && !(item.id === 'plex' && scanDone) && !(item.id === 'scan' && config.settings?.transmitter_site_one_key)}>
          <span class="number">{#if position < index}<Icon name="check" size={14} />{:else}{position + 1}{/if}</span>
          {item.label}
        </button>
      </li>
    {/each}
  </ol>

  <section class="card body">
    {#if step === 'transmitter'}
      <div class="stack-sm intro">
        <h1>Where are you?</h1>
        <p class="secondary">Freeview comes from a transmitter near you. Tell DVBZig which one, and it will know which frequencies to tune.</p>
      </div>
      <TransmitterPicker saveLabel="Continue" onSaved={() => (step = 'scan')} />
    {:else if step === 'scan'}
      <div class="stack-sm intro">
        <h1>Find your channels</h1>
        <p class="secondary">DVBZig will check each frequency and build your channel list.</p>
      </div>
      <ScanPanel />
      <div class="form-actions">
        <button class="btn btn-ghost" onclick={() => (step = 'transmitter')}><Icon name="chevron-left" size={16} />Back</button>
        <button class="btn btn-primary btn-lg" disabled={!scanDone} onclick={() => (step = 'plex')}>Continue<Icon name="chevron-right" size={16} /></button>
      </div>
    {:else}
      <div class="stack-sm intro">
        <h1>Watch in Plex</h1>
        <p class="secondary">DVBZig looks like an HDHomeRun tuner to Plex, so Plex can show live TV and record from your aerial.</p>
      </div>
      <PlexPanel waiting />
      <div class="form-actions">
        <button class="btn btn-ghost" onclick={() => (step = 'scan')}><Icon name="chevron-left" size={16} />Back</button>
        <button class="btn btn-primary btn-lg" onclick={() => navigate('home')}>Done</button>
      </div>
    {/if}
  </section>
  <p class="muted small foot">You can change all of this later in Settings.</p>
</div>

<style>
  .setup {
    max-width: 760px;
    margin: 0 auto;
    padding: var(--space-5) var(--space-4) var(--space-7);
  }
  .top {
    display: flex;
    justify-content: space-between;
    align-items: center;
    margin-bottom: var(--space-5);
  }
  .brand {
    display: flex;
    align-items: center;
    gap: var(--space-3);
  }
  .logo {
    display: grid;
    place-items: center;
    width: 32px;
    height: 32px;
    border-radius: 9px;
    background: var(--accent);
    color: var(--on-accent);
  }
  .progress-steps {
    list-style: none;
    margin: 0 0 var(--space-4);
    padding: 0;
    display: grid;
    grid-template-columns: repeat(3, 1fr);
    gap: var(--space-2);
  }
  .progress-steps button {
    width: 100%;
    display: flex;
    align-items: center;
    gap: var(--space-2);
    padding: var(--space-2) var(--space-3);
    border: 1px solid var(--border);
    border-radius: var(--radius);
    background: var(--surface);
    color: var(--text-3);
    font: inherit;
    font-size: 0.9rem;
    font-weight: 550;
    cursor: pointer;
    text-align: left;
  }
  .progress-steps button:disabled {
    cursor: default;
  }
  .progress-steps .current button {
    border-color: var(--accent);
    color: var(--text);
  }
  .progress-steps .done button {
    color: var(--text-2);
  }
  .number {
    display: grid;
    place-items: center;
    width: 22px;
    height: 22px;
    border-radius: 50%;
    background: var(--surface-3);
    font-size: 0.78rem;
    flex: 0 0 auto;
  }
  .current .number {
    background: var(--accent);
    color: var(--on-accent);
  }
  .done .number {
    background: var(--success);
    color: #fff;
  }
  .body {
    padding: var(--space-6);
    display: flex;
    flex-direction: column;
    gap: var(--space-5);
  }
  .intro h1 {
    font-size: 1.45rem;
  }
  .foot {
    text-align: center;
    margin-top: var(--space-4);
  }
  @media (max-width: 600px) {
    .body {
      padding: var(--space-4);
    }
    .progress-steps button {
      font-size: 0.8rem;
      padding: var(--space-2);
    }
  }
</style>
