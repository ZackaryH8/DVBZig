-- Canonical schema. src/schema.sql and db/schema.sql are byte-identical: Zig
-- only permits embedded assets beneath the source package root, so the file has
-- to exist twice. Edit either one and copy it over the other -- `zig build test`
-- compares them and fails if they drift.
--
-- Columns added by an ALTER in db.zig belong here too, so that a fresh database
-- and a migrated one end up describing the same thing.
PRAGMA foreign_keys = ON;
CREATE TABLE IF NOT EXISTS schema_migrations (version INTEGER PRIMARY KEY, applied_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP);
CREATE TABLE IF NOT EXISTS users (
  id TEXT PRIMARY KEY, username TEXT NOT NULL UNIQUE COLLATE NOCASE,
  password_hash TEXT NOT NULL, role TEXT NOT NULL CHECK(role IN ('admin', 'viewer')),
  must_change_password INTEGER NOT NULL DEFAULT 1,
  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP, disabled_at TEXT
);
-- Created ahead of app_settings, which references it: with foreign keys on,
-- SQLite refuses any write to app_settings while its parent table is missing.
-- Operator-defined playlists layered over the built-in Freeview lineup. A
-- 'rules' playlist is recomputed from its filter on every request, so it
-- follows rescans; a 'manual' one lists services explicitly and may carry
-- several regional variants of one LCN. Neither changes the catalogue.
CREATE TABLE IF NOT EXISTS playlists (
  id INTEGER PRIMARY KEY,
  slug TEXT NOT NULL UNIQUE,
  name TEXT NOT NULL,
  position INTEGER NOT NULL DEFAULT 0,
  kind TEXT NOT NULL DEFAULT 'manual' CHECK(kind IN ('rules', 'manual')),
  -- 'broadcast' publishes each service's LCN; 'sequential' counts up from
  -- number_start in playlist order. A manual entry's own number beats both.
  numbering TEXT NOT NULL DEFAULT 'broadcast' CHECK(numbering IN ('broadcast', 'sequential')),
  number_start INTEGER NOT NULL DEFAULT 1 CHECK(number_start BETWEEN 1 AND 9999),
  include_sd INTEGER NOT NULL DEFAULT 1,
  include_hd INTEGER NOT NULL DEFAULT 1,
  include_radio INTEGER NOT NULL DEFAULT 0,
  lcn_from INTEGER,
  lcn_to INTEGER,
  match_text TEXT NOT NULL DEFAULT '',
  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
  updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
);
CREATE TABLE IF NOT EXISTS playlist_channels (
  playlist_id INTEGER NOT NULL REFERENCES playlists(id) ON DELETE CASCADE,
  channel_id TEXT NOT NULL REFERENCES channels(id),
  position INTEGER NOT NULL,
  number INTEGER CHECK(number BETWEEN 1 AND 9999),
  PRIMARY KEY(playlist_id, channel_id)
);
CREATE TABLE IF NOT EXISTS app_settings (
  id INTEGER PRIMARY KEY CHECK(id = 1),
  instance_name TEXT NOT NULL DEFAULT 'DVBZig',
  default_postcode TEXT NOT NULL DEFAULT '',
  guide_window_hours INTEGER NOT NULL DEFAULT 8 CHECK(guide_window_hours BETWEEN 1 AND 72),
  dashboard_history_hours INTEGER NOT NULL DEFAULT 24 CHECK(dashboard_history_hours BETWEEN 1 AND 168),
  epg_retention_hours INTEGER NOT NULL DEFAULT 24 CHECK(epg_retention_hours BETWEEN 1 AND 720),
  -- Unattended EIT collection. 'daily' fires at a local wall-clock time, which
  -- is what an operator means by "the early hours"; 'interval' fires a fixed
  -- number of hours after the previous run started. Both occupy a tuner, so collection
  -- stays off until an operator asks for it.
  epg_refresh_mode TEXT NOT NULL DEFAULT 'off' CHECK(epg_refresh_mode IN ('off', 'daily', 'interval')),
  epg_refresh_hour INTEGER NOT NULL DEFAULT 3 CHECK(epg_refresh_hour BETWEEN 0 AND 23),
  epg_refresh_minute INTEGER NOT NULL DEFAULT 30 CHECK(epg_refresh_minute BETWEEN 0 AND 59),
  epg_refresh_interval_hours INTEGER NOT NULL DEFAULT 12 CHECK(epg_refresh_interval_hours BETWEEN 1 AND 168),
  -- When a grab last started, whatever came of it. A run that collected nothing
  -- still counts: otherwise a multiplex that stopped delivering EIT would be
  -- retried on every scheduler tick.
  epg_last_refresh_at TEXT,
  transmitter_site_one_key TEXT,
  transmitter_site_two_key TEXT,
  -- Generated once and then held, so a client keeps recognising this DVR
  -- across restarts rather than re-adopting it as a new device.
  hdhomerun_device_id INTEGER,
  -- The playlist served at the root export paths (`/lineup.json`, `/auto/vN`,
  -- `/lineup.m3u`, `/xmltv.xml`). NULL is the built-in Freeview lineup.
  default_playlist_id INTEGER REFERENCES playlists(id) ON DELETE SET NULL,
  updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
);
INSERT OR IGNORE INTO app_settings(id) VALUES (1);
CREATE TABLE IF NOT EXISTS multiplexes (
  id TEXT PRIMARY KEY, network_id INTEGER, transport_stream_id INTEGER,
  frequency_hz INTEGER NOT NULL, bandwidth_hz INTEGER NOT NULL,
  delivery_system TEXT NOT NULL CHECK(delivery_system IN ('DVB-T', 'DVB-T2')),
  plp_id INTEGER, name TEXT, last_seen_at TEXT,
  transmitter_site TEXT,
  UNIQUE(frequency_hz, bandwidth_hz, delivery_system, plp_id)
);
CREATE TABLE IF NOT EXISTS channels (
  id TEXT PRIMARY KEY, multiplex_id TEXT NOT NULL REFERENCES multiplexes(id),
  original_network_id INTEGER NOT NULL, transport_stream_id INTEGER NOT NULL,
  service_id INTEGER NOT NULL, logical_channel_number INTEGER,
  name TEXT NOT NULL, provider TEXT, service_type INTEGER,
  pmt_pid INTEGER, pcr_pid INTEGER, is_preferred_region INTEGER NOT NULL DEFAULT 0,
  last_seen_at TEXT,
  -- A complete rescan of the multiplex no longer lists this service. It stays
  -- in the catalogue (a retune can bring it back) but is not exported.
  is_stale INTEGER NOT NULL DEFAULT 0,
  -- SDT default_authority_descriptor: what relative EIT CRIDs resolve against.
  default_authority TEXT,
  -- The broadcaster's UK DTG visible_service_flag for this service's LCN.
  broadcast_visible INTEGER NOT NULL DEFAULT 1,
  -- The operator removed this service from exported lineups.
  is_hidden INTEGER NOT NULL DEFAULT 0,
  -- The operator's name for this service. NULL publishes the broadcast name.
  -- A rescan rewrites `name` but never this.
  display_name TEXT,
  UNIQUE(original_network_id, transport_stream_id, service_id)
);
-- Operator-chosen fallbacks, tried in position order when a channel cannot be
-- tuned. Identical copies of a service on another transmitter are found
-- automatically (src/alternates.zig) and are not stored here.
CREATE TABLE IF NOT EXISTS channel_alternates (
  channel_id TEXT NOT NULL REFERENCES channels(id),
  alternate_id TEXT NOT NULL REFERENCES channels(id),
  position INTEGER NOT NULL,
  PRIMARY KEY(channel_id, alternate_id),
  CHECK(channel_id <> alternate_id)
);
-- `tuner_key` names the physical tuner (see src/dvb/frontend.zig); the indexes
-- are only where it was last seen, since Linux may renumber adapters.
CREATE TABLE IF NOT EXISTS tuner_pins (
  tuner_key TEXT PRIMARY KEY,
  adapter_index INTEGER NOT NULL,
  frontend_index INTEGER NOT NULL DEFAULT 0,
  multiplex_id TEXT NOT NULL REFERENCES multiplexes(id),
  pre_tune INTEGER NOT NULL DEFAULT 1,
  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
  UNIQUE(multiplex_id)
);

