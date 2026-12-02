<script lang="ts">
  import Icon from '../../ui/Icon.svelte';
  import CopyField from '../../ui/CopyField.svelte';
  import { config, live } from '../../stores/data.svelte';
  import { copyText } from '../../format';
  import { toast } from '../../stores/toasts.svelte';
  import { checkForUpdates, newerReleases, releaseFor, releasesPage, setUpdateChecks, updates, type Release } from '../../stores/updates.svelte';
  import { renderMarkdown } from '../../markdown';

  const current = $derived(live.metrics?.process.version);
  const newer = $derived(newerReleases(current));
  const installed = $derived(releaseFor(current));
  const earlier = $derived(updates.releases.filter((release) => !newer.includes(release) && release !== installed));

  /// Unknown before settings load: assume the image, the common case.
  const install = $derived(config.settings?.runtime?.install ?? 'docker');
  const sourceSteps = (version: string, restart: boolean) =>
    [
      'cd dvbzig   # your copy of the repository',
      `git fetch --tags && git checkout v${version}`,
      'zig build -Doptimize=ReleaseSafe && zig build wasm',
      '(cd web && npm ci && npm run build)',
      'sudo install -m 0755 zig-out/bin/dvbzig /usr/local/bin/dvbzig',
      'sudo rm -rf /usr/share/dvbzig/web && sudo cp -r web/dist /usr/share/dvbzig/web',
      ...(restart ? ['sudo systemctl restart dvbzig'] : []),
    ].join('\n');

  async function copySteps(text: string) {
    await copyText(text);
    toast('Copied.');
  }

  const date = (iso: string) => (iso ? new Date(iso).toLocaleDateString(undefined, { day: 'numeric', month: 'long', year: 'numeric' }) : '');
  const checked = $derived(updates.checkedAt ? new Date(updates.checkedAt).toLocaleString(undefined, { dateStyle: 'medium', timeStyle: 'short' }) : null);
</script>

