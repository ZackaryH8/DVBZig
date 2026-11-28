# DVBZig engineering handoff

Last updated: 2026-07-26

## What this project is

DVBZig is a Docker-first, UK free-to-air **DVB-T/T2** backend for three Linux DVB USB tuners. It will provide a dark browser operations UI and local-only HDHomeRun compatibility for Plex. The initial release is live TV only; recording and transcoding are explicitly deferred.

Read [PROJECT_PLAN.md](PROJECT_PLAN.md) for the full product contract and milestone roadmap.

## Current state

> Historical note: the bullets below describe the very first foundation and are
> kept for context. For the current state read [PROJECT_PLAN.md](PROJECT_PLAN.md)
> §4 and [AUDIT-2026-11-28.md](AUDIT-2026-11-28.md).

The repository started as a buildable Zig foundation and a visual/UI prototype:

- `src/dvb.zig` discovers `/dev/dvb/adapterX/frontendY`; it has been verified on this host with adapters 0, 1, and 2, one frontend each.
- MUX selection lives in `src/control/mux_manager.zig` (the old test-only `src/mux.zig` has been removed).
- `src/config.zig` reads `DVBZIG_HTTP_PORT` (default **6565**), `DVBZIG_TRUSTED_NETWORKS`, and `DVBZIG_DATA_DIR`.
- `db/schema.sql` models users, MUXes, stable DVB service identities, manual tuner pins, and channel popularity. It is applied on every start (embedded as `src/schema.sql`).
- `web/` is a responsive Svelte + TypeScript application with dashboard, channels, tuners, MUXes, scan, metrics, users, and settings. It authenticates against the real API; the Metrics view polls `/api/metrics` for process, request, frontend, catalogue, and scan counters, while later DVB views retain intentional placeholders until their APIs exist.
- `Dockerfile` and `docker-compose.yml` use host networking and pass `/dev/dvb` into the container. The process is a long-running HTTP/HDHomeRun server and shuts down cleanly on SIGTERM.

## Required product constraints

- UK DVB-T and DVB-T2 only; postcode scan hint: `SW1A 1AA`.
- Three tuners means up to three different active MUXes. Many clients may share one MUX.
- Stream raw MPEG-TS only. Plex handles transcoding.
- Include TV/radio and available subtitles/teletext.
- User roles: `admin`, `viewer`.
- Bootstrap credentials are `admin` / `admin`, but a password change must be mandatory before normal operation or HDHomeRun streaming is enabled.
- HTTP/admin port is **6565**.
- HDHomeRun/Plex is LAN-only. Discovery stays on UDP **65001** and must be limited to configured trusted CIDRs. Never expose it through a public reverse proxy.
- UI/API may support a reverse proxy; only trust forwarded headers from explicitly configured proxy addresses.
- Manual MUX pins override favourite scoring. Favourite scores decay over time.

## First task: Milestone A

Implement a secure, long-running HTTP application that serves the existing UI and exposes real adapter data.

### Implementation status

The Milestone A vertical slice is now implemented. `src/http.zig` owns the
long-running server and static assets; `src/db.zig` applies migration version 1
and bootstraps SQLite; and `src/auth.zig` supplies Argon2id password hashes and
opaque, HttpOnly session cookies. The SPA presents sign-in and mandatory
password-change gates before loading live adapter data. The next agent should
run the Docker acceptance smoke test on the DVB host, then begin Milestone B;
do not add scanning or streaming work to the HTTP/auth layer.

### Deliverables

1. HTTP server listening on configured port 6565.
2. Static serving for `web/index.html`, `web/app.css`, and `web/app.js`.
3. SQLite database initialization in `DVBZIG_DATA_DIR`; apply `db/schema.sql` with a migration/version strategy.
4. `GET /healthz` and `GET /readyz` endpoints.
5. `GET /api/adapters` returning the live output of the existing adapter-discovery code.
6. First-run setup/login flow:
   - create `admin` with bootstrap password only if no users exist;
   - force the password change before any normal UI/API access;
   - hash passwords with a modern password hash; never store clear text;
   - session cookie must be `HttpOnly`, `SameSite`, and `Secure` when HTTPS is in use.