-- Tuners the operator has set to something other than 'shared'.
CREATE TABLE IF NOT EXISTS tuner_modes (
  tuner_key TEXT PRIMARY KEY,
  mode TEXT NOT NULL CHECK(mode IN ('reserved', 'disabled'))
);
-- Tuners the operator has limited to one delivery system.
CREATE TABLE IF NOT EXISTS tuner_systems (
  tuner_key TEXT PRIMARY KEY,
  systems TEXT NOT NULL CHECK(systems IN ('DVB-T', 'DVB-T2'))
);
-- Scan targets added by hand, on top of the selected transmitters' plan.
CREATE TABLE IF NOT EXISTS manual_multiplexes (
  id INTEGER PRIMARY KEY,
  frequency_hz INTEGER NOT NULL,
  bandwidth_hz INTEGER NOT NULL DEFAULT 8000000,
  delivery_system TEXT NOT NULL CHECK(delivery_system IN ('DVB-T', 'DVB-T2')),
  plp_id INTEGER,
  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
  UNIQUE(frequency_hz, delivery_system)
);
-- Scan targets the operator switched off. A switched-off target is left out of
-- the plan, so it is not scanned or tuned and its services are not published.
CREATE TABLE IF NOT EXISTS disabled_scan_targets (
  frequency_hz INTEGER NOT NULL,
  delivery_system TEXT NOT NULL,
  PRIMARY KEY(frequency_hz, delivery_system)
);
-- Which USB port each tuner serial number belongs to (src/dvb/tuner_ports.zig).
CREATE TABLE IF NOT EXISTS tuner_ports (
  serial_key TEXT NOT NULL,
  port_key TEXT NOT NULL,
  is_owner INTEGER NOT NULL,
  PRIMARY KEY(serial_key, port_key)
);
CREATE TABLE IF NOT EXISTS channel_popularity (
  channel_id TEXT PRIMARY KEY REFERENCES channels(id),
  score REAL NOT NULL DEFAULT 0, last_viewed_at TEXT
);

