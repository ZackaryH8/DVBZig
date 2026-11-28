# Production-readiness audit and agreed direction

Last updated: 2026-07-27

## Verdict

DVBZig has a useful DVB-T/T2 foundation: Linux frontend discovery, Belmont
scanning, PAT/SDT/NIT/PMT and partial EIT handling, SQLite persistence, session
authentication, an operations UI, and an initial shared-MUX raw MPEG-TS path.
It is not yet a continuously reliable home-media-server backend or an
HDHomeRun/Plex replacement.

`zig build test`, `npm run check`, and `npm run build` passed during this audit.

## Agreed product direction

1. Implement HDHomeRun compatibility, including LAN-only UDP discovery, stable
   device identity, `discover.json`, lineup/status endpoints, and Plex
   contract testing.
2. Replace the independent scan, pin, and stream lease mechanisms with one
   authoritative MUX/tuner manager.
3. Import all UK-prefixed transmitter files from the upstream `dtv-scan-tables`
   project as predefined multiplex plans. Pin the upstream revision and retain
   source/licence metadata so updates are reproducible.
4. Use a postcode to _rank_ plausible transmitters, never to hard-select one.
   Operators may enable one or more transmitter profiles. A profile is a named
   transmitter plus its predefined MUXes and scan priority.
5. Support simultaneous use of multiple transmitters. The MUX manager allocates
   each requested MUX independently, so a viewer may watch Sandy Heath while
   another watches Tacolneston whenever tuners are available. Service identities
   remain DVB-stable; a separate channel-mapping layer resolves duplicate LCNs
   and lets the operator select the preferred regional variant.
6. Discover actual `(adapter, frontend, demux, DVR, CA, net)` resources rather
   than assuming `frontend0`, `demux0`, or `dvr0`.
7. Add device add/remove monitoring, structured lifecycle logs, and graceful
   stream/scan failure handling. In Docker this requires testing the chosen
   `/dev/dvb` mount and device-cgroup policy with real hot-plug hardware; a
   periodic reconciliation fallback is required even when udev/inotify events
   are available.
8. Version and reorganise the HTTP API beneath `/api/v1/`; split oversized route
   modules by resource and action.
9. Make the web UI operationally complete: clear error/warning states, live
   status updates, safe destructive-action confirmation, and an organised,
   accessible workflow. Browser E2E tests are explicitly not a priority; retain
   focused unit/integration tests for the backend contracts.
10. Complete the Zig ownership, cancellation, file-descriptor, allocator, and
    worker-lifecycle work required for safe long-running operation.

## Priority blockers

| Area | Current state | Missing / risk | Severity | Implementation proposal | Completion tests |
|---|---|---|---|---|---|
| HDHomeRun and Plex | No discovery responder or HDHomeRun HTTP surface exists. | Plex cannot discover or use DVBZig. | Critical | Add a dedicated HDHomeRun module with a persisted device ID, trusted-network policy, UDP port 65001 responder, `discover.json`, lineup and status endpoints. | UDP discovery fixture; JSON contract tests; Plex discovery, lineup import, playback, busy-tuner and multi-client checks. |
| Frontend ownership | Pins, scans, stream leases, and the pure allocator are independent. | A scan can retune a pinned frontend; conflict handling is not authoritative. | Critical | Create `TunerManager`/`MuxManager` as the sole owner of frontend state and leases. It handles sharing, pins, scans, priorities, cancellation, loss, and release. | Stream/pin/scan contention matrix; same-MUX sharing; all-tuners-busy; cancellation; unplug/replug. |
| Stream lifecycle | The HTTP response is disowned before all stream setup failures are resolved. | A failure can leave a client with a false 200 response or leak a socket/lease. | Critical | Reserve all stream resources before writing headers; make one scoped worker own socket, client, MUX lease, and metrics cleanup. | Inject every setup failure after MUX acquisition and assert exactly-once close/release. |
| UK MUX plans | The scanner and live tuner use a seven-MUX Belmont-only table. | Postcode is not used to choose a transmitter; other UK transmitters and manual MUXes do not work. | High | Import UK plans from `dtv-scan-tables`, persist predefined MUXes and transmitter profiles, then add manual MUX creation and NIT-driven expansion. | Fixture plans from multiple transmitters; postcode ranking; dual-transmitter scan/allocation; manual MUX and NIT discovery. |
| Multi-frontend discovery | Discovery stops at the first missing frontend and reports only `*0` nodes. | Multi-frontend adapters and CA/network nodes are inaccurately represented. | High | Enumerate all device nodes and bind every demux/DVR/CA/net resource to its frontend. | Fake sysfs/dev-tree tests for sparse and multi-frontend adapters. |
| TS correctness | Basic PID filtering and PAT rewriting exist. | No byte resync, PMT CRC/version handling, stream continuity/PCR metrics, or robust malformed-packet policy. | High | Introduce a stateful TS reader and PSI tracker with atomic PID-set updates and bounded observable client queues. | Corrupt/truncated packet corpus; PMT version changes; continuity loss; slow client and disconnect stress. |
| Security and API | Argon2id and HttpOnly strict cookies exist. Routes are flat and sessions are in-memory. | No session expiry/rotation, login throttling, CSRF/origin policy, IPv6 CIDR support, API versioning, or OpenAPI contract. | High | Add `/api/v1`, resource modules, consistent error schema, expiring sessions, rate limits, CSRF/origin checks, and IPv4/IPv6 CIDR parsing. | Authentication boundary, rate-limit, expiry/revocation, IPv6, and API compatibility tests. |
| Persistence | SQLite stores catalogue and EPG data. | Migrations are not immutable/transactional; no WAL/busy policy, backup, corruption recovery, or atomic scan commit. | High | Use numbered transactional migrations, WAL/busy timeout, backup/export, integrity checks, and transactional scan writes. | Historical migration, interrupted migration, locked DB, corruption, and restart-recovery tests. |
| EPG and channel model | EIT rows and DVB-stable services are persisted. | No background refresh, source precedence, XMLTV, stale cleanup, channel mappings, regional preference, tags, icons, or favourites. | High | Add channel mappings and transmitter-aware regional priority; then add idle-tuner EIT refresh and explicitly mapped XMLTV import. | Rescan-preservation, duplicate LCN, DST, partial EIT, source precedence, and XMLTV mapping tests. |