7. Authorization middleware enforcing `admin` vs `viewer`.
8. Update the SPA to fetch `/api/adapters` and replace its hard-coded tuner list when the endpoint is available.

### Suggested endpoints

| Method | Path | Auth | Purpose |
| --- | --- | --- | --- |
| `GET` | `/healthz` | none | process liveness |
| `GET` | `/readyz` | none | DB initialized and service ready |
| `GET` | `/` | session | SPA entry point |
| `POST` | `/api/auth/login` | none | establish session |
| `POST` | `/api/auth/logout` | session | remove session |
| `POST` | `/api/auth/bootstrap-password` | bootstrap session | mandatory first password change |
| `GET` | `/api/me` | session | current user and mandatory-action state |
| `GET` | `/api/adapters` | session | live adapter/frontend data |

## Definition of done for the handoff task

The following should work on the DVB host:

```sh
zig build test
docker compose up --build
```

From another trusted-LAN machine, opening `http://<dvbzig-host-ip>:6565` should:

1. display a first-run login/setup flow;
2. reject normal access until `admin` changes the bootstrap password;
3. subsequently display the dashboard;
4. show three detected tuner frontends from `/api/adapters` rather than demo-only tuner data;
5. deny an unauthenticated request to `/api/adapters`.

Add focused tests for DB initialization, authentication/authorization, and the adapter endpoint. Do not implement scanning or MPEG-TS output in this milestone.

## After Milestone A

Move to DVB tuning and scanning:

1. Add Linux DVB frontend ioctl bindings behind a hardware abstraction.
2. Tune DVB-T and DVB-T2 MUXes; record lock, strength, CNR/SNR, BER, and uncorrected blocks.
3. Add a cancellable UK UHF scan using the postcode only as a priority hint.
4. Read DVR transport-stream packets and parse PAT/SDT/NIT plus EIT
   present/following and schedule sections.
5. Persist discovered MUX/channel data and broadcast EIT guide rows, then
   connect the scan/channel/guide UI to real APIs.

Only after that should service-filtered MPEG-TS output and HDHomeRun/Plex discovery be implemented.

## Important implementation notes

- The host currently does **not** have `zig` on `PATH`. The repository pins a Zig development build in `build.zig.zon`; Docker downloads that build. Use the project toolchain or Docker for local verification.
- Jetzig was considered but intentionally not adopted yet: it requires Zig master and its documented database layer currently targets PostgreSQL rather than the project-required SQLite. A small Zig HTTP layer or a carefully pinned framework is acceptable; do not change databases merely to fit a framework.
- The UI can temporarily be previewed with `cd web && python3 -m http.server 6565 --bind 0.0.0.0`; this is demo-only and has no auth or API.
- Use `cd web && npm install && npm run dev` for frontend development. Docker runs the typed check and builds static Svelte output, which Zig serves in production.
- Do not start FFmpeg for raw streaming. Do not decode media.
- Do not allow a scan, favourite policy, or MUX allocation to interrupt an active viewer or a manual MUX pin.

## Relevant files

| File | Why it matters |
| --- | --- |
| `README.md` | quick project orientation |
| `docs/PROJECT_PLAN.md` | full scope, status, and milestones |
| `src/main.zig` | current app startup and adapter diagnostic output |
| `src/config.zig` | runtime config and port 6565 default |
| `src/dvb.zig` | current real hardware discovery, scan tuning, PSI/EIT collection |
| `src/psi.zig` | PAT/SDT/NIT and EIT section parsing |
| `src/db.zig` | SQLite catalogue, EPG upserts, and guide queries |
| `src/mux.zig` | MUX allocation behaviour and tests |
| `db/schema.sql` | intended persistence schema |
| `web/` | full SPA prototype to serve/wire up |
| `Dockerfile`, `docker-compose.yml` | target deployment setup |
