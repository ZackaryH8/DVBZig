# DVBZig codebase notes

Historical deep-dive notes taken 2026-07-27. **Most of §6 has since been
fixed; see [AUDIT-2026-11-28.md](AUDIT-2026-11-28.md).** The tree was actively changing
while they were written, and the warm-MUX control-plane refactor since then has
superseded several ownership, HTTP, and migration details below. Treat line
numbers and roadmap statements as archival context; use
[`CONTROL_PLANE.md`](CONTROL_PLANE.md) for current tuner/MUX behavior.

Verified during this pass: `zig build` and `zig build test` both pass with the
Zig 0.16.0. A `zig build run` instance was
live on port 6565 serving real data from three USB tuners.

---

## 1. What the thing is

Self-hosted UK **DVB-T/DVB-T2** live-TV backend in Zig. It owns the tuners,
routes raw MPEG-TS, serves a dark Svelte operations SPA, and is intended to
eventually expose a **local-only HDHomeRun surface** so Plex can use it as a
tuner. Recording, transcoding and decoding are explicitly out of scope for v1.

Core performance premise: a tuner locks a **multiplex**, not a channel. Every
service on that MUX shares one frontend and one transport stream, so switching
channels within a MUX must be instant.

Deployment target is Docker on a native Linux host, `network_mode: host`,
`/dev/dvb` bind-mounted, HTTP/admin on **6565**, HDHomeRun discovery reserved for
UDP **65001**.

## 2. Repository map

```
build.zig / build.zig.zon   Zig 0.16.0, one exe + one test step; httpz is a *path*
                            dependency at vendor/httpz; links system sqlite3.
src/                        All backend Zig.
db/schema.sql               Canonical schema (documentation copy).
src/schema.sql              Byte-identical embedded copy — @embedFile cannot
                            reach outside the source package root.
web/                        Svelte 5 + TS + Vite SPA. Built to web/dist.
scripts/build_uk_dtv_tables.py
                            Generates data/dtv-tables/uk/transmitters.json AND
                            src/dvb/uk_transmitters.zig from a transmitter CSV.
data/                       Runtime SQLite + generated transmitter JSON.
.local-data/                The data dir the dev-host instance actually uses.
vendor/httpz, zig-pkg/      Vendored HTTP framework + a global Zig package cache.
tmp.DZGpuyeuPB/             Scratch: a downloaded Zig 0.16.0 toolchain + httpz copy.
docs/                       Plan, handoff, EPG plan, production-readiness audit.
```

`zig-pkg/` contains jetzig/jetquery/zmpl/pg etc. — leftovers from evaluating
Jetzig. Nothing in `build.zig.zon` references them; only `vendor/httpz` is used.

## 3. Module-by-module

### Runtime entry
- `src/main.zig` — loads config, prints adapter diagnostics once, builds
  `http.App`, calls `http.serve`. Its `test {}` block is the root of the whole
  test suite (it `_ = @import(...)`s every tested module).
- `src/config.zig` — env only: `DVBZIG_TRUSTED_NETWORKS`, `DVBZIG_HTTP_PORT`
  (default 6565), `DVBZIG_DATA_DIR` (default `/var/lib/dvbzig`),
  `DVBZIG_COOKIE_SECURE`. `X-Forwarded-*` is deliberately never trusted.
  Note `DVBZIG_DVB_GID` in `docker-compose.yml` and `PUID`/`PGID` are read by
  `docker/entrypoint.sh`, not by the app.

### HTTP layer (`src/http.zig` facade → `src/http/`)
- `server.zig` — httpz configured with **one worker, one connection, one
  thread**. That is deliberate: it keeps SQLite + session ownership serial. It
  also means every request is serialized behind the slowest one.
- `app.zig` — the long-lived `App` struct: allocator, `std.Io`, settings,
  `Database`, `auth.Store`, `scan.Manager`, `metrics.Registry`,
  `dvb.PinnedMuxManager`, `*tuner.Manager`, `*device_monitor.Monitor`,
  `mux_stream.Manager`, `streams.Registry`. On init it discovers adapters,
  reconciles the tuner manager, starts the device monitor, seeds `admin`/`admin`
  if no users exist, and **restores persisted tuner pins** by re-tuning them.
  `selectedScanPlan()` / `selectedTarget()` build a `dvb.ScanPlan` from the one
  or two transmitter sites stored in `app_settings`.
