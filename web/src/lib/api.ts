import type { TunerSignal } from './signal';

export type Role = 'admin' | 'viewer';

export interface CurrentUser {
  username: string;
  role: Role;
  must_change_password: boolean;
}

export interface ManagedUser {
  username: string;
  role: Role;
  must_change_password: boolean;
  disabled: boolean;
  /** Signed-in sessions this account currently holds. */
  active_sessions: number;
  created_at: string;
}

/// 'off' leaves guide collection entirely manual; 'daily' grabs at a local
/// wall-clock time; 'interval' grabs a fixed number of hours after the last run.
export type EpgRefreshMode = 'off' | 'daily' | 'interval';

export interface AppSettings {
  instance_name: string;
  default_postcode: string;
  guide_window_hours: number;
  dashboard_history_hours: number;
  epg_retention_hours: number;
  epg_refresh_mode: EpgRefreshMode;
  epg_refresh_hour: number;
  epg_refresh_minute: number;
  epg_refresh_interval_hours: number;
  transmitter_site_one_key: string | null;
  transmitter_site_two_key: string | null;
  updated_at: string;
  /** Deployment details, shown to administrators only (null for viewers). */
  runtime: { http_port: number; data_dir: string; trusted_networks: string; cookie_secure: boolean; tuner_linger_seconds: number; install?: 'docker' | 'systemd' | 'other' } | null;
}

export interface TransmitterSite {
  key: string;
  group_key: string;
  group_name: string;
  site_name: string;
  is_primary: boolean;
  latitude: number;
  longitude: number;
}

export type SettingsUpdate = Pick<AppSettings, 'instance_name' | 'default_postcode' | 'guide_window_hours' | 'dashboard_history_hours' | 'epg_retention_hours' | 'epg_refresh_mode' | 'epg_refresh_hour' | 'epg_refresh_minute' | 'epg_refresh_interval_hours' | 'transmitter_site_one_key' | 'transmitter_site_two_key'>;

export interface Adapter {
  index: number;
  frontend_count: number;
  nodes: { demux: boolean; dvr: boolean; network: boolean };
  frontends: Frontend[];
}

export interface Frontend {
  index: number;
  name: string;
  legacy_type: string;
  frequency_min_hz: number;
  frequency_max_hz: number;
  frequency_step_hz: number;
  dvb_api_version: { major: number; minor: number };
  delivery_systems: string[];
  capabilities: { features: string[] };
  usb: {
    manufacturer: string;
    product: string;
    serial: string;
    vendor_id: string;
    product_id: string;
    bus: string;
    port_path: string;
    version: string;
    speed_mbps: string;
  };
}

export interface AdapterResponse {
  adapters: Adapter[];
}

export type ScanState = 'idle' | 'running' | 'complete' | 'cancelled' | 'failed';
export type ScanPhase = 'multiplexes' | 'services' | null;

export interface ScanStatus {
  status: ScanState;
  phase: ScanPhase;
  postcode_hint: string;
  frequencies_checked: number;
  frequencies_total: number;
  services_checked: number;
  services_total: number;
  locked_multiplexes: number;
  current_frequency_hz: number;
  /** What the last completed scan stored. */
  services_found: number;
  services_without_lcn: number;
  services_newly_stale: number;
  incomplete_multiplexes: number;
  error: string;
}

export interface KnownMultiplex {
  id: string;
  frequency_hz: number;
  bandwidth_hz: number;
  delivery_system: string;
  name: string;
  last_seen_at: string;
  channel_count: number;
}

