<script lang="ts">
  import Icon from '../ui/Icon.svelte';
  import CopyField from '../ui/CopyField.svelte';
  import { config, live } from '../stores/data.svelte';
  import { ago, discoveryProblem } from '../format';

  let { waiting = false }: { waiting?: boolean } = $props();

  const hd = $derived(live.operations?.hdhomerun ?? null);
  const host = window.location.host;
  const local = /^(localhost|127\.|\[::1\])/.test(window.location.hostname);
  const origin = window.location.origin;
  const since = Date.now() / 1000;
  const plexSeen = $derived(Boolean(hd?.last_request_at && (!waiting || hd.last_request_at >= since - 5)));
</script>

<div class="stack-lg">
  <ol class="steps">
    <li>
      <strong>Open Plex</strong> and go to <em>Settings → Live TV &amp; DVR → Set Up Plex DVR</em>.
    </li>
    <li>
      <strong>Plex should find “{config.settings?.instance_name ?? 'DVBZig'}”</strong> by itself. If it doesn't, choose
      <em>“Don't see your HDHomeRun device? Enter its network address manually”</em> and enter:
      <div class="address"><CopyField value={host} label="server address" /></div>
      {#if local}
        <p class="alert warning small"><Icon name="alert" />You opened this page as “{window.location.hostname}”. Plex on another device needs this computer's network address instead, for example <code>192.168.1.20:{window.location.port || '6565'}</code>.</p>
      {/if}
    </li>
    <li>
      <strong>Pick your channels and guide.</strong> When Plex asks for a programme guide, you can use Plex's own guide for your postcode, or DVBZig's guide from the broadcast:
      <div class="address"><CopyField value={`${origin}/xmltv.xml`} label="guide address" /></div>
    </li>
  </ol>

  <div class="status" class:ok={plexSeen}>
    {#if plexSeen && hd}
      <Icon name="check-circle" size={22} />
      <div>
        <strong>Plex has connected</strong>
        <p class="small muted">Last request from <span class="mono">{hd.last_client}</span> {ago(hd.last_request_at)}{hd.last_user_agent ? ` · ${hd.last_user_agent}` : ''}</p>
      </div>
    {:else if waiting}
      <span class="spinner"></span>
      <div>
        <strong>Waiting for Plex…</strong>
        <p class="small muted">This turns green as soon as Plex contacts DVBZig.</p>
      </div>
    {:else}
      <Icon name="info" size={22} />
      <div>
        <strong>No Plex server has connected yet</strong>
        <p class="small muted">Follow the steps above.</p>
      </div>
    {/if}
  </div>

  {#if hd && !hd.discovery_listening}
    <p class="alert info"><Icon name="info" /><span class="small">Automatic discovery is off because {discoveryProblem(hd.discovery_error)}, so enter the address manually in Plex. In Docker, discovery needs <code>network_mode: host</code>.</span></p>
  {/if}
  {#if hd && hd.rejected_total > 0}
    <p class="alert warning"><Icon name="alert" /><span class="small"><strong>{hd.last_rejected_client}</strong> was refused {ago(hd.last_rejected_at)} because it is outside the allowed networks (<code>{hd.trusted_networks}</code>). If that's your Plex server, add its network to <code>DVBZIG_TRUSTED_NETWORKS</code> and restart DVBZig.</span></p>
  {/if}
</div>

<style>
  .steps {
    margin: 0;
    padding-left: 1.3rem;
    display: flex;
    flex-direction: column;
    gap: var(--space-4);
  }
  .steps li {
    padding-left: var(--space-2);
    color: var(--text-2);
  }
  .steps strong {
    color: var(--text);
  }
  .steps em {
    font-style: normal;
    font-weight: 550;
    color: var(--text);
  }
  .address {
    margin-top: var(--space-2);
    max-width: 520px;
  }
  .address + :global(.alert) {
    margin-top: var(--space-2);
  }
  .status {
    display: flex;
    align-items: center;
    gap: var(--space-3);
    padding: var(--space-4);
    border-radius: var(--radius);
    border: 1px dashed var(--border-strong);
    color: var(--text-2);
  }
  .status.ok {
    border-style: solid;
    border-color: color-mix(in srgb, var(--success) 40%, transparent);
    background: var(--success-soft);
  }
  .status.ok > :global(.icon) {
    color: var(--success);
  }
  .status strong {
    color: var(--text);
  }
</style>