- `routes.zig` → `routes/{web,auth,access,api,scans}.zig`; `response.zig` is the
  tiny `text/json/empty` helper (always sets `X-Content-Type-Options: nosniff`).
- `routes/helpers.zig` — `session()`, `normalAccess()` (blocks everything while
  `must_change_password`), `admin()`, `validUsername()`, `validGuideTimestamp()`
  (strict 20-char `...Z` RFC3339, offsets rejected).

### DVB hardware (`src/dvb.zig` → `src/dvb/` — the heart of the project)
Raw Linux DVB UAPI, no libdvbv5. Ioctl request numbers are *computed* from the
target ABI (`readIoctl`/`writeIoctl`) rather than hard-coded, so 32/64-bit is
handled. Notable pieces:
- `discover()` — walks `/dev/dvb/adapter{0..31}/frontend{0..7}`, reads
  `FE_GET_INFO`, DVBv5 `DTV_ENUM_DELSYS`/`DTV_API_VERSION`, signal stats, plus
  USB identity from `/sys/class/dvb/dvbN.frontendM/device/*`.
- `SignalMetrics` — DVBv5 packed `dtv_fe_stats` decoding (`statValue`, 9 bytes
  per stat starting at byte 17) with DVBv3 legacy ioctl fallbacks. CNR is
  millidecibels, BER is errors-per-billion — no floats in the JSON API.
- `tuneAndWaitForLock()` — full property set (delsys, freq, bandwidth, FEC,
  modulation, transmission mode, guard, hierarchy, inversion, T2 `stream_id`)
  with a 4-property fallback for stubborn drivers; then 12 × 100 ms lock polls
  with a cancellation callback.
- `PinnedMuxManager` — a "pin" holds the frontend descriptor **open forever** and
  a detached watchdog re-tunes if lock is lost. Slots are never overwritten
  while a departing worker still owns the fd (`TunerReleaseInProgress`).
- `LiveSession` — per-service PID filtering. `sharedFilter()` is the shared-MUX
  variant (no device I/O, filters an already-read batch). `selectedPat()`
  rewrites PAT into a valid single-program section with a recomputed CRC32 so
  players don't try to open filtered-out services.
- `MuxSource` — one locked frontend reading the whole MUX; `openPinned()`
  attaches demux/DVR to a frontend a pin already holds, without tuning it.
- `PmtCollector` — assembles the PMT and extracts PCR + elementary PIDs.
- `scanUkUhfOnFrontend()` — two deliberate phases: (1) RF pass over every plan
  target recording locks, (2) re-tune each *received* MUX and sample PSI. Split
  so a later frequency can't starve an earlier one of service discovery.
- `collectPsi()` — bounded DVR sampling (max 600 reads); stops early once a
  discovered service has an LCN **and** ≥48 EIT events have been collected.

### PSI/SI (`src/psi.zig` → `src/psi/`)
Bounded, allocation-free section parser for PIDs 0x00 (PAT), 0x10 (NIT), 0x11
(SDT), 0x12 (EIT). Handles continuity counters, pointer fields, arbitrary packet
boundaries, and only commits a section after its MPEG-2 CRC32 validates.
- NIT **actual and other** (`0x40`/`0x41`) are both parsed for the UK DTG
  logical-channel descriptor (`0x83`, 10-bit LCN, visibility in bit 15).
- EIT tables `0x4e`–`0x6f`; MJD/BCD → RFC3339 UTC text via a Howard-style
  `civilFromDays`. Short-event, extended-event, component (audio description
  and subtitles) and content (categories) descriptors are decoded.