export interface KnownChannel {
  id: string;
  multiplex_id: string;
  logical_channel_number: number | null;
  name: string;
  provider: string;
  service_type: number | null;
  multiplex_name: string;
  transmitter_site: string;
  frequency_hz: number;
  delivery_system: string;
  last_seen_at: string;
  is_preferred_region: boolean;
  /** A complete rescan of its multiplex no longer lists this service. */
  is_stale: boolean;
  /** The broadcaster's own "show this service" flag. */
  broadcast_visible: boolean;
  /** An administrator left this service out of the exported lineups. */
  is_hidden: boolean;
  /** The broadcaster's name; `name` is the published one. */
  broadcast_name: string;
  /** `name` is an administrator's override. */
  has_display_name: boolean;
  /** Where this channel's logo is served, or null when it has none. */
  logo_url: string | null;
  /** Services tried, in order, when this one cannot be tuned. */
  alternates: string[];
  /** The same service from other transmitters, found automatically. */
  copies: string[];
}

/// One published channel number, exactly as an external client resolves it.
/// `variant_count` above 1 means several received services share this LCN and
/// the backend picked between them; `is_preferred_region` says the pick came
/// from an operator override rather than transmitter order.
export interface LineupEntry {
  channel_id: string;
  logical_channel_number: number;
  name: string;
  multiplex_name: string;
  transmitter_site: string;
  frequency_hz: number;
  variant_count: number;
  is_preferred_region: boolean;
}

export type PlaylistKind = 'rules' | 'manual';
export type PlaylistNumbering = 'broadcast' | 'sequential';

export interface PlaylistMember {
  channel_id: string;
  /** A number the operator pinned; null follows the playlist's numbering. */
  number: number | null;
}

/// What a playlist is: a filter (`rules`) or an explicit list (`manual`).
export interface PlaylistInput {
  slug: string;
  name: string;
  kind: PlaylistKind;
  numbering: PlaylistNumbering;
  number_start: number;
  include_sd: boolean;
  include_hd: boolean;
  include_radio: boolean;
  lcn_from: number | null;
  lcn_to: number | null;
  match_text: string;
  members: PlaylistMember[];
}

export interface Playlist extends PlaylistInput {
  id: number;
  position: number;
  /** The channels it publishes right now, with their final numbers. */
  items: { channel_id: string; number: number; renumbered: boolean }[];
}

export interface PlaylistList {
  /** The playlist Plex and the root links serve; null is the built-in lineup. */
  default_playlist_id: number | null;
  builtin: { slug: string; name: string; channel_count: number };
  playlists: Playlist[];
}

export interface TunerPin {
  adapter_index: number;
  frontend_index: number;
  /** Legacy adapter-only compatibility field. New callers use the pair above. */
  tuner_index?: number;
  multiplex_id: string;
  multiplex_name: string;
  frequency_hz: number;
  delivery_system: string;
  pre_tune: boolean;
  created_at: string;
}

export type OperationalFrontendState =
  | 'idle'
  | 'warming'
  | 'warm'
  | 'serving'
  | 'lingering'
  | 'scanning'
  | 'recovering'
  | 'releasing'
  | 'disabled'
  | 'failed'
  | 'unavailable';

export interface OperationalService {
  channel_id: string;
  name: string;
  logical_channel_number: number | null;
  active_clients: number;
}

export interface OperationalMux {
  id: string;
  name: string;
  frequency_hz: number;
  bandwidth_hz: number;
  delivery_system: string;
  services: OperationalService[];
}

export type TunerMode = 'shared' | 'reserved' | 'disabled';
export type TunerSystems = 'all' | 'DVB-T' | 'DVB-T2';

/// One target of the scan plan: from a selected transmitter, or added by hand.
export interface ScanTarget {
  frequency_hz: number;
  bandwidth_hz: number;
  delivery_system: 'DVB-T' | 'DVB-T2';
  label: string;
  transmitter_site: string;
  /** Set for a mux added by hand. */
  manual_id: number | null;
  plp_id: number | null;
  enabled: boolean;
}

