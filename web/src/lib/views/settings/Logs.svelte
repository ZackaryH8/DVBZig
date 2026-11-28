<script lang="ts">
  import { tick } from 'svelte';
  import { api, logLevels, type LogEntry, type LogLevel, type LogLevelSettings } from '../../api';
  import Icon from '../../ui/Icon.svelte';
  import CopyField from '../../ui/CopyField.svelte';
  import EmptyState from '../../ui/EmptyState.svelte';
  import { toast, toastError } from '../../stores/toasts.svelte';
  import { copyText } from '../../format';

  /// What each scope covers, in the words the configuration docs use.
  const areas: Record<string, string> = {
    main: 'Startup and shutdown',
    config: 'Checking settings at startup',
    http: 'Web requests (Debug lists every one)',
    auth: 'Sign-ins and account changes',
    stream: 'Live streams: who watched what, and why each ended',
    mux: 'Tuning, sharing multiplexes, keep-ready tuners',
    dvb: 'Tuner hardware found at startup',
    devices: 'Tuners plugged in or removed, signal history',
    scan: 'Channel scans',
    epg: 'Guide updates and their schedule',
    discovery: 'Plex finding DVBZig on the network',
    db: 'The database',
    app: 'Everything else, including Plex getting in touch',
    httpz: 'Bundled HTTP library',
    websocket: 'Bundled HTTP library',
    default: 'Other messages',
  };
  /// Scopes that belong to libraries rather than to DVBZig, listed last.
  const libraryScopes = ['default', 'httpz', 'websocket'];
  const levelLabels: Record<LogLevel, string> = { error: 'Errors', warn: 'Warnings', info: 'Info', debug: 'Debug' };
  const levelText: Record<LogLevel, string> = { error: 'ERROR', warn: 'WARN', info: 'INFO', debug: 'DEBUG' };

  /// The console keeps at most this many lines however long it follows.
  const maxLines = 3000;
  const pollMs = 2000;

  // ---- viewer ---------------------------------------------------------------

  let lines = $state<LogEntry[]>([]);
  let latest = 0;
  let capacity = $state(4096);
  let loading = $state(true);
  let failed = $state('');
  let following = $state(true);
  let minLevel = $state<LogLevel>('debug');
  let scope = $state('');
  let search = $state('');
  let query = $state('');
  let viewport = $state<HTMLElement | null>(null);
  /// Whether the view is scrolled to the newest line, so new lines keep it
  /// there; someone reading further up is not dragged away.
  let pinned = $state(true);
  let generation = 0;

  async function load(reset: boolean) {
    const mine = reset ? ++generation : generation;
    try {
      const page = await api.logs({ after: reset ? 0 : latest, limit: reset ? 1000 : 500, level: minLevel, scope, q: query });
      if (mine !== generation) return; // the filters changed while this was in flight
      failed = '';
      capacity = page.capacity;
      latest = page.latest;
      if (reset) {
        lines = page.entries;
        pinned = true;
      } else if (page.entries.length > 0 || page.missed) {
        const next = page.missed && lines.length > 0 ? [...lines, gapMarker(page.entries[0]?.seq ?? latest)] : [...lines];
        next.push(...page.entries);
        lines = next.length > maxLines ? next.slice(next.length - maxLines) : next;
      } else {
        return;
      }
      await tick();
      if (pinned && viewport) viewport.scrollTop = viewport.scrollHeight;
    } catch (err) {
      if (mine === generation) failed = err instanceof Error ? err.message : 'The log could not be loaded.';
    } finally {
      if (mine === generation) loading = false;
    }
  }

  /// A row standing in for lines that scrolled out of the server's buffer
  /// between two polls.
  function gapMarker(beforeSeq: number): LogEntry {
    return { seq: beforeSeq - 0.5, time_ms: Date.now(), level: 'warn', scope: '', message: 'Some lines arrived faster than the console could fetch them and were skipped here. The server log has them all.' };
  }

  // Reload from scratch whenever a filter changes.
  $effect(() => {
    void minLevel;
    void scope;
    void query;
    loading = true;
    load(true);
  });

  // Follow new lines while the page is visible.
  $effect(() => {
    if (!following) return;
    const timer = setInterval(() => {
      if (document.visibilityState === 'visible') load(false);
    }, pollMs);
    return () => clearInterval(timer);
  });

  let searchTimer: ReturnType<typeof setTimeout> | undefined;
  function onSearch() {
    clearTimeout(searchTimer);
    searchTimer = setTimeout(() => (query = search.trim()), 300);
  }

  function onScroll() {
    if (!viewport) return;
    pinned = viewport.scrollHeight - viewport.scrollTop - viewport.clientHeight < 24;
  }

  function jumpToNewest() {
    pinned = true;
    if (viewport) viewport.scrollTop = viewport.scrollHeight;
  }

  const pad = (value: number, width = 2) => String(value).padStart(width, '0');

  function clock(ms: number): string {
    const date = new Date(ms);
    return `${pad(date.getHours())}:${pad(date.getMinutes())}:${pad(date.getSeconds())}.${pad(date.getMilliseconds(), 3)}`;
  }

  function day(ms: number): string {
    const date = new Date(ms);
    const today = new Date();
    if (date.toDateString() === today.toDateString()) return '';
    return date.toLocaleDateString(undefined, { day: 'numeric', month: 'short' });
  }

  function fullTime(ms: number): string {
    const date = new Date(ms);
    return `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())} ${clock(ms)}`;
  }

  /// The same layout as the server's text log, so a pasted excerpt reads the
  /// same wherever it came from.
  function asText(entries: LogEntry[]): string {
    return entries
      .filter((entry) => entry.scope !== '')
      .map((entry) => `${fullTime(entry.time_ms)} ${levelText[entry.level].padEnd(5)} ${entry.scope.padEnd(9)} ${entry.message}${entry.truncated ? ' …' : ''}`)
      .join('\n');
  }

  async function copyLines() {
    if (lines.length === 0) return;
    await copyText('```\n' + asText(lines) + '\n```');
    toast(`Copied ${lines.length.toLocaleString()} lines. Paste them into your bug report.`, 'accent');
  }

  function download() {
    if (lines.length === 0) return;
    const blob = new Blob([asText(lines) + '\n'], { type: 'text/plain' });
    const url = URL.createObjectURL(blob);
    const now = new Date();
    const link = document.createElement('a');
    link.href = url;
    link.download = `dvbzig-log-${now.getFullYear()}${pad(now.getMonth() + 1)}${pad(now.getDate())}-${pad(now.getHours())}${pad(now.getMinutes())}.txt`;
    link.click();
    URL.revokeObjectURL(url);
  }

  const filtered = $derived(minLevel !== 'debug' || scope !== '' || query !== '');

  function clearFilters() {
    minLevel = 'debug';
    scope = '';
    search = '';
    query = '';
  }

  // ---- levels ---------------------------------------------------------------

  let levels = $state<LogLevelSettings | null>(null);
  let saving = $state(false);
  let showAreas = $state(false);

  async function loadLevels() {
    try {
      levels = await api.logLevels();
      if (levels.scopes.some((item) => item.level !== null)) showAreas = true;
    } catch (err) {
      toastError(err, 'The log levels could not be loaded.');
    }
  }
  loadLevels();

  async function saveLevels(defaultLevel: LogLevel, overrides: Record<string, LogLevel | null>) {
    saving = true;
    try {
      const list = Object.entries(overrides)
        .filter((entry): entry is [string, LogLevel] => entry[1] !== null)
        .map(([name, level]) => ({ scope: name, level }));
      levels = await api.setLogLevels(defaultLevel, list);
      toast('Log detail changed until DVBZig restarts.');
      load(false);
    } catch (err) {
      toastError(err, 'The log levels could not be changed.');
    } finally {
      saving = false;
    }
  }

  function currentOverrides(): Record<string, LogLevel | null> {
    return Object.fromEntries((levels?.scopes ?? []).map((item) => [item.name, item.level]));
  }

  function setDefault(level: LogLevel) {
    if (!levels || level === levels.default) return;
    saveLevels(level, currentOverrides());
  }

  function setArea(name: string, value: string) {
    if (!levels) return;
    saveLevels(levels.default, { ...currentOverrides(), [name]: value === '' ? null : (value as LogLevel) });
  }

  async function resetLevels() {
    saving = true;
    try {
      levels = await api.resetLogLevels();
      toast('Log detail is back to the startup settings.');
    } catch (err) {
      toastError(err);
    } finally {
      saving = false;
    }
  }

  const orderedScopes = $derived([...(levels?.scopes ?? [])].sort((a, b) => Number(libraryScopes.includes(a.name)) - Number(libraryScopes.includes(b.name))));

  const noDebugShown = $derived(levels !== null && levels.default !== 'debug' && !levels.scopes.some((item) => item.level === 'debug'));
