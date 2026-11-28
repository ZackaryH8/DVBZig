import {
  api,
  type AppSettings,
  type EpgRefreshStatus,
  type EpgSource,
  type KnownChannel,
  type KnownMultiplex,
  type LineupEntry,
  type LiveStreamSession,
  type OperationalSnapshot,
  type OperationMetrics,
  type PlaylistList,
  type SettingsUpdate,
  type TransmitterSite,
} from '../api';
import { session } from './session.svelte';
import { toast } from './toasts.svelte';

/// Live state that changes from second to second, polled while signed in.
export const live = $state<{
  operations: OperationalSnapshot | null;
  metrics: OperationMetrics | null;
  streams: LiveStreamSession[];
  epg: EpgRefreshStatus | null;
  lastUpdate: Date | null;
  /// Set while polls are failing, so the UI can say its data is stale.
  failingSince: Date | null;
}>({ operations: null, metrics: null, streams: [], epg: null, lastUpdate: null, failingSince: null });

/// The channel catalogue and everything derived from a scan.
export const catalogue = $state<{
  channels: KnownChannel[];
  lineup: LineupEntry[];
  multiplexes: KnownMultiplex[];
  epgSources: EpgSource[];
  playlists: PlaylistList | null;
  loaded: boolean;
}>({ channels: [], lineup: [], multiplexes: [], epgSources: [], playlists: null, loaded: false });

export const config = $state<{
  settings: AppSettings | null;
  sites: TransmitterSite[];
  sitesLoaded: boolean;
}>({ settings: null, sites: [], sitesLoaded: false });

// ---- catalogue -------------------------------------------------------

export async function refreshCatalogue() {
  const [multiplexes, channels, lineup, sources, playlists] = await Promise.allSettled([
    api.multiplexes(),
    api.channels(),
    api.lineup(),
    api.epgSources(),
    api.playlists(),
  ]);
  if (multiplexes.status === 'fulfilled') catalogue.multiplexes = multiplexes.value.multiplexes;
  if (channels.status === 'fulfilled') catalogue.channels = channels.value.channels;
  if (lineup.status === 'fulfilled') catalogue.lineup = lineup.value.channels;
  if (sources.status === 'fulfilled') catalogue.epgSources = sources.value.sources;
  if (playlists.status === 'fulfilled') catalogue.playlists = playlists.value;
  catalogue.loaded = true;
}

// ---- settings --------------------------------------------------------

export async function loadSettings() {
  try {
    config.settings = await api.settings();
  } catch {
    // Keep whatever was loaded before.
  }
}

export async function loadSites() {
  if (config.sitesLoaded) return;
  config.sites = (await api.transmitterSites()).sites;
  config.sitesLoaded = true;
}

/// The settings endpoint replaces every field, including the transmitter
/// selection, so a partial change is always merged onto the stored values.
export async function saveSettings(patch: Partial<SettingsUpdate>) {
  const current = config.settings;
  if (!current) throw new Error('Settings have not loaded yet.');
  const next: SettingsUpdate = {
    instance_name: current.instance_name,
    default_postcode: current.default_postcode,
    guide_window_hours: current.guide_window_hours,
    dashboard_history_hours: current.dashboard_history_hours,
    epg_retention_hours: current.epg_retention_hours,
    epg_refresh_mode: current.epg_refresh_mode,
    epg_refresh_hour: current.epg_refresh_hour,
    epg_refresh_minute: current.epg_refresh_minute,
    epg_refresh_interval_hours: current.epg_refresh_interval_hours,
    transmitter_site_one_key: current.transmitter_site_one_key,
    transmitter_site_two_key: current.transmitter_site_two_key,
    ...patch,
  };
  config.settings = await api.updateSettings(next);
}

export async function saveTransmitters(first: string | null, second: string | null) {
  config.settings = await api.updateScanPlan(first, second);
}

export const siteByKey = (key: string | null | undefined) => (key ? config.sites.find((site) => site.key === key) : undefined);

export const siteLabel = (site: TransmitterSite | undefined) =>
  site ? `${site.site_name}${site.is_primary ? '' : ' (relay)'}` : 'Not chosen';

// ---- live polling ----------------------------------------------------

let timer: ReturnType<typeof setInterval> | undefined;
let ticks = 0;
let previousScan = '';
let previousEpg = '';

function noteSuccess() {
  live.lastUpdate = new Date();
  live.failingSince = null;
}

function noteFailure() {
  if (!live.failingSince) live.failingSince = new Date();
}

export async function refreshOperations() {
  try {
    const snapshot = await api.operations();
    live.operations = snapshot;
    noteSuccess();
    const scanStatus = snapshot.scan.status;
    if (previousScan === 'running' && scanStatus === 'complete') {
      await refreshCatalogue();
      toast(`Scan finished: ${snapshot.scan.services_found} channels found.`);
    }
    previousScan = scanStatus;
  } catch {
    noteFailure();
  }
}

export async function refreshMetrics() {
  try {
    live.metrics = await api.metrics();
    noteSuccess();
  } catch {
    noteFailure();
  }
}

export async function refreshStreams() {
  if (session.user?.role !== 'admin') {
    live.streams = [];
    return;
  }
  try {
    live.streams = (await api.streams()).streams;
  } catch {
    // Reported through the other polls.
  }
}

export async function refreshEpgStatus() {
  try {
    live.epg = await api.epgRefreshStatus();
    if (previousEpg === 'running' && live.epg.status === 'complete') {
      await refreshCatalogue();
      toast(`Guide updated: ${live.epg.events_stored.toLocaleString()} programmes stored.`);
    }
    previousEpg = live.epg.status;
  } catch {
    // Optional.
  }
}

async function tick() {
  ticks += 1;
  const hidden = document.visibilityState === 'hidden';
  const busy = live.operations?.scan.status === 'running' || live.epg?.status === 'running';
  // A background tab polls rarely; an active scan or guide update often.
  const every = (seconds: number) => ticks % (hidden ? Math.max(seconds, 15) : seconds) === 0;
  const jobs: Promise<void>[] = [];
  if (busy ? every(1) : every(3)) jobs.push(refreshOperations());
  if (every(5)) jobs.push(refreshMetrics());
  if (every(5)) jobs.push(refreshStreams());
  if (busy ? every(2) : every(20)) jobs.push(refreshEpgStatus());
  await Promise.all(jobs);
}

export async function startLive() {
  stopLive();
  ticks = 0;
  await Promise.all([refreshOperations(), refreshMetrics(), refreshStreams(), refreshEpgStatus(), refreshCatalogue(), loadSettings()]);
  timer = setInterval(() => void tick(), 1000);
}

export function stopLive() {
  if (timer) clearInterval(timer);
  timer = undefined;
}