{#snippet notes(release: Release)}
  <div class="release-head">
    <h3>{release.name}</h3>
    <span class="muted small">{date(release.publishedAt)}</span>
    <a class="small" href={release.url} target="_blank" rel="noopener noreferrer">On GitHub <Icon name="external" size={13} /></a>
  </div>
  <div class="notes">{@html renderMarkdown(release.notes)}</div>
{/snippet}

<section class="card">
  <div class="card-header"><div><h2>Updates</h2><p>New versions of DVBZig and what changed in them.</p></div></div>
  <div class="card-body stack">
    {#if !updates.enabled}
      <p class="small">Update checks are off in this browser.</p>
    {:else if newer.length > 0}
      <div class="alert info">
        <Icon name="download" />
        <div class="stack-sm banner-body">
          <strong>DVBZig {newer[0].version} is available. This server runs {current}.</strong>
          {#if install === 'docker'}
            <span class="small">DVBZig runs in Docker here, so Docker replaces it with the new image; it can't update itself from inside its container. In the folder that holds your compose file:</span>
            <CopyField value="docker compose pull && docker compose up -d" />
            <span class="small">
              If you cloned the repository, run <code>git pull</code> there first to get the newer compose file. If <code>.env</code> pins
              <code>DVBZIG_VERSION</code>, or your compose file pins an image tag, change it to <code>{newer[0].version}</code> first.
            </span>
          {:else}
            <span class="small">
              {install === 'systemd' ? 'DVBZig runs as a systemd service here, built from source.' : 'DVBZig was built from source here.'}
              Rebuild it from the new release and install it again:
            </span>
            <div class="steps">
              <pre><code>{sourceSteps(newer[0].version, install === 'systemd')}</code></pre>
              <button class="btn btn-sm" onclick={() => void copySteps(sourceSteps(newer[0].version, install === 'systemd'))}><Icon name="copy" size={14} />Copy</button>
            </div>
            {#if install !== 'systemd'}<span class="small">Then restart DVBZig however you run it.</span>{/if}
          {/if}
          <span class="small">Check the notes below for anything to do before upgrading.</span>
        </div>
      </div>
    {:else if current && updates.checkedAt}
      <p class="row-tight"><Icon name="check" size={18} />DVBZig {current} is the newest release.</p>
    {/if}
    {#if updates.error}<p class="alert warning small"><Icon name="alert" />{updates.error}</p>{/if}

    <div class="row">
      {#if updates.enabled}
        <button class="btn" onclick={() => void checkForUpdates(true)} disabled={updates.checking}>
          <Icon name="refresh" size={16} />{updates.checking ? 'Checking…' : 'Check now'}
        </button>
        {#if checked}<span class="hint">Last checked {checked}</span>{/if}
      {/if}
    </div>
    <label class="check">
      <input type="checkbox" checked={updates.enabled} onchange={(event) => setUpdateChecks(event.currentTarget.checked)} />
      Check GitHub for new releases
    </label>
    <p class="hint">Your browser asks GitHub for the release list every few hours while the console is open. DVBZig sends nothing about your server.</p>
  </div>
</section>

{#if newer.length > 0}
  <section class="card">
    <div class="card-header"><div><h2>What's new since {current}</h2></div></div>
    <div class="card-body stack-lg">
      {#each newer as release (release.version)}
        <article>{@render notes(release)}</article>
      {/each}
    </div>
  </section>
{/if}

{#if installed}
  <section class="card">
    <div class="card-header"><div><h2>This version</h2></div></div>
    <div class="card-body"><article>{@render notes(installed)}</article></div>
  </section>
{/if}

{#if earlier.length > 0}
  <section class="card">
    <details>
      <summary class="card-header"><div><h2>Earlier releases</h2><p>{earlier.length} more</p></div></summary>
      <div class="card-body stack-lg">
        {#each earlier as release (release.version)}
          <article>{@render notes(release)}</article>
        {/each}
      </div>
    </details>
  </section>
{/if}

{#if updates.enabled && updates.releases.length === 0 && !updates.checking}
  <p class="hint">Release notes appear here once this browser has reached GitHub. They are also at <a href={releasesPage} target="_blank" rel="noopener noreferrer">{releasesPage}</a>.</p>
{/if}

<style>
  .banner-body {
    flex: 1;
    min-width: 0;
  }
  .steps {
    display: flex;
    gap: var(--space-2);
    align-items: flex-start;
  }
  .steps pre {
    flex: 1;
    min-width: 0;
    margin: 0;
    overflow-x: auto;
    background: var(--surface-2);
    border: 1px solid var(--border);
    border-radius: var(--radius);
    padding: var(--space-2) var(--space-3);
    font-size: 0.84rem;
  }
  .steps pre code {
    background: none;
    border: 0;
    padding: 0;
  }
  .release-head {
    display: flex;
    align-items: baseline;
    gap: var(--space-3);
    flex-wrap: wrap;
    margin-bottom: var(--space-2);
  }
  .release-head a {
    margin-left: auto;
    display: inline-flex;
    align-items: center;
    gap: 4px;
  }
  article + article {
    border-top: 1px solid var(--border);
    padding-top: var(--space-5);
  }
  summary {
    cursor: pointer;
    list-style: none;
  }
  summary::-webkit-details-marker {
    display: none;
  }
  .notes {
    font-size: 0.93rem;
    line-height: 1.55;
    overflow-wrap: anywhere;
  }
  .notes :global(h4),
  .notes :global(h5) {
    font-size: 0.95rem;
    margin: var(--space-4) 0 var(--space-2);
  }
  .notes :global(p) {
    margin: 0 0 var(--space-3);
  }
  .notes :global(ul),
  .notes :global(ol) {
    margin: 0 0 var(--space-3);
    padding-left: 1.3em;
  }
  .notes :global(li + li) {
    margin-top: 4px;
  }
  .notes :global(pre code) {
    background: none;
    border: 0;
    padding: 0;
  }
  .notes :global(pre) {
    background: var(--surface-2, var(--surface));
    border: 1px solid var(--border);
    border-radius: var(--radius);
    padding: var(--space-2) var(--space-3);
    overflow-x: auto;
    margin: 0 0 var(--space-3);
  }
</style>
