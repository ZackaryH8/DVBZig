# DVBZig project plan

Last updated: 2026-07-26

## 1. Product definition

DVBZig is a self-hosted Linux live-TV backend for **UK free-to-air DVB-T and DVB-T2**. It owns tuner control and MPEG transport-stream routing, presents an operations-focused web UI, and emulates the locally useful parts of an HDHomeRun tuner so Plex can use it for Live TV.

The key performance goal is that channels on an already tuned multiplex switch nearly instantly. A tuner locks a multiplex (MUX), not one channel; all compatible services on that MUX share the same tuner and incoming transport stream.

### V1 decisions already made

| Area | Decision |
| --- | --- |
| Location | UK; scan hint is `SW1A 1AA` |
| Broadcast systems | DVB-T and DVB-T2 only |
| Tuner hardware | Three working USB Xbox One DVB tuners, exposed as Linux `/dev/dvb/adapter*` devices |
| Concurrent MUXes | Up to three distinct MUXes, one per tuner; many viewers may share an active MUX |
| Video pipeline | Raw MPEG-TS only; Plex performs any required transcoding |
| Services | TV, radio, subtitles, and teletext where broadcast |
| Pre-tuning | Decayed favourite/channel-viewing score, with manual MUX-to-tuner pins overriding it |
| Recording | Deliberately deferred |
| Client integration | Plex via local-only HDHomeRun compatibility |
| Accounts | Local accounts with `admin` and `viewer` roles |
| Bootstrap | `admin` / `admin`, followed by mandatory password change before normal operation |
| Deployment | Docker-first, host networking, optional reverse proxy for the authenticated UI |
| HTTP/admin port | `6565` |
| UI | Full dark, data-rich browser operations app |

### Explicit non-goals for the first release

- DVB-C, DVB-S, DVB-S2, DiSEqC, or satellite/cable delivery.
- Conditional-access decryption, CAM/CI handling, or entitlement management.
- Video/audio decoding or in-process transcoding.
- Recording, scheduled recording, and series rules.
- Public exposure of HDHomeRun discovery or stream routes.

## 2. Architecture

```text
Plex on trusted LAN                 Web browser / reverse proxy
        |                                       |
HDHomeRun discovery + HTTP                  Authenticated API + SPA
        |                                       |
        +--------------- DVBZig ---------------+
                         |
       +-----------------+------------------+
       |                 |                  |
  DVB manager       MUX allocator       TS / service fan-out
       |                 |                  |
 /dev/dvb/*      tuner pins + score    PAT/PMT + selected PIDs
                         |
                       SQLite
```

### Core rules

1. A request for a service uses an existing tuner locked to its MUX whenever possible.
2. A manually pinned MUX never retunes automatically.
3. A MUX with an active viewer is never preempted by a favourite or scan task.
4. A different-MUX request may use an idle tuner; otherwise it must return a capacity error rather than disrupting existing viewing.
5. Per-service output contains the service's PMT, PCR, video/audio, selected subtitle/teletext PIDs, and a suitable PAT/PSI view—not only elementary video/audio PIDs.
6. HDHomeRun endpoints are available only from configured trusted CIDRs. The browser UI/API use authenticated sessions.

## 3. Work completed

### Project and runtime foundation — complete

- Zig project structure, build script, format/test target, and pinned Zig development version.
- Dockerfile and Compose file that pass `/dev/dvb` into the container and use host networking for future UDP discovery.
- Port `6565` configured as the application HTTP/admin port.
- Runtime configuration for data directory, HTTP port, and trusted networks.

### Milestone A web and security foundation — implemented

- Long-running HTTP server on the configured admin port, with health/readiness
  probes and static SPA assets.
- SQLite bootstrap and version-1 migration tracking in the configured data
  directory.
- First-run `admin` / `admin` bootstrap that requires a 12+ character password
  change before normal API access; passwords use Argon2id PHC encodings.
- HttpOnly, SameSite=Strict opaque sessions; set `DVBZIG_COOKIE_SECURE=1` when
  the endpoint itself is HTTPS. Forwarded headers are not trusted.
- Authenticated live `GET /api/adapters` and SPA fallback/replacement of the
  demo tuner list.

### DVB/MUX foundation — partially complete

- Discovery of Linux DVB frontend nodes using `/dev/dvb/adapterX/frontendY`.
- Verified on the development host: adapter 0, 1, and 2 each expose one frontend.
- Pure, unit-tested MUX allocation policy: reuse active MUX, choose idle tuner, preserve pinned and viewed MUXes.