- Text handling is the subtle part: `decodeDvbText` first runs UK Freeview
  BBC/DTG Huffman decompression when the text starts with `0x1f`, then converts
  ISO/IEC 6937 (the DVB default table) to UTF-8, emitting Unicode **combining**
  marks because ISO-6937 sends diacritics *before* the base letter. The other
  selectors of EN 300 468 tables A.3/A.4 cover ISO 8859 (`iso8859_tables.zig`,
  generated by `scripts/build_iso8859_tables.py`), UCS-2 and UTF-8; Korean and
  Chinese tables keep only their ASCII. The `0x8A` line break becomes a newline
  in descriptions and a space in names and titles.
- `src/psi/uk_huffman.zig` + `src/psi/uk_huffman_tables.zig` (5.2k lines, generated) —
  the two BBC/DTG static Huffman codebooks, selected by the byte after `0x1f`.

### Ownership and lifecycle
- `src/control/mux_manager.zig` — the authoritative control plane. It owns
  warm-pin intent, chooses a shared/idle source for service requests, runs a
  daemon-owned reconciliation loop, and safely drains released pinned hubs.
- `src/control/tuner_manager.zig` — **the single source of truth for frontend
  ownership**. `Owner = { idle, scan, pin, stream }`; `reconcile()` refreshes
  presence but never steals an active lease; `releasePinIfStopped()` bridges the
  asynchronous pin-watchdog teardown.
- `src/control/device_monitor.zig` — 500 ms polling reconciliation of `/dev/dvb` (a
  deliberate baseline; udev/inotify would only be a wake-up optimisation), logs
  frontend add/remove.
- `src/control/mux_stream.zig` — the fan-out. Up to 8 hubs × 8 clients. One reader
  thread per hub; each client gets a bounded 48 KB ring (`188 × 256`). A client
  that can't keep up is marked `closing` rather than stalling the hub. Hubs that
  own their lease release it when the last client leaves; `openPinned` hubs
  never touch the pin's reservation and reject new joins once a warm pin is
  releasing.
- `src/control/streams.zig` — in-memory registry of live HTTP stream sessions (channel,
  client IP, user agent, bytes, duration) for the admin `/api/v1/streams` view. `POST /api/v1/streams/:id/end` ends one
  (`App.endStream`): the worker sends the terminating chunk, or its socket is shut down if
  it is blocked on a client that stopped reading. DVBZig TV tags its stream URL with
  `?viewer=<random token>` and then asks `GET /api/v1/streams/notices/:token` why it stopped,
  which is how an administrator's message reaches the screen.
- `src/control/scan.zig` — one scan at a time, fixed-size `State` so the HTTP route can
  snapshot it safely, cancellation via the progress callback, and a **separate
  SQLite connection on `std.heap.c_allocator`** so a completed scan persists even
  if the browser disconnects.
- `src/mux.zig` — the pure MUX-allocation policy (reuse locked MUX → idle tuner
  → lowest-priority non-pinned, never preempt viewers or pins). Well tested but
  currently **not wired into anything** except its own tests; the real allocation
  lives in `tuner_manager` + the `channelStream` route.

### Persistence (`src/db.zig` → `src/db/`, `src/schema.sql`)
Hand-written `extern fn` bindings to system sqlite3 — no wrapper library.
Tables: `users`, `app_settings`, `multiplexes`, `channels`, `tuner_pins`,
`channel_popularity`, `tuner_signal_samples`, `epg_sources`, `epg_programmes`,
`schema_migrations`.
- Stable IDs: multiplexes keyed by `mux-{delivery}-{freq}-{bandwidth}`, channels
  by `(original_network_id, transport_stream_id, service_id)` — so rescans
  update rather than duplicate.
- EIT upsert is idempotent on `(source_id, channel_id, event_id, start_at)` and
  only inserts when the channel already exists (`WHERE EXISTS`). A guide grab
  then replaces each three-hour EIT segment that arrived whole
  (`psi/EitSchedule.zig`, `removeDroppedProgrammes`); parts that did not arrive
  whole are only added to. It also learns CRID authorities from SDT actual and
  other.