export interface OperationalFrontend {
  adapter_index: number;
  frontend_index: number;
  present: boolean;
  scan_eligible: boolean;
  /// Another program on the server holds this tuner.
  in_use_elsewhere: boolean;
  mode: TunerMode;
  /// Delivery systems the operator allows this tuner to use.
  systems?: TunerSystems;
  /// Whether a reserved tuner's stream output is held, or another program has it.
  hold: 'none' | 'held' | 'blocked';
  state: OperationalFrontendState;
  desired_warm_pin: boolean;
  release_requested: boolean;
  holding_frontend: boolean;
  rf_locked: boolean;
  psi_ready: boolean;
  client_count: number;
  error: string;
  mux: OperationalMux | null;
}

export interface OperationalSnapshot {
  revision: number;
  frontends: OperationalFrontend[];
  capacity: {
    idle_frontends: number;
    scan_eligible_idle_frontends: number;
    allocated_frontends: number;
    warm_pinned_frontends: number;
    serving_frontends: number;
    lingering_frontends: number;
    scanning_frontends: number;
    scan_available: boolean;
    scan_blocked_reason: string | null;
  };
  scan: ScanStatus;
  hdhomerun: HdhomerunStatus;
}

/// What the Plex-facing surface has seen. Timestamps are Unix seconds, 0 when
/// nothing has happened yet.
export interface HdhomerunStatus {
  discovery_listening: boolean;
  discovery_error: string;
  discovery_replies: number;
  discovery_last_peer: string;
  discovery_last_reply_at: number;
  http_port: number;
  trusted_networks: string;
  last_client: string;
  last_path: string;
  last_user_agent: string;
  last_request_at: number;
  rejected_total: number;
  last_rejected_client: string;
  last_rejected_at: number;
  tune_failures: number;
  busy_rejections: number;
  linger_seconds: number;
}

export interface TunerStatus {
  tuner_index: number;
  frontend_index: number;
  locked: boolean;
  signal_strength: number | null;
  signal_to_noise: number | null;
  bit_error_rate: number | null;
  uncorrected_blocks: number | null;
  controller: { holding_frontend: boolean; lock_check_interval_seconds: number };
  nodes: { demux: boolean; dvr: boolean; network: boolean };
  reservation: Omit<TunerPin, 'tuner_index' | 'pre_tune' | 'created_at'> | null;
}

export interface EpgSource {
  id: string;
  kind: 'broadcast_eit' | 'xmltv';
  name: string;
  enabled: boolean;
  priority: number;
  last_refresh_at: string;
  last_success_at: string;
  last_error: string;
  programme_count: number;
}

/// A guide collection run. `trigger` distinguishes a grab the operator started
/// from one the schedule started, because only the first is theirs to cancel
/// without surprise.
export interface EpgRefreshStatus {
  status: 'idle' | 'running' | 'complete' | 'cancelled' | 'failed';
  trigger: 'manual' | 'scheduled';
  multiplexes_checked: number;
  multiplexes_total: number;
  locked_multiplexes: number;
  events_stored: number;
  current_frequency_hz: number;
  error: string;
  schedule: {
    mode: EpgRefreshMode;
    hour: number;
    minute: number;
    interval_hours: number;
    due: boolean;
    /// UTC 'YYYY-MM-DD HH:MM:SS', or empty when no grab has ever started.
    last_refresh_at: string;
    /// The same shape, or empty when unattended collection is off.
    next_refresh_at: string;
  };
}

export interface EpgProgramme {
  id: string;
  source_id: string;
  channel_id: string;
  channel_name: string;
  logical_channel_number: number | null;
  event_id: number | null;
  start_at: string;
  end_at: string;
  title: string;
  subtitle: string;
  description: string;
  categories: string[];
  has_subtitles: boolean;
  has_audio_description: boolean;
}

export interface OperationMetrics {
  process: { uptime_seconds: number; version?: string };
  http: { requests_total: number };
  tuners: { adapters: number; frontends: number; active: number; reserved: number; signals: TunerSignal[] };
  catalogue: { multiplexes: number; channels: number; epg_programmes: number };
  scan: {
    status: ScanState;
    phase: ScanPhase;
    frequencies_checked: number;
    frequencies_total: number;
    services_checked: number;
    services_total: number;
    locked_multiplexes: number;
    current_frequency_hz: number;
    error: string;
  };
}

