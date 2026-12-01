<script lang="ts">
  import Icon from '../ui/Icon.svelte';
  import Badge from '../ui/Badge.svelte';
  import Dialog from '../ui/Dialog.svelte';
  import SignalMeter from '../ui/SignalMeter.svelte';
  import EmptyState from '../ui/EmptyState.svelte';
  import { api, ApiError, type LiveStreamSession } from '../api';
  import type { Issue } from '../health';
  import { href } from '../router.svelte';
  import { catalogue, config, live, refreshOperations, refreshStreams } from '../stores/data.svelte';
  import { isAdmin } from '../stores/session.svelte';
  import { toast, toastError } from '../stores/toasts.svelte';
  import { ago, bitrate, dateTime, duration, plural, tunerState, usedElsewhere } from '../format';

  let { problems }: { problems: Issue[] } = $props();

  const hd = $derived(live.operations?.hdhomerun ?? null);
  const frontends = $derived(live.operations?.frontends ?? []);
  const signals = $derived(live.metrics?.tuners.signals ?? []);
  const signalFor = (adapter: number, frontend: number) => signals.find((item) => item.adapter_index === adapter && item.frontend_index === frontend) ?? null;
  const programmes = $derived(catalogue.epgSources.reduce((total, source) => total + source.programme_count, 0));
  const lastGuide = $derived(catalogue.epgSources.map((source) => source.last_success_at).filter(Boolean).sort().at(-1) ?? '');

  const setupSteps = $derived([
    { done: Boolean(config.settings?.transmitter_site_one_key), label: 'Choose your transmitter' },
    { done: catalogue.lineup.length > 0, label: 'Find channels' },
    { done: Boolean(hd?.last_request_at), label: 'Connect Plex' },
  ]);
  const setupDone = $derived(setupSteps.every((item) => item.done));

  function clientName(agent: string) {
    if (/plex/i.test(agent)) return 'Plex';
    if (/vlc/i.test(agent)) return 'VLC';
    if (/kodi/i.test(agent)) return 'Kodi';
    if (/jellyfin/i.test(agent)) return 'Jellyfin';
    if (/ffmpeg|lavf/i.test(agent)) return 'FFmpeg';
    if (/channels/i.test(agent)) return 'Channels';
    if (/mozilla/i.test(agent)) return 'Web browser';
    return agent.split(/[/ ]/)[0] || 'Unknown app';
  }

  let ending = $state<number[]>([]);

  const appName = (stream: LiveStreamSession) => (stream.can_message ? 'DVBZig TV' : clientName(stream.user_agent));
  const viewerOf = (stream: LiveStreamSession) => `${appName(stream)} on ${stream.client_ip.replace(/:\d+$/, '')}`;

  let endOpen = $state(false);
  let endTarget = $state<LiveStreamSession | null>(null);
  let endMessage = $state('');

  function askToEnd(stream: LiveStreamSession) {
    endTarget = stream;
    endMessage = '';
    endOpen = true;
  }

  async function endStream(stream: LiveStreamSession, message: string) {
    endOpen = false;
    const viewer = viewerOf(stream);
    ending = [...ending, stream.id];
    try {
      await api.endStream(stream.id, message);
      toast(`Ended ${stream.channel_name} for ${viewer}.`);
    } catch (err) {
      // Someone who stopped watching in the meantime is not a failure.
      if (err instanceof ApiError && err.status === 404) toast('That stream had already ended.', 'neutral');
      else toastError(err, 'The stream could not be ended.');
    } finally {
      await Promise.all([refreshStreams(), refreshOperations()]);
      ending = ending.filter((id) => id !== stream.id);
    }
  }

  const hour = new Date().getHours();
  const greeting = hour < 12 ? 'Good morning' : hour < 18 ? 'Good afternoon' : 'Good evening';
</script>

<header class="page-header">
  <div>
    <h1>{greeting}</h1>
    <p>{config.settings?.instance_name ?? 'DVBZig'} at a glance.</p>
  </div>
</header>