</script>

<section class="card">
  <div class="card-header">
    <div>
      <h2>Server log</h2>
      <p>What DVBZig has been doing: streams, tuning, scans, sign-ins and anything that went wrong. Times are in this browser's time zone.</p>
    </div>
  </div>
  <div class="toolbar">
    <div class="segmented" role="group" aria-label="Show">
      <button type="button" aria-pressed={minLevel === 'debug'} onclick={() => (minLevel = 'debug')}>All</button>
      <button type="button" aria-pressed={minLevel === 'info'} onclick={() => (minLevel = 'info')}>Info</button>
      <button type="button" aria-pressed={minLevel === 'warn'} onclick={() => (minLevel = 'warn')}>Warnings</button>
      <button type="button" aria-pressed={minLevel === 'error'} onclick={() => (minLevel = 'error')}>Errors</button>
    </div>
    <select class="select area-select" bind:value={scope} aria-label="Area">
      <option value="">All areas</option>
      {#each orderedScopes as item (item.name)}<option value={item.name}>{item.name}: {areas[item.name] ?? ''}</option>{/each}
    </select>
    <div class="search">
      <Icon name="search" size={15} />
      <input class="input" type="search" placeholder="Search messages" bind:value={search} oninput={onSearch} aria-label="Search messages" />
    </div>
    <div class="actions">
      <button class="btn btn-sm" onclick={() => (following = !following)} aria-pressed={following} title={following ? 'Stop fetching new lines' : 'Fetch new lines as they arrive'}>
        <Icon name={following ? 'activity' : 'play'} size={15} />{following ? 'Following' : 'Paused'}
      </button>
      <button class="btn btn-sm" onclick={copyLines} disabled={lines.length === 0}><Icon name="copy" size={15} />Copy</button>
      <button class="btn btn-sm" onclick={download} disabled={lines.length === 0}><Icon name="download" size={15} />Download</button>
    </div>
  </div>

  <div class="viewport" bind:this={viewport} onscroll={onScroll} role="log" aria-live="off" aria-label="Server log lines">
    {#if loading && lines.length === 0}
      <div class="placeholder"><span class="spinner"></span>Loading the log…</div>
    {:else if failed}
      <div class="placeholder"><EmptyState icon="alert" title="The log could not be loaded" description={failed}><button class="btn" onclick={() => load(true)}>Try again</button></EmptyState></div>
    {:else if lines.length === 0}
      <div class="placeholder">
        <EmptyState icon="list" title={filtered ? 'No lines match' : 'Nothing logged yet'} description={filtered ? 'Nothing in the recent log matches these filters.' : 'New lines appear here as they are written.'}>
          {#if filtered}<button class="btn" onclick={clearFilters}>Clear filters</button>{/if}
        </EmptyState>
      </div>
    {:else}
      <ol>
        {#each lines as entry (entry.seq)}
          {#if entry.scope === ''}
            <li class="gap">{entry.message}</li>
          {:else}
            <li class="line {entry.level}">
              <time datetime={new Date(entry.time_ms).toISOString()} title={fullTime(entry.time_ms)}>{#if day(entry.time_ms)}<span class="day">{day(entry.time_ms)}</span>{/if}{clock(entry.time_ms)}</time>
              <span class="level">{levelText[entry.level]}</span>
              <button class="scope" title="Show only {entry.scope}" onclick={() => (scope = entry.scope)}>{entry.scope}</button>
              <span class="message">{entry.message}{#if entry.truncated}<span class="muted" title="Shortened here; the server's own log has the whole line"> …</span>{/if}</span>
            </li>
          {/if}
        {/each}
      </ol>
    {/if}
  </div>
  <div class="card-footer spread">
    <span class="hint">
      {lines.length.toLocaleString()} {lines.length === 1 ? 'line' : 'lines'} shown. The server keeps the newest {capacity.toLocaleString()} in memory; older ones are in its own log (<code>docker compose logs dvbzig</code> or <code>journalctl -u dvbzig</code>).
    </span>
    {#if !pinned && lines.length > 0}<button class="btn btn-sm" onclick={jumpToNewest}><Icon name="chevron-down" size={15} />Newest</button>{/if}
  </div>
</section>

<section class="card">
  <div class="card-header">
    <div>
      <h2>Log detail</h2>
      <p>Turn on more detail while you track down a problem, then turn it back down. Changes apply at once and last until DVBZig restarts.</p>
    </div>
  </div>
  <div class="card-body stack-lg">
    {#if !levels}
      <div class="row muted"><span class="spinner"></span>Loading…</div>
    {:else}
      <div class="field">
        <span class="label" id="default-level">Show</span>
        <div class="segmented" role="group" aria-labelledby="default-level">
          {#each logLevels as level}
            <button type="button" aria-pressed={levels.default === level} disabled={saving} onclick={() => setDefault(level)}>{levelLabels[level]}</button>
          {/each}
        </div>
        <span class="hint">
          {#if levels.default === 'error'}Only errors.
          {:else if levels.default === 'warn'}Errors and warnings only.
          {:else if levels.default === 'info'}Normal: everything that happens, without routine detail. Recommended.
          {:else}Everything, including every web request. Busy; use it briefly.{/if}
        </span>
      </div>

      <div class="stack-sm">
        <button class="btn btn-sm disclosure" onclick={() => (showAreas = !showAreas)} aria-expanded={showAreas}>
          <Icon name={showAreas ? 'chevron-up' : 'chevron-down'} size={15} />Set detail for one area
        </button>
        {#if showAreas}
          <div class="areas">
            {#each orderedScopes as item (item.name)}
              <label class="area" for="area-{item.name}">
                <span><code>{item.name}</code><span class="muted small">{areas[item.name] ?? ''}</span></span>
                <select class="select" id="area-{item.name}" value={item.level ?? ''} disabled={saving} onchange={(event) => setArea(item.name, event.currentTarget.value)}>
                  <option value="">Same as above ({levelLabels[levels.default]})</option>
                  {#each logLevels as level}<option value={level}>{levelLabels[level]}</option>{/each}
                </select>
              </label>
            {/each}
          </div>
        {/if}
      </div>

      {#if noDebugShown && minLevel === 'debug'}
        <p class="hint">Debug lines are only collected for areas set to Debug above.</p>
      {/if}

      {#if levels.changed}
        <div class="notice stack-sm">
          <div class="spread">
            <strong>Changed from the startup settings</strong>
            <button class="btn btn-sm" onclick={resetLevels} disabled={saving}><Icon name="refresh" size={15} />Back to startup settings</button>
          </div>
          <p class="small">DVBZig returns to <code>{levels.startup_spec}</code> when it restarts. To keep the current detail, set this in its configuration (<code>.env</code> with Docker):</p>
          <CopyField value="DVBZIG_LOG_LEVEL={levels.spec}" label="setting" />
        </div>
      {:else}
        <p class="hint">Set at startup by <code>DVBZIG_LOG_LEVEL={levels.startup_spec}</code>.</p>
      {/if}
    {/if}
  </div>
</section>

<style>
  .toolbar {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-2) var(--space-3);
    padding: var(--space-3) var(--space-5);
    border-top: 1px solid var(--border);
    border-bottom: 1px solid var(--border);
    background: var(--surface-2);
  }
  .area-select {
    width: auto;
    max-width: 220px;
  }
  .search {
    position: relative;
    display: flex;
    align-items: center;
    flex: 1;
    min-width: 160px;
    color: var(--text-3);
  }
  .search :global(svg) {
    position: absolute;
    left: 10px;
    pointer-events: none;
  }
  .search .input {
    padding-left: 32px;
  }
  .actions {
    display: flex;
    gap: var(--space-2);
    margin-left: auto;
  }
  .viewport {
    /* Sized to its lines, so a short filtered list leaves no empty slab. */
    min-height: 220px;
    max-height: min(62vh, 640px);
    overflow: auto;
    background: var(--surface);
    font-family: var(--mono);
    font-size: 0.8rem;
    line-height: 1.5;
  }
  .placeholder {
    display: flex;
    align-items: center;
    justify-content: center;
    gap: var(--space-2);
    height: 100%;
    color: var(--text-3);
    font-family: var(--font);
    font-size: 0.93rem;
  }
  ol {
    list-style: none;
    margin: 0;
    padding: var(--space-2) 0;
  }
  .line {
    display: grid;
    grid-template-columns: auto 3.4rem 5.6rem minmax(0, 1fr);
    gap: var(--space-3);
    padding: 1px var(--space-5);
    align-items: baseline;
  }
  .line:hover {
    background: var(--surface-2);
  }
  time {
    color: var(--text-3);
    white-space: nowrap;
  }
  .day {
    margin-right: 0.5em;
  }
  .level {
    font-weight: 650;
    color: var(--text-3);
  }
  .info .level {
    color: var(--success);
  }
  .warn {
    background: var(--warning-soft);
  }
  .warn .level {
    color: var(--warning);
  }
  .error {
    background: var(--danger-soft);
  }
  .error .level {
    color: var(--danger);
  }
  .debug .message {
    color: var(--text-2);
  }
  .scope {
    all: unset;
    cursor: pointer;
    color: var(--text-2);
    font-weight: 600;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .scope:hover,
  .scope:focus-visible {
    color: var(--accent-text);
    text-decoration: underline;
  }
  .message {
    white-space: pre-wrap;
    overflow-wrap: anywhere;
    color: var(--text);
  }
  .gap {
    margin: var(--space-1) var(--space-5);
    padding: var(--space-1) var(--space-3);
    border-radius: var(--radius-sm);
    background: var(--warning-soft);
    color: var(--text-2);
    font-family: var(--font);
  }
  .disclosure {
    align-self: flex-start;
  }
  .areas {
    display: grid;
    grid-template-columns: repeat(auto-fill, minmax(320px, 1fr));
    gap: var(--space-2) var(--space-5);
  }
  .area {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: var(--space-3);
    padding: var(--space-2) 0;
    border-bottom: 1px solid var(--border);
  }
  .area > span {
    display: flex;
    flex-direction: column;
    align-items: flex-start;
    min-width: 0;
  }
  .area .select {
    width: auto;
    flex-shrink: 0;
  }
  .notice {
    padding: var(--space-4);
    border-radius: var(--radius);
    background: var(--accent-soft);
  }
  @media (max-width: 700px) {
    .line {
      grid-template-columns: auto 3.4rem minmax(0, 1fr);
    }
    .scope {
      display: none;
    }
    .actions {
      margin-left: 0;
    }
  }
</style>