export interface SignalHistorySample extends TunerSignal {
  collected_at: string;
}

export interface LiveStreamSession {
  id: number;
  /** DVBZig's own TV app, which can show its viewer why the stream ended. */
  can_message: boolean;
  adapter_index: number;
  frontend_index: number;
  channel_id: string;
  channel_name: string;
  /** Set when failover served another service than the one asked for. */
  served_by: string | null;
  client_ip: string;
  user_agent: string;
  started_uptime_seconds: number;
  duration_seconds: number;
  bytes_sent: number;
  /** Continuity-counter gaps in what this client was sent. */
  continuity_errors: number;
  /** Bytes delivered instantly from the multiplex history at start. */
  fast_start_bytes: number;
  /** Request to first byte, in milliseconds. */
  first_byte_ms: number;
}

/// Levels as DVBZIG_LOG_LEVEL spells them, least to most detailed.
export type LogLevel = 'error' | 'warn' | 'info' | 'debug';
export const logLevels: LogLevel[] = ['error', 'warn', 'info', 'debug'];

export interface LogEntry {
  /** Increases by one per line and never repeats; poll with `after`. */
  seq: number;
  time_ms: number;
  level: LogLevel;
  scope: string;
  message: string;
  /** Shortened in the console's buffer; the server's own log has it all. */
  truncated?: boolean;
}

export interface LogPage {
  /** The newest line number written so far, matching or not. */
  latest: number;
  /** Lines after `after` had already left the buffer. */
  missed: boolean;
  /** How many lines the server keeps. */
  capacity: number;
  entries: LogEntry[];
}

export interface LogQuery {
  after?: number;
  limit?: number;
  /** The least severe level to include. */
  level?: LogLevel;
  scope?: string;
  q?: string;
}

export interface LogLevelSettings {
  default: LogLevel;
  startup_default: LogLevel;
  /** The levels in force, as a DVBZIG_LOG_LEVEL value. */
  spec: string;
  startup_spec: string;
  /** Differs from what DVBZIG_LOG_LEVEL set at startup. */
  changed: boolean;
  format: string;
  scopes: { name: string; level: LogLevel | null; startup_level: LogLevel | null }[];
}

export class ApiError extends Error {
  constructor(public readonly status: number, message: string) {
    super(message);
  }
}

/// Every operations endpoint is versioned. Keep this the single place the
/// version appears, so moving to a future /api/v2 is one edit here plus
/// whichever call sites actually change shape.
export const V1 = '/api/v1';

/// Raised on `window` whenever an authenticated call is refused because the
/// session has gone (expired, revoked, or lost when the server restarted). The
/// application listens for it and returns to the sign-in screen instead of
/// silently showing the last data it had.
export const SESSION_EXPIRED_EVENT = 'dvbzig:session-expired';

async function request<T>(path: string, init?: RequestInit): Promise<T> {
  const { headers, ...rest } = init ?? {};
  const response = await fetch(path, {
    credentials: 'same-origin',
    ...rest,
    headers: { 'Content-Type': 'application/json', ...headers },
  });
  if (response.status === 401 && !path.endsWith('/auth/login')) {
    window.dispatchEvent(new CustomEvent(SESSION_EXPIRED_EVENT));
  }
  if (!response.ok) {
    const payload = await response.json().catch(() => null) as { error?: string } | null;
    throw new ApiError(response.status, payload?.error ?? `Request failed (${response.status})`);
  }
  if (response.status === 204) return undefined as T;
  return response.json() as Promise<T>;
}

export interface RestoreResult {
  settings: boolean;
  users: number | null;
  playlists: number | null;
  playlist_channels_skipped: number;
  channels: number | null;
  channels_skipped: number;
  channel_alternates: number | null;
  channel_alternates_skipped: number;
  device_id_changed: boolean;
}