<div class="stack-lg">
  {#if isAdmin() && !setupDone}
    <section class="card setup">
      <div class="card-body spread">
        <div class="stack-sm">
          <h2>Finish setting up</h2>
          <ol class="checklist">
            {#each setupSteps as item}
              <li class:done={item.done}><span class="mark">{#if item.done}<Icon name="check" size={13} />{/if}</span>{item.label}</li>
            {/each}
          </ol>
        </div>
        <a class="btn btn-primary btn-lg" href={href('setup')}>Continue setup<Icon name="chevron-right" size={16} /></a>
      </div>
    </section>
  {/if}

  {#if problems.length}
    <section class="stack-sm" aria-label="Needs attention">
      {#each problems as item (item.id)}
        <div class="alert {item.tone}">
          <Icon name={item.tone === 'info' ? 'info' : 'alert'} />
          <div class="grow">
            <div class="alert-title">{item.title}</div>
            <div class="small secondary">{item.detail}</div>
          </div>
          {#if item.action}<a class="btn btn-sm" href={href(item.action.href)}>{item.action.label}</a>{/if}
        </div>
      {/each}
    </section>
  {:else if live.operations}
    <div class="all-good"><Icon name="check-circle" /> Everything is working.</div>
  {/if}

  <div class="layout">
    <section class="card">
      <div class="card-header">
        <div>
          <h2>Watching now</h2>
          <p>Live streams to Plex and other apps.</p>
        </div>
        {#if live.streams.length}<Badge tone="accent" dot>{live.streams.length} live</Badge>{/if}
      </div>
      {#if !isAdmin()}
        <div class="card-body"><p class="muted">Only administrators can see who is watching.</p></div>
      {:else if live.streams.length === 0}
        <EmptyState icon="play" title="Nobody is watching" description="When Plex or another app opens a channel, it appears here." />
      {:else}
        <ul class="streams">
          {#each live.streams as stream (stream.id)}
            <li>
              <div class="grow">
                <div class="row-tight"><strong>{stream.channel_name}</strong>{#if stream.continuity_errors > 50}<Badge tone="warning" title="Packets were lost before reaching this viewer, usually because of a weak signal">Breaking up</Badge>{/if}</div>
                {#if stream.served_by}<div class="small muted" title="The channel could not be tuned directly, so DVBZig used a stand-in">Via {stream.served_by}</div>{/if}
                <div class="small muted">{appName(stream)} on <span class="mono">{stream.client_ip.replace(/:\d+$/, '')}</span> · Tuner {stream.adapter_index + 1}</div>
              </div>
              <div class="numbers small muted tabular">
                <span>{duration(stream.duration_seconds)}</span>
                <span>{bitrate(stream.bytes_sent, stream.duration_seconds)}</span>
              </div>
              <button class="btn btn-sm btn-danger" disabled={ending.includes(stream.id)} aria-label={`End ${stream.channel_name}`} onclick={() => askToEnd(stream)}>{#if ending.includes(stream.id)}<span class="spinner"></span>{/if}End</button>
            </li>
          {/each}
        </ul>
      {/if}
    </section>

    <section class="card">
      <div class="card-header">
        <div>
          <h2>Tuners</h2>
          <p>Each tuner receives one multiplex — a group of channels — at a time.</p>
        </div>
        <a class="btn btn-ghost btn-sm" href={href('tuners')}>Details<Icon name="chevron-right" size={15} /></a>
      </div>
      {#if frontends.length === 0}
        <EmptyState icon="tuner" title={live.operations ? 'No tuners found' : 'Loading…'} description={live.operations ? 'Plug in a DVB-T/T2 USB tuner. DVBZig picks it up automatically.' : ''} />
      {:else}
        <ul class="tuners">
          {#each frontends as frontend (`${frontend.adapter_index}:${frontend.frontend_index}`)}
            {@const state = frontend.in_use_elsewhere ? usedElsewhere : tunerState(frontend.state)}
            {@const watched = frontend.mux?.services.filter((service) => service.active_clients > 0) ?? []}
            <li>
              <div class="grow">
                <div class="row-tight"><strong>Tuner {frontend.adapter_index + 1}</strong><Badge tone={state.tone}>{state.label}</Badge></div>
                <div class="small muted">
                  {#if watched.length}{watched.map((service) => service.name).join(', ')}
                  {:else if frontend.mux}{frontend.mux.name || 'Tuned'}
                  {:else if frontend.state !== 'idle'}{state.description}{/if}
                </div>
              </div>
              {#if frontend.present && frontend.state !== 'idle' && frontend.state !== 'disabled'}<SignalMeter signal={signalFor(frontend.adapter_index, frontend.frontend_index)} compact />{/if}
            </li>
          {/each}
        </ul>
      {/if}
    </section>
  </div>

  <div class="grid-3">
    <a class="card tile" href={href('channels')}>
      <span class="tile-icon"><Icon name="channels" /></span>
      <span class="grow">
        <strong>{catalogue.lineup.length} channels</strong>
        <span class="small muted">{catalogue.lineup.filter((entry) => entry.variant_count > 1).length ? `${catalogue.lineup.filter((entry) => entry.variant_count > 1).length} with a choice of region` : 'Ready for Plex and apps'}</span>
      </span>
      <Icon name="chevron-right" size={16} />
    </a>
    <a class="card tile" href={href('guide')}>
      <span class="tile-icon"><Icon name="guide" /></span>
      <span class="grow">
        <strong>{programmes ? `${programmes.toLocaleString()} programmes` : 'No guide yet'}</strong>
        <span class="small muted">
          {#if live.epg?.status === 'running'}Updating now…
          {:else if lastGuide}Updated {ago(lastGuide)}{live.epg?.schedule.next_refresh_at ? ` · next ${dateTime(live.epg.schedule.next_refresh_at)}` : ''}
          {:else}Collected from the broadcast{/if}
        </span>
      </span>
      <Icon name="chevron-right" size={16} />
    </a>
    <a class="card tile" href={href('settings/plex')}>
      <span class="tile-icon"><Icon name="link" /></span>
      <span class="grow">
        <strong>{hd?.last_request_at ? 'Plex connected' : 'Plex not connected yet'}</strong>
        <span class="small muted">{hd?.last_request_at ? `Last contact ${ago(hd.last_request_at)}` : 'Add DVBZig as a tuner in Plex'}</span>
      </span>
      <Icon name="chevron-right" size={16} />
    </a>
  </div>
</div>

<Dialog bind:open={endOpen} title={`End ${endTarget?.channel_name ?? 'stream'}?`} size="sm">
  {#if endTarget}
    <div class="stack">
      <p class="secondary">
        This stops it for {viewerOf(endTarget)}.
        {#if endTarget.can_message}They can start it again.{:else}If it is being recorded there, the recording is cut short. The app can open the channel again.{/if}
      </p>
      {#if endTarget.can_message}
        <label class="field">
          <span class="label">Message on their TV (optional)</span>
          <input class="input" bind:value={endMessage} maxlength="120" placeholder="An administrator ended this stream." />
        </label>
      {/if}
    </div>
  {/if}
  {#snippet footer()}
    <button class="btn" onclick={() => (endOpen = false)}>Cancel</button>
    <button class="btn btn-danger solid" onclick={() => endTarget && endStream(endTarget, endMessage)}>End stream</button>
  {/snippet}
</Dialog>

<style>
  .setup {
    border-color: color-mix(in srgb, var(--accent) 35%, var(--border));
    background: linear-gradient(135deg, var(--accent-soft), var(--surface) 60%);
  }
  .checklist {
    list-style: none;
    padding: 0;
    margin: 0;
    display: flex;
    gap: var(--space-4);
    flex-wrap: wrap;
    color: var(--text-2);
    font-size: 0.92rem;
  }
  .checklist li {
    display: flex;
    align-items: center;
    gap: var(--space-2);
  }
  .checklist li.done {
    color: var(--text-3);
    text-decoration: line-through;
  }
  .mark {
    display: grid;
    place-items: center;
    width: 18px;
    height: 18px;
    border-radius: 50%;
    border: 1.5px solid var(--border-strong);
  }
  .done .mark {
    background: var(--success);
    border-color: var(--success);
    color: #fff;
  }
  .all-good {
    display: flex;
    align-items: center;
    gap: var(--space-2);
    color: var(--success);
    font-weight: 600;
  }
  .layout {
    display: grid;
    grid-template-columns: minmax(0, 3fr) minmax(0, 2fr);
    gap: var(--space-4);
    align-items: start;
  }
  @media (max-width: 1080px) {
    .layout {
      grid-template-columns: 1fr;
    }
  }
  .streams,
  .tuners {
    list-style: none;
    margin: 0;
    padding: 0;
  }
  .streams li,
  .tuners li {
    display: flex;
    align-items: center;
    gap: var(--space-4);
    padding: var(--space-3) var(--space-5);
    border-bottom: 1px solid var(--border);
  }
  .streams li:last-child,
  .tuners li:last-child {
    border-bottom: 0;
  }
  .numbers {
    display: flex;
    flex-direction: column;
    align-items: flex-end;
  }
  .tile {
    display: flex;
    align-items: center;
    gap: var(--space-3);
    padding: var(--space-4);
    color: var(--text);
    text-decoration: none;
  }
  .tile:hover {
    border-color: var(--border-strong);
    text-decoration: none;
  }
  .tile > :global(.icon:last-child) {
    color: var(--text-3);
  }
  .tile strong,
  .tile span.small {
    display: block;
  }
  .tile-icon {
    display: grid;
    place-items: center;
    width: 40px;
    height: 40px;
    border-radius: 10px;
    background: var(--accent-soft);
    color: var(--accent-text);
    flex: 0 0 auto;
  }
</style>