- Signal samples are pruned to 7 days on every write.
- The connection uses WAL and a busy timeout. The adapter-only `tuner_pins`
  table is migrated transactionally to `{adapter_index, frontend_index}`;
  several older additive schema upgrades remain compatibility helpers.

### Transmitter plans
`src/dvb/uk_transmitters.zig` is **generated** (16.6k lines): **1,163 sites** across
**79 transmitter groups**, each with lat/lon (OSGB36→WGS84 converted in the
Python script) and up to six national multiplexes. The operator picks one or two
site keys in Settings; `App.selectedScanPlan()` merges them (`ScanPlan` is a
fixed 12-target array, deduped by frequency+delivery system). The postcode is a
*hint* only — nothing currently ranks sites by it.

### Auth (`src/auth.zig`)
Argon2id (`interactive_2id`) PHC strings; 64-hex opaque session tokens from
`io.randomSecure`; HttpOnly + SameSite=Strict cookies, `Secure` only when
`DVBZIG_COOKIE_SECURE=1`. Sessions are a fixed 64-slot in-memory array — they
do not survive a restart, they never expire, and there is no login throttling.

### Web (`web/`)
Svelte 5 + TS, built by Vite to `web/dist/{index.html,app.css,app.js}` (fixed
filenames so the Zig static handler can serve three literal paths). Dev server
proxies `/api`, `/healthz`, `/readyz` to `127.0.0.1:6565`.
Views: dashboard, channels, guide, tuners, multiplexes, scan, metrics, users,
settings. `lib/api.ts` is the single typed client; `lib/live-actions.ts` is a
store that overlays "this touches live DVB state" feedback.

## 4. HTTP surface (current)

| Auth | Route |
|---|---|
| none | `GET /healthz`, `GET /readyz`, `GET /`, `/index.html`, `/app.css`, `/app.js` |
| none | `POST /api/auth/login` |
| session | `POST /api/auth/logout`, `GET /api/me`, `POST /api/auth/bootstrap-password`, `POST /api/auth/password` |
| session | `GET /api/adapters`, `/api/tuner-pins`, `/api/tuners/:i/status`, `/api/multiplexes`, `/api/channels`, `/api/epg/sources`, `/api/guide`, `/api/channels/:id/guide`, `/api/metrics`, `/api/tuner-signal-history`, `/api/settings`, `/api/transmitter-sites`, `/api/scans/current` |
| admin | `PUT/DELETE /api/tuners/:i/pin`, `GET /api/streams`, `PUT /api/settings`, `PUT /api/scan-plan`, users CRUD, `POST /api/scans`, `POST /api/scans/current/cancel` |
| **trusted network, no session** | `GET /api/channels/:id/stream` |

The stream route is intentionally not cookie-authenticated (VLC/Plex open the
URL outside the browser cookie jar); `DVBZIG_TRUSTED_NETWORKS` is its only
boundary. It responds `video/mp2t` with chunked framing, disowns the socket and
hands it to a detached worker thread.

**No HDHomeRun anything yet** — no UDP 65001 responder, no `discover.json`, no
`lineup.json`, no M3U/XMLTV export. That is the single biggest gap against the
stated product goal.

## 5. Live state on this host (2026-07-27)

Three adapters (0/1/2), one frontend each. Selected sites: `belmont:12000` +
`tacolneston:12403`. Example postcode SW1A 1AA.
`.local-data/dvbzig.sqlite3` held 10 multiplexes, 159 channels, ~14.6k EPG
programmes, 2 tuner pins (adapter 0 → C22 BBC A, adapter 1 → C28 BBC B) and
~1.3k signal samples. `data/dvbzig.sqlite3` is a stale near-empty copy from the
Docker-style path.

Because two transmitters are enabled, the catalogue now contains **duplicate
LCNs** (LCN 1 is both "BBC ONE Yk&Li" and "BBC ONE East"). The channel-mapping /
regional-preference layer the audit calls for does not exist yet, so this is
visible in the UI and would be visible to Plex.

## 6. Things I noticed that are worth acting on

Ordered roughly by how much they'd bite.