-- Short-retention RF telemetry supports operational trend views without
-- turning the application database into an unbounded time-series store.
CREATE TABLE IF NOT EXISTS tuner_signal_samples (
  id INTEGER PRIMARY KEY,
  adapter_index INTEGER NOT NULL,
  frontend_index INTEGER NOT NULL,
  locked INTEGER NOT NULL,
  strength_percent INTEGER,
  cnr_db_milli INTEGER,
  cnr_percent INTEGER,
  bit_error_rate_ppb INTEGER,
  uncorrected_blocks INTEGER,
  collected_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
);
CREATE INDEX IF NOT EXISTS tuner_signal_samples_frontend_time
  ON tuner_signal_samples(adapter_index, frontend_index, collected_at);

-- Programme data is deliberately separate from the received service catalogue:
-- a broadcast EIT feed and an imported XMLTV feed can both describe the same
-- channel without changing that channel's stable DVB identity.
CREATE TABLE IF NOT EXISTS epg_sources (
  id TEXT PRIMARY KEY,
  kind TEXT NOT NULL CHECK(kind IN ('broadcast_eit', 'xmltv')),
  name TEXT NOT NULL,
  enabled INTEGER NOT NULL DEFAULT 1,
  priority INTEGER NOT NULL DEFAULT 100,
  refresh_interval_minutes INTEGER,
  last_refresh_at TEXT,
  last_success_at TEXT,
  last_error TEXT,
  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
  updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
);

-- Timestamps are RFC 3339 UTC text (for example 2026-07-26T20:30:00Z), so
-- SQLite can order/range-query schedules without a platform-sized integer.
CREATE TABLE IF NOT EXISTS epg_programmes (
  id TEXT PRIMARY KEY,
  source_id TEXT NOT NULL REFERENCES epg_sources(id),
  channel_id TEXT NOT NULL REFERENCES channels(id),
  event_id INTEGER,
  start_at TEXT NOT NULL,
  end_at TEXT NOT NULL,
  title TEXT NOT NULL,
  subtitle TEXT,
  description TEXT,
  categories_json TEXT,
  episode_number TEXT,
  series_number INTEGER,
  episode_number_in_series INTEGER,
  rating TEXT,
  image_url TEXT,
  is_new INTEGER NOT NULL DEFAULT 0,
  is_repeat INTEGER NOT NULL DEFAULT 0,
  has_subtitles INTEGER NOT NULL DEFAULT 0,
  has_audio_description INTEGER NOT NULL DEFAULT 0,
  -- TV-Anytime CRIDs, always in full `crid://authority/data` form (see
  -- psi/eit.zig). Indexed by migration 102.
  programme_crid TEXT,
  series_crid TEXT,
  version INTEGER,
  last_seen_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
  UNIQUE(source_id, channel_id, event_id, start_at)
);

CREATE INDEX IF NOT EXISTS epg_programmes_channel_time
  ON epg_programmes(channel_id, start_at, end_at);

-- Signed-in sessions survive a restart. Only a SHA-256 of the cookie token is
-- stored, so this table cannot be used to impersonate anyone. Times are Unix
-- seconds.
CREATE TABLE IF NOT EXISTS sessions (
  token_hash TEXT PRIMARY KEY,
  username TEXT NOT NULL COLLATE NOCASE,
  created_at INTEGER NOT NULL,
  last_seen_at INTEGER NOT NULL
);

-- The last client to reach the Plex/HDHomeRun surface. Plex only gets in
-- touch when it next tunes or refreshes, so without this the console would
-- report Plex as never connected after every restart. Unix seconds; written
-- at most once a minute.
CREATE TABLE IF NOT EXISTS media_contact (
  id INTEGER PRIMARY KEY CHECK(id = 1),
  client TEXT NOT NULL,
  path TEXT NOT NULL,
  user_agent TEXT NOT NULL,
  seen_at INTEGER NOT NULL
);