### Persistence and received-MUX catalogue — implemented

- SQLite schema for:
  - users and roles;
  - DVB-T/T2 MUXes and PLP metadata;
  - stable channels keyed by DVB network/transport/service IDs;
  - manual tuner pins;
  - channel popularity scores.
- Completed scans upsert received MUXes using a stable delivery-system,
  frequency, and bandwidth identity, preserving their transmitter-plan name
  and last-seen timestamp across restarts.
- Authenticated `/api/multiplexes` and `/api/channels` endpoints expose the
  durable catalogue. The channel API is intentionally empty until a scan has
  decoded real PSI/SI service data; it does not show invented demo channels.

### EPG foundation and DVB EIT ingestion — implemented

- EPG source/programme tables are seeded with the `broadcast-eit` source.
- Scan service discovery now listens on EIT PID `0x12`, parses
  present/following and schedule tables, decodes DVB UTC and programme
  descriptors, and upserts matching events by stable DVB channel identity.
  Standard ISO/IEC 6937 DVB text (including ITV's EPG) and UK Freeview's
  BBC/DTG Huffman-coded EIT text (`0x1f` selector) are converted to UTF-8
  before titles and descriptions are stored.
- Authenticated `/api/epg/sources`, `/api/guide`, and
  `/api/channels/{id}/guide` endpoints expose source status and bounded guide
  rows to the operations UI.

### Web UI — Svelte component layer complete, API wiring in progress

- Responsive dark Svelte + TypeScript SPA with component-based navigation and a typed authenticated API client.
- Dashboard, channels, tuners, MUXes, scan, metrics, users, and settings views.
- Search, favourite toggles, tuner pin toggles, scan progress, responsive mobile navigation, and user-facing feedback.
- Live adapter state, received multiplexes, and the persisted channel catalogue
  come from authenticated APIs; guide rows are populated from broadcast EIT
  after scans. Users and settings retain their later-milestone work.

### Verification already performed

- `zig build test` passes.
- `zig build run` detects the three present DVB frontends.
- `cd web && npm run check && npm run build` passes.

## 4. Current status and limitations

Status as of 2026-11-28 (verified against the code and a live host; see
[AUDIT-2026-11-28.md](AUDIT-2026-11-28.md)). The server is a working live-TV
backend used with Plex.

| Capability | Status |
| --- | --- |
| Detect installed tuners, hot-plug | Working |
| SQLite storage and migrations | Working (ordered migrations from version 100) |
| First-run login/password change, sessions | Working; persistent, expiring sessions; sign-in throttling |
| HTTP API/static asset serving | Working; Plex-facing routes run concurrently with the API |
| DVB tuning/lock statistics | Working; signal history recorded every minute |
| UK scan | Working; waits for complete PAT/SDT/NIT; never erases known LCNs |
| PAT/PMT/SDT/NIT/EIT parsing | Working; PMT changes followed mid-stream |
| Raw TS service streaming | Working; shared MUX fan-out, per-viewer PID routing, key-frame fast start, tuner linger |
| HDHomeRun discovery/lineup | Working (UDP 65001, discover/lineup/status, /auto/vN) |
| Plex validation | In use on the development host |

## 5. Delivery roadmap

Milestones are ordered so that every stage is independently testable and moves toward Plex playback.

### Milestone A — long-running application and secure web foundation

**Goal:** make port 6565 useful and connect the already-built UI to real data.

- Add the long-running HTTP server.
- Serve the SPA and a health/readiness endpoint.
- Initialise the SQLite database and apply schema migrations.
- Implement first-run `admin` / `admin` flow and mandatory password change.
- Add login/logout, session cookies, CSRF protection, rate limiting, and admin/viewer authorization.
- Provide read-only `/api/adapters`, `/api/health`, and `/api/system` endpoints.
- Replace dashboard demo adapter state with API data.

**Acceptance:** a browser on the LAN can sign in on port 6565, see the three detected tuners, and a viewer cannot access administrative pages.

### Milestone B — DVB-T/T2 tune, metrics, and UK scan

**Goal:** lock a tuner, collect signal quality, and discover services from SW1A 1AA reception.

- Add Linux DVB frontend ioctl bindings and a small testable hardware abstraction.
- Support DVB-T/T2 frequency, bandwidth, modulation, FEC, transmission mode, guard interval, and T2 PLP selection.
- Read lock, strength, CNR/SNR, BER, and uncorrected-block statistics.
- Implement a cancellable UK UHF scan using postcode as a priority hint, not a hard-coded transmitter.
- Read raw 188-byte packets from DVR devices.
- Persist scan jobs, MUXes, scan errors, and live signal state.
- Wire scan and tuner pages to real data and WebSocket events.

**Acceptance:** an administrator starts a scan, sees live progress/signal updates, and can identify received DVB-T and DVB-T2 MUXes.

### Milestone C — PSI/SI parsing and channel catalogue

**Goal:** turn a multiplex into stable, usable channel records.

- Validate packet sync bytes and continuity counters.
- Parse PAT, PMT, SDT, NIT, CAT, EIT present/following, TDT/TOT; retain relevant service metadata.
- Track PMT version changes and update selected service PID sets safely.
- Create stable channel IDs from original-network ID, transport-stream ID, and service ID.
- Preserve user regional/favourite preferences across rescans.
- Add channel API and replace demo channel table data.

**Acceptance:** a scan produces a persisted channel list with LCNs, names, provider, MUX, delivery system, and PID metadata.

### Milestone D — raw MPEG-TS live streaming

**Goal:** stream a selected free-to-air service to a normal HTTP client.

- Maintain one reader per active MUX and fan its packets out to multiple clients.
- Build service PID sets and selected-program PAT/PMT output.
- Include PCR, video, audio, subtitles, teletext, and essential PSI/SI as applicable.
- Add `/api/channels/{id}/stream` and `/stream/{channel_id}` with `video/mp2t`.
- Add bounded per-client output buffers, disconnect slow clients safely, and clean up tuner users on disconnect.
- Emit stream, bitrate, continuity, and viewer metrics.

**Acceptance:** VLC or equivalent can play a raw TV service; switching to another service on the same MUX reuses the lock and has no retune delay.

### Milestone E — Plex / HDHomeRun compatibility

**Goal:** Plex can discover and watch DVBZig as a local tuner.

- Implement UDP HDHomeRun discovery responder on port 65001.
- Implement `discover.json`, `lineup.json`, and any additional required status/device metadata.
- Generate stable DeviceID, BaseURL, and lineup stream URLs.
- Restrict discovery and live-stream access to `DVBZIG_TRUSTED_NETWORKS`.
- Validate with Plex on the local LAN and record exact compatibility behaviour as automated checks where feasible.

**Acceptance:** Plex detects DVBZig or can be added by local URL, imports its channel lineup, and plays a channel without an external transcoder process started by DVBZig.

### Milestone F — operations polish

**Goal:** turn the prototype into an operable home service.

- WebSocket push events for tuner locks, scan progress, streams, and system alarms.
- Persisted favourites with decayed scores and admin MUX-to-tuner pins.
- Signal/bitrate/continuity history with 30-day retention and downsampling.
- Config backup/restore; database migration and recovery strategy.
- Structured logs, health/readiness endpoints, and Docker operational documentation.
- Reverse-proxy guidance: only UI/API may be proxied; HDHomeRun routes remain trusted-LAN-only.
- Failure handling for USB disconnect/reconnect, lock loss, invalid TS, and process restart.

**Acceptance:** a restart-safe, monitored Docker deployment exposes useful live operations data and recovers a disconnected tuner without corrupting channel data.

## 6. Later backlog

Do not begin these until live Plex playback is proven:

- Background EPG refresh, complete section-version tracking, retention pruning,
  and optional XMLTV import are tracked in [EPG_PLAN.md](EPG_PLAN.md).
- XMLTV import/export.
- Manual, scheduled, and series recordings with conflict resolution and storage management.
- Multi-user preferences and audit trail.
- Optional external identity provider support.
- Additional DVB delivery systems, only behind a clean tuner/delivery abstraction.

## 7. Immediate next steps

1. Implement Milestone A's HTTP server, SQLite migration bootstrap, and first-run authentication.
2. Serve the existing `web/` SPA from the application on port 6565.
3. Implement `/api/adapters` and replace dashboard/tuner demo data with live adapter discovery data.
4. Add tests for configuration, database bootstrap, login/session boundaries, and API authorization.
5. Start Milestone B only after the admin UI can start and report scan jobs.

## 8. Developer test commands

```sh
zig build test
zig build run
cd web && npm run check && npm run build
```

Until the HTTP server is implemented, inspect the UI from another LAN machine with a temporary static server:

```sh
cd web
python3 -m http.server 6565 --bind 0.0.0.0
```

Then visit `http://<DVBZIG-HOST-IP>:6565`. This renders demo data only; it is not a substitute for the planned authenticated application server.