1. **Post-`disown()` error paths in `channelStream` will panic.** httpz's
   `Response.disown()` sets `written = true`, and `Response.header()` asserts
   `written == false`. `routes/api.zig` calls `reply.json(res, 503, ...)` after
   `try res.disown()` when `app.streams.start()` returns null (registry full).
   That is an assertion failure in Debug/ReleaseSafe, not a bad response. Reserve
   the stream slot *before* writing headers.
2. **`/api/metrics` reports no HTTP counter and `recordRequest()` is never
   called.** `metrics.Registry.http_requests_total` is only incremented in its
   own unit test, and the route hand-writes JSON that omits the `http` object
   entirely. `http_json.operationMetrics()` — which *does* render it — is dead
   code. The README's claim that the Metrics view shows "HTTP request count" is
   therefore wrong.
3. **Fixed-size JSON buffers.** Every route does `res.arena.alloc(u8, N)` +
   `std.Io.Writer.fixed`. Overflow returns an error mid-response rather than
   growing. Current headroom: channels 64 KB (159 channels ≈ 32 KB — roughly
   half consumed already), guide 512 KB (capped at 2,000 rows), transmitter
   sites 512 KB (1,163 sites ≈ 230 KB). Adding a third transmitter or richer
   channel rows will hit the channels buffer first.
4. **Doc drift is significant.** `docs/PROJECT_PLAN.md` §4 still lists SQLite,
   HTTP, auth, scanning and PSI parsing as "Not implemented yet" while §3
   directly above describes them as done. `docs/HANDOFF.md` says the process
   "prints diagnostics and exits" and that `db/schema.sql` "is not yet applied by
   code" — both false. The audit's "seven-MUX Belmont-only table" is superseded
   by the 1,163-site generated table. `ScanPage.svelte` still hard-codes
   "Belmont DVB-T/T2 scan" in its heading.
5. **IPv4-only trusted-network check.** `trustedStreamClient` maps IPv6 via
   `Ip4Address.fromIp6` and otherwise returns false; the default
   `DVBZIG_TRUSTED_NETWORKS` advertises `::1/128` which can never match.
6. **Sessions.** In-memory, 64 slots, no expiry, no rotation, no login rate
   limit, no CSRF/origin check. All flagged in the audit; all still true.
7. **`dvb.discover()` runs on nearly every request** (adapters, tuner status,
   pin set/clear, stream, metrics). It opens and closes every `/dev/dvb` node
   plus several sysfs files each time, on the single HTTP worker. The
   `device_monitor` already maintains a reconciled view — routes could read that
   instead.
8. **Remaining duplicated policy code.** `mux.Allocator` is test-only; the
   live allocator is the control plane. `src/schema.sql` and `db/schema.sql`
   remain intentionally mirrored because Zig embeds the source-tree copy.
9. **`data/` is in `.gitignore`, but `data/dtv-tables/uk/transmitters.json` is a
   generated build input that lives there.** If this ever becomes a git repo, the
   generator's JSON output is excluded while its `.zig` output (in `src/`) is
   tracked — an easy way to get them out of sync.

## 7. Commands

```sh
zig build test          # unit tests (root is src/main.zig's test block)
zig build run           # run against DVBZIG_DATA_DIR
zig build               # produces zig-out/bin/dvbzig
cd web && npm install && npm run dev      # Vite dev server, proxies to :6565
cd web && npm run check && npm run build  # svelte-check + dist/
docker compose up --build
python3 scripts/build_uk_dtv_tables.py <transmitters.csv>   # regenerates both tables
```

## 8. Roadmap position

Milestones A (web/auth foundation), B (tune/metrics/scan), C (PSI + channel
catalogue) and most of D (raw TS streaming with shared-MUX fan-out) are
implemented. **Milestone E (HDHomeRun/Plex) has not been started**, and the
audit's structural items — one authoritative MUX/tuner manager owning *all*
paths, stream-lifecycle ownership, `/api/v1` versioning, real migrations,
channel mapping for duplicate LCNs — remain open. The recommended sequence in
`docs/PRODUCTION_READINESS_AUDIT.md` §"Recommended delivery sequence" is still
the right order to work through.