## Further work

- Device resilience: hot-plug monitoring, USB-reset/recovery policy, lock-loss
  handling, and operator diagnostics.
- Streaming protocols: durable M3U and XMLTV endpoints, plus only the extra
  protocols that Plex or local clients demonstrably require.
- Operations: structured logs, per-stream bitrate/queue/continuity metrics,
  actionable readiness, and push status updates.
- Deliberately later: recording, timeshift, and FFmpeg/transcoding. These are
  necessary to compete broadly with TVHeadend but should wait until reliable
  Plex live playback is proven.

## Docker hot-plug strategy

This is expected to work on a native Linux Docker host, but it must be designed
as a deployment feature rather than assumed from the current `devices:` entry.
Docker grants devices present at container creation to the device cgroup; its
own documentation recommends a broader `device_cgroup_rules` entry when devices
are added later. Compose also supports those rules directly.

Use this staged approach:

1. Bind-mount the `/dev/dvb` directory into the container rather than mapping
   it only as a one-time device entry. Confirm host mount propagation supports
   the selected mode; use a Linux host, not Docker Desktop.
2. Permit DVB character devices with the least broad rule that works on the
   target hosts. Linux DVB normally uses character-device major `212`, so the
   initial production test configuration should use `c 212:* rwm` and be
   documented as a host-level security trade-off.
3. Keep the container unprivileged and retain the existing group mapping; do
   not use `privileged: true` merely to solve device discovery.
4. Inside DVBZig, watch `/dev/dvb` with inotify when available and reconcile
   the discovered topology periodically. The reconciliation pass is the source
   of truth, since events can be missed during startup or mount changes.
5. On removal, mark the frontend unavailable, stop dependent MUX workers,
   close descriptors, record the reason, and return a recoverable tuner-lost
   error. On addition, inspect capability and stable USB identity before making
   it allocatable.

Validate with physical unplug/replug of each USB tuner while the container is
running. Test node visibility, open permissions, inotify/reconciliation,
stream termination, scan cancellation, and successful reallocation after
reconnection.

## Recommended delivery sequence

1. Design and implement the single MUX/tuner manager.
2. Correct device discovery and add device monitoring/reconciliation.
3. Add imported UK predefined MUX plans, postcode ranking, transmitter-profile
   configuration, manual MUXes, and NIT expansion.
4. Harden transport-stream fan-out and stream ownership.
5. Implement and validate HDHomeRun/Plex support.
6. Rework `/api/v1` and split route/resource modules; then make the UI reflect
   live states, warnings, failures, and operations.
7. Add persistence, security, EPG, observability, and long-running-engineering
   hardening.
8. Begin recording, timeshift, and optional transcoding only after live playback
   is stable.

## Relevant current implementation

- `src/dvb.zig`: discovery, tune, scan, pinning, TS source/filter primitives.
- `src/mux_stream.zig`: current MUX fan-out and client queues.
- `src/scan.zig`: scan worker and persistence bridge.
- `src/http/routes/api.zig`: current live-stream and operations endpoints.
- `src/http/routes/scans.zig`: scan conflict check.
- `src/db.zig` and `src/schema.sql`: SQLite bootstrap and catalogue schema.
