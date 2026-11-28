<script lang="ts">
  import { api } from '../../api';
  import Icon from '../../ui/Icon.svelte';
  import { config, live } from '../../stores/data.svelte';
  import { isAdmin } from '../../stores/session.svelte';
  import { toast, toastError } from '../../stores/toasts.svelte';
  import { copyText, duration } from '../../format';

  const metrics = $derived(live.metrics);
  const runtime = $derived(config.settings?.runtime ?? null);

  /// A report to paste into a bug report: versions, hardware, tuner states
  /// and configuration, with client addresses left out.
  async function copyDiagnostics() {
    try {
      const [adapters, operations] = await Promise.all([api.adapters(), api.operations()]);
      const report = {
        generated_at: new Date().toISOString(),
        version: metrics?.process.version,
        uptime_seconds: metrics?.process.uptime_seconds,
        browser: navigator.userAgent,
        runtime: runtime ? { http_port: runtime.http_port, cookie_secure: runtime.cookie_secure, tuner_linger_seconds: runtime.tuner_linger_seconds } : null,
        adapters: adapters.adapters.map((adapter) => ({
          index: adapter.index,
          nodes: adapter.nodes,
          frontends: adapter.frontends.map((frontend) => ({
            name: frontend.name,
            delivery_systems: frontend.delivery_systems,
            dvb_api: frontend.dvb_api_version,
            usb: `${frontend.usb.vendor_id}:${frontend.usb.product_id} ${frontend.usb.manufacturer} ${frontend.usb.product}`.trim(),
          })),
        })),
        tuners: operations.frontends.map((frontend) => ({ adapter: frontend.adapter_index, frontend: frontend.frontend_index, state: frontend.state, mux: frontend.mux?.name, error: frontend.error })),
        signals: metrics?.tuners.signals,
        scan: operations.scan,
        discovery: { listening: operations.hdhomerun.discovery_listening, error: operations.hdhomerun.discovery_error, refused: operations.hdhomerun.rejected_total },
        catalogue: metrics?.catalogue,
      };
      await copyText('```json\n' + JSON.stringify(report, null, 2) + '\n```');
      toast('Diagnostic report copied. Paste it into your bug report.', 'accent');
    } catch (err) {
      toastError(err);
    }
  }
</script>

<section class="card">
  <div class="card-header"><div><h2>About DVBZig</h2><p>A self-hosted live TV server for UK Freeview, with an HDHomeRun-compatible interface for Plex.</p></div></div>
  <div class="card-body stack">
    <dl class="facts">
      <dt>Version</dt><dd>{metrics?.process.version ?? '—'}</dd>
      <dt>Running for</dt><dd>{metrics ? duration(metrics.process.uptime_seconds) : '—'}</dd>
      <dt>Requests served</dt><dd>{metrics?.http.requests_total.toLocaleString() ?? '—'}</dd>
      <dt>Tuners</dt><dd>{metrics ? `${metrics.tuners.frontends} detected · ${metrics.tuners.active} in use` : '—'}</dd>
      <dt>Catalogue</dt><dd>{metrics ? `${metrics.catalogue.channels} services on ${metrics.catalogue.multiplexes} multiplexes · ${metrics.catalogue.epg_programmes.toLocaleString()} programmes` : '—'}</dd>
      {#if runtime}
        <dt>Data folder</dt><dd><code>{runtime.data_dir}</code></dd>
        <dt>Web port</dt><dd>{runtime.http_port}</dd>
        <dt>Sign-in cookies</dt><dd>{runtime.cookie_secure ? 'HTTPS only' : 'Plain HTTP (local network)'}</dd>
        <dt>Tuner linger</dt><dd>{runtime.tuner_linger_seconds} seconds after the last viewer</dd>
      {/if}
    </dl>
    {#if isAdmin()}
      <div class="row">
        <button class="btn" onclick={copyDiagnostics}><Icon name="copy" size={16} />Copy diagnostic report</button>
        <span class="hint">For bug reports. Client addresses are left out.</span>
      </div>
    {/if}
  </div>
</section>
