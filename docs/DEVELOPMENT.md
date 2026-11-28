# Developing DVBZig

## Layout

| Path | What |
|---|---|
| `src/` | The Zig server (Zig 0.16.0): DVB hardware and tuning, PSI/SI parsing, SQLite, HTTP |
| `web/` | Web console and TV client (Svelte 5 + TypeScript, Vite) |
| `desktop/linux/` | Native Linux host for the TV client (WebKitGTK + GStreamer) |
| `vendor/` | Vendored Zig dependencies (httpz and its deps) |
| `deploy/systemd/` | systemd unit and environment file for non-Docker installs |
| `scripts/` | `setup.sh` (Docker install helper), `check.sh` (every check), table generators |

### The Zig source tree

`src/` follows the standard library's convention: a subsystem is a namespace
file `foo.zig` next to a directory `foo/` holding its parts. Callers import the
namespace (`@import("db.zig")`) and see a flat API; the parts are an
implementation detail.

| Namespace | What it owns |
|---|---|
| `main.zig` | Entry point and the test root |
| `config.zig`, `log.zig`, `metrics.zig`, `cidr.zig`, `auth.zig` | Process-wide pieces |
| `dvb.zig` → `dvb/` | Linux DVB hardware: `uapi` (kernel ABI), `frontend`, `signal`, `tune`, `demux`, `scanner`, `epg_harvest`, and the reader types `MuxSource`, `LiveSession`, `PmtCollector`, `PinnedMuxManager` |
| `psi.zig` → `psi/` | Transport-stream and SI parsing: `ts` (packets, sections, CRC), `text`, `time`, `catalogue`, `eit`, `Parser`, the UK Huffman tables |
| `db.zig` → `db/` | SQLite. `Database` is the connection; its queries live in one file per domain (`users`, `sessions`, `settings`, `catalogue`, `epg`, `playlists`, `tuners`) and are re-exported as `Database` methods |
| `control.zig` → `control/` | The runtime that owns the tuners: leases, MUX intent, stream fan-out (`mux_stream/Hub`, `mux_stream/Client`), hot-plug, scans and guide grabs |
| `http.zig` → `http/` | The HTTP server, its routes, and JSON rendering |
| `hdhomerun.zig` → `hdhomerun/` | HDHomeRun emulation for Plex |
| `lineup.zig`, `playlists.zig` | The published channel list |

Conventions:

- A file that *is* one type with fields is named for the type
  (`Database.zig`, `Parser.zig`, `Hub.zig`) and declares its fields at top
  level, naming itself with `const Database = @This();`. Every other file is `snake_case`
  and holds a set of related declarations.
- A function that takes a struct as its first argument belongs on that struct
  as a method.
- Tests live next to the code they test. Each namespace file ends with a
  `test { _ = part; ... }` block naming its parts, and `main.zig` names the
  namespaces, so a new file only has to be added to its own directory's
  namespace file.
- Kernel and C ABI constants stay in their own file (`dvb/uapi.zig`,
  `db/sqlite.zig`) and are referenced qualified (`uapi.dtv_frequency`,
  `c.SQLITE_ROW`).

Design notes for contributors:

- [CODEBASE_NOTES.md](CODEBASE_NOTES.md): module map, HTTP surface, invariants
- [CONTROL_PLANE.md](CONTROL_PLANE.md): the warm-multiplex ownership model
- [EPG_PLAN.md](EPG_PLAN.md): guide ingest
- [PROJECT_PLAN.md](PROJECT_PLAN.md) and [HANDOFF.md](HANDOFF.md): scope and history
- [AUDIT-2026-11-28.md](AUDIT-2026-11-28.md): the latest reliability audit

Some status tables in the plan and handoff documents are older than the
code. When they disagree, trust the code.

## Building and running from source

```sh
zig build                         # debug build
zig build test                    # unit tests (doesn't compile the executable)
zig build -Doptimize=ReleaseSafe  # what Docker and real installs use
DVBZIG_DATA_DIR=.local-data zig build run
```

Run both `zig build` and `zig build test`: the tests can pass while the
executable fails to compile. `scripts/check.sh` runs everything: Zig
formatting, both builds, the tests and the frontend type checks.

A debug build is many times slower at guide exports and password hashing.
Don't judge performance from it.

Only one DVBZig process can own a tuner. A second instance (for example on
another `DVBZIG_HTTP_PORT` with its own `DVBZIG_DATA_DIR`) still starts, but
logs `DeviceBusy` for tuners the first one holds.

## Frontend

```sh
cd web
npm install
npm run dev       # console on Vite's port, proxying the API to 127.0.0.1:6565
npm run dev:tv    # TV client on port 5174
npm run build     # production bundle in web/dist, served by DVBZig
```

Vite proxies `/api`, `/healthz` and `/readyz` to DVBZig at
`http://127.0.0.1:6565`, so browser calls stay same-origin. Set
`VITE_API_TARGET=http://host:port` if the backend is elsewhere.

When run from the repository root, DVBZig serves `web/dist` automatically.
Installed copies use `DVBZIG_WEB_DIR` (default `/usr/share/dvbzig/web`).

## Desktop TV host

`desktop/linux/` embeds the TV web UI in WebKitGTK and plays DVBZig's raw
MPEG-TS through GStreamer. It's started by the user and never manages the
DVBZig service. See [desktop/linux/README.md](../desktop/linux/README.md).

## Diagnostics

At startup DVBZig logs each frontend's driver, delivery systems, frequency
range, DVB API version, capabilities, USB identity and demux/DVR nodes. The
authenticated `/api/v1/adapters` endpoint returns the same information, and
`GET /api/v1/operations` returns the authoritative frontend → multiplex →
service/viewer snapshot used by the console, including discovery status and
refused clients.

## Generated tables

`src/dvb/uk_transmitters.zig` and `src/psi/uk_huffman_tables.zig` are generated by
`scripts/build_uk_dtv_tables.py`. Don't edit them by hand; regenerate them.

## Container images and releases

[`.github/workflows/image.yml`](../.github/workflows/image.yml) builds the
Docker image on native amd64 and arm64 GitHub runners, so the Dockerfile's
`zig build test` runs on both architectures. It publishes to
`ghcr.io/<owner>/<repo>`:

| Event | Tags |
|---|---|
| Pull request | Built and tested, not published |
| Push to `main`/`master` | `edge`, the branch name, `sha-<commit>` |
| Tag `v1.2.3` | `1.2.3`, `1.2`, `1`, `latest` (no bare major for `0.x`) |

`latest`, which `docker-compose.yml` uses by default, moves only when you tag a
release. To cut one:

1. Set the same version in `src/config.zig` (`version`), `build.zig.zon` and
   `web/package.json`. The workflow refuses a tag that doesn't match
   `src/config.zig`.
2. Commit, then `git tag v0.1.0 && git push origin v0.1.0`.

The first time the workflow publishes, GitHub creates the package as
**private**. Make it public once, under the package's settings on GitHub
(Package settings → Change visibility), or `docker compose pull` fails for
everyone else.