export const api = {
  me: () => request<CurrentUser>(`${V1}/me`),
  users: () => request<{ users: ManagedUser[] }>(`${V1}/users`),
  createUser: (username: string, password: string, role: Role) => request<{ users: ManagedUser[] }>(`${V1}/users`, { method: 'POST', body: JSON.stringify({ username, password, role }) }),
  updateUser: (username: string, role: Role) => request<{ users: ManagedUser[] }>(`${V1}/users/${encodeURIComponent(username)}`, { method: 'PUT', body: JSON.stringify({ role }) }),
  resetUserPassword: (username: string, password: string) => request<void>(`${V1}/users/${encodeURIComponent(username)}/reset-password`, { method: 'POST', body: JSON.stringify({ password }) }),
  signOutUser: (username: string) => request<{ users: ManagedUser[] }>(`${V1}/users/${encodeURIComponent(username)}/sign-out`, { method: 'POST' }),
  bootstrapStatus: () => request<{ bootstrap_pending: boolean }>(`${V1}/auth/bootstrap-status`),
  hideChannel: (channelId: string) => request<{ ok: boolean }>(`${V1}/channels/${encodeURIComponent(channelId)}/hidden`, { method: 'PUT' }),
  unhideChannel: (channelId: string) => request<{ ok: boolean }>(`${V1}/channels/${encodeURIComponent(channelId)}/hidden`, { method: 'DELETE' }),
  renameChannel: (channelId: string, name: string) => request<{ ok: boolean }>(`${V1}/channels/${encodeURIComponent(channelId)}/name`, { method: 'PUT', body: JSON.stringify({ name }) }),
  resetChannelName: (channelId: string) => request<{ ok: boolean }>(`${V1}/channels/${encodeURIComponent(channelId)}/name`, { method: 'DELETE' }),
  uploadChannelLogo: (channelId: string, image: Blob) =>
    request<{ ok: boolean; format: string }>(`${V1}/channels/${encodeURIComponent(channelId)}/logo`, { method: 'PUT', body: image, headers: { 'Content-Type': image.type || 'application/octet-stream' } }),
  removeChannelLogo: (channelId: string) => request<{ ok: boolean }>(`${V1}/channels/${encodeURIComponent(channelId)}/logo`, { method: 'DELETE' }),
  setChannelAlternates: (channelId: string, ids: string[]) => request<{ ok: boolean }>(`${V1}/channels/${encodeURIComponent(channelId)}/alternates`, { method: 'PUT', body: JSON.stringify({ ids }) }),
  setUserDisabled: (username: string, disabled: boolean) => request<{ users: ManagedUser[] }>(`${V1}/users/${encodeURIComponent(username)}/${disabled ? 'disable' : 'enable'}`, { method: 'POST' }),
  settings: () => request<AppSettings>(`${V1}/settings`),
  updateSettings: (settings: SettingsUpdate) => request<AppSettings>(`${V1}/settings`, { method: 'PUT', body: JSON.stringify(settings) }),
  updateScanPlan: (first: string | null, second: string | null) => request<AppSettings>(`${V1}/scan-plan`, { method: 'PUT', body: JSON.stringify({ transmitter_site_one_key: first, transmitter_site_two_key: second }) }),
  transmitterSites: () => request<{ sites: TransmitterSite[] }>(`${V1}/transmitter-sites`),
  backupUrl: (includeUsers: boolean) => `${V1}/backup${includeUsers ? '' : '?users=false'}`,
  restoreBackup: (document: string) => request<RestoreResult>(`${V1}/backup/restore`, { method: 'POST', body: document }),
  changePassword: (currentPassword: string, password: string) => request<void>(`${V1}/auth/password`, { method: 'POST', body: JSON.stringify({ current_password: currentPassword, password }) }),
  adapters: () => request<AdapterResponse>(`${V1}/adapters`),
  operations: () => request<OperationalSnapshot>(`${V1}/operations`),
  tunerPins: () => request<{ pins: TunerPin[] }>(`${V1}/tuner-pins`),
  tunerStatus: (tunerIndex: number) => request<TunerStatus>(`${V1}/tuners/${tunerIndex}/status`),
  setWarmPin: (adapterIndex: number, frontendIndex: number, multiplexId: string) => request<{ pins: TunerPin[] }>(`${V1}/tuners/${adapterIndex}/${frontendIndex}/warm-pin`, {
    method: 'PUT', body: JSON.stringify({ multiplex_id: multiplexId })
  }),
  clearWarmPin: (adapterIndex: number, frontendIndex: number) => request<{ pins: TunerPin[] }>(`${V1}/tuners/${adapterIndex}/${frontendIndex}/warm-pin`, { method: 'DELETE' }),
  setTunerMode: (adapterIndex: number, frontendIndex: number, mode: TunerMode) => request<{ mode: TunerMode }>(`${V1}/tuners/${adapterIndex}/${frontendIndex}/mode`, { method: 'PUT', body: JSON.stringify({ mode }) }),
  setTunerSystems: (adapterIndex: number, frontendIndex: number, systems: TunerSystems) => request<{ systems: TunerSystems }>(`${V1}/tuners/${adapterIndex}/${frontendIndex}/systems`, { method: 'PUT', body: JSON.stringify({ systems }) }),
  scanTargets: () => request<{ targets: ScanTarget[] }>(`${V1}/scan-targets`),
  setScanTargetEnabled: (frequencyHz: number, deliverySystem: string, enabled: boolean) =>
    request<{ targets: ScanTarget[] }>(`${V1}/scan-targets/enabled`, { method: 'PUT', body: JSON.stringify({ frequency_hz: frequencyHz, delivery_system: deliverySystem, enabled }) }),
  addManualMux: (input: { frequency_hz: number; bandwidth_hz: number; delivery_system: string; plp_id: number | null }) =>
    request<{ targets: ScanTarget[] }>(`${V1}/manual-multiplexes`, { method: 'POST', body: JSON.stringify(input) }),
  removeManualMux: (id: number) => request<{ targets: ScanTarget[] }>(`${V1}/manual-multiplexes/${id}`, { method: 'DELETE' }),
  scanMux: (frequencyHz: number, deliverySystem: string) => request<ScanStatus>(`${V1}/scans`, { method: 'POST', body: JSON.stringify({ frequency_hz: frequencyHz, delivery_system: deliverySystem }) }),
  setTunerLinger: (seconds: number) => request<{ linger_seconds: number }>(`${V1}/tuner-linger`, { method: 'PUT', body: JSON.stringify({ seconds }) }),
  /** Adapter/frontend-0 compatibility endpoint for pre-control-plane clients. */
  setTunerPin: (tunerIndex: number, multiplexId: string) => request<{ pins: TunerPin[] }>(`${V1}/tuners/${tunerIndex}/pin`, {
    method: 'PUT', body: JSON.stringify({ multiplex_id: multiplexId })
  }),
  clearTunerPin: (tunerIndex: number) => request<{ pins: TunerPin[] }>(`${V1}/tuners/${tunerIndex}/pin`, { method: 'DELETE' }),
  multiplexes: () => request<{ multiplexes: KnownMultiplex[] }>(`${V1}/multiplexes`),
  channels: () => request<{ channels: KnownChannel[] }>(`${V1}/channels`),
  lineup: () => request<{ channels: LineupEntry[] }>(`${V1}/lineup`),
  playlists: () => request<PlaylistList>(`${V1}/playlists`),
  createPlaylist: (input: PlaylistInput) => request<PlaylistList>(`${V1}/playlists`, { method: 'POST', body: JSON.stringify(input) }),
  updatePlaylist: (id: number, input: PlaylistInput) => request<PlaylistList>(`${V1}/playlists/${id}`, { method: 'PUT', body: JSON.stringify(input) }),
  deletePlaylist: (id: number) => request<PlaylistList>(`${V1}/playlists/${id}`, { method: 'DELETE' }),
  reorderPlaylists: (ids: number[]) => request<PlaylistList>(`${V1}/playlists/order`, { method: 'PUT', body: JSON.stringify({ ids }) }),
  setDefaultPlaylist: (playlistId: number | null) => request<PlaylistList>(`${V1}/playlists/default`, { method: 'PUT', body: JSON.stringify({ playlist_id: playlistId }) }),
  preferChannel: (channelId: string) => request<{ ok: boolean }>(`${V1}/channels/${encodeURIComponent(channelId)}/preferred`, { method: 'PUT' }),
  clearPreferredChannel: (channelId: string) => request<{ ok: boolean }>(`${V1}/channels/${encodeURIComponent(channelId)}/preferred`, { method: 'DELETE' }),
  epgSources: () => request<{ sources: EpgSource[] }>(`${V1}/epg/sources`),
  epgRefreshStatus: () => request<EpgRefreshStatus>(`${V1}/epg/refresh`),
  startEpgRefresh: () => request<EpgRefreshStatus>(`${V1}/epg/refresh`, { method: 'POST' }),
  cancelEpgRefresh: () => request<EpgRefreshStatus>(`${V1}/epg/refresh/cancel`, { method: 'POST' }),
  guide: (from: string, to: string) => request<{ programmes: EpgProgramme[] }>(`${V1}/guide?${new URLSearchParams({ from, to })}`),
  channelGuide: (channelId: string, from: string, to: string) => request<{ programmes: EpgProgramme[] }>(`${V1}/channels/${encodeURIComponent(channelId)}/guide?${new URLSearchParams({ from, to })}`),
  metrics: () => request<OperationMetrics>(`${V1}/metrics`),
  signalHistory: (hours = 24) => request<{ samples: SignalHistorySample[] }>(`${V1}/tuner-signal-history?${new URLSearchParams({ hours: String(hours) })}`),
  streams: () => request<{ streams: LiveStreamSession[] }>(`${V1}/streams`),
  endStream: (id: number, message = '') => request<void>(`${V1}/streams/${id}/end`, { method: 'POST', body: JSON.stringify({ message }) }),
  scanStatus: () => request<ScanStatus>(`${V1}/scans/current`),
  startScan: (postcode: string) => request<ScanStatus>(`${V1}/scans`, {
    method: 'POST', body: JSON.stringify({ postcode })
  }),
  cancelScan: () => request<ScanStatus>(`${V1}/scans/current/cancel`, { method: 'POST' }),
  login: (username: string, password: string) => request<void>(`${V1}/auth/login`, {
    method: 'POST', body: JSON.stringify({ username, password })
  }),
  changeBootstrapPassword: (password: string) => request<void>(`${V1}/auth/bootstrap-password`, {
    method: 'POST', body: JSON.stringify({ password })
  }),
  logout: () => request<void>(`${V1}/auth/logout`, { method: 'POST' }),
  logs: (query: LogQuery) => {
    const params = new URLSearchParams();
    for (const [key, value] of Object.entries(query)) if (value !== undefined && value !== '') params.set(key, String(value));
    return request<LogPage>(`${V1}/logs?${params}`);
  },
  logLevels: () => request<LogLevelSettings>(`${V1}/logs/levels`),
  setLogLevels: (defaultLevel: LogLevel, overrides: { scope: string; level: LogLevel }[]) => request<LogLevelSettings>(`${V1}/logs/levels`, {
    method: 'PUT', body: JSON.stringify({ default: defaultLevel, overrides })
  }),
  resetLogLevels: () => request<LogLevelSettings>(`${V1}/logs/levels/reset`, { method: 'POST' }),
};
