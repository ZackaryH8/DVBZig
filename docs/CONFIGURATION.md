# Configuration reference

DVBZig is configured in two places:

- **Environment variables** (this page) cover what must be known before the
  server starts: ports, paths, the network boundary.
- **The web console** (Settings) covers everything else: transmitter, scan
  plan, guide refresh schedule, users, the instance name, and which channels
  Plex sees. Those settings live in the database, survive upgrades, and never
  need a restart.

DVBZig checks every variable at startup. A value it can't use stops startup
with a message naming the variable, rather than being quietly replaced by a
default. Check the log (`docker compose logs dvbzig` or `journalctl -u dvbzig`)
if it won't start.

An empty value (`DVBZIG_PORT=`) means the same as not setting the variable.

## With Docker Compose

Put settings in a file called `.env` next to `docker-compose.yml`. Start from
[`.env.example`](../.env.example), or run `./scripts/setup.sh` to have it
written for you. Apply a change with:

```sh
docker compose up -d
```

| `.env` variable | Default | What it does |
|---|---|---|
| `DVBZIG_PORT` | `6565` | Port for the web console, Plex/HDHomeRun and streams. Passed to the server as `DVBZIG_HTTP_PORT`. |
| `DVBZIG_BIND_ADDRESS` | all interfaces | See [below](#server-variables). |
| `DVBZIG_TRUSTED_NETWORKS` | private ranges | See [below](#server-variables). |
| `DVBZIG_ALLOWED_HOSTS` | — | See [below](#server-variables). |
| `DVBZIG_TUNER_LINGER_SECONDS` | `30` | See [below](#server-variables). |
| `DVBZIG_FAST_START_SECONDS` | `5` | See [below](#server-variables). |
| `DVBZIG_INSTANCE_NAME` | — | See [below](#server-variables). |
| `DVBZIG_COOKIE_SECURE` | `0` | See [below](#server-variables). |
| `DVBZIG_LOG_LEVEL` | `info` | See [below](#dvbzig_log_level). |
| `DVBZIG_LOG_FORMAT` | `auto` | See [below](#dvbzig_log_format). |
| `DVBZIG_DATA_PATH` | `./data` | Folder **on the host** that holds the database. Back it up. |
| `DVBZIG_UID` / `DVBZIG_GID` | owner of the data folder, or `1000` | Host user and group DVBZig runs as, passed to the container as `PUID` / `PGID`. The container starts as root, gives them the data folder, then drops to them. `setup.sh` uses yours (`id -u`, `id -g`). See [below](#user-and-permissions). |
| `DVBZIG_DVB_GID` | detected | Extra group for the tuners. The groups owning the devices in `/dev/dvb` are found when the container starts (`44` if there are none yet), so this is needed only for a tuner plugged in later that belongs to a different group. |
| `TZ` | `Europe/London` | Time zone for the daily guide refresh time set in Settings, and for log timestamps. |
| `DVBZIG_VERSION` | `latest` | Image tag to run: `latest` (newest release), a version such as `0.1.0` to stay on it, or `edge` (newest commit). |
| `DVBZIG_IMAGE` | `ghcr.io/zackaryh8/dvbzig` | Image repository, e.g. your own fork's. |
| `DVBZIG_CONTAINER_NAME` | `dvbzig` | Container name, if you run more than one copy. |

The container uses host networking (Plex discovers tuners by UDP broadcast,
which doesn't cross a Docker bridge), so there is no `ports:` mapping to edit.
Change `DVBZIG_PORT` instead.

### User and permissions

The container starts as root, and before DVBZig runs it:

1. picks the user: `PUID` and `PGID`, or the data folder's owner, or 1000 if
   root owns the folder;
2. gives that user anything in the data folder that isn't theirs. It leaves a
   folder alone if it holds files but not DVBZig's database or a `picons`
   folder, in case the path is wrong;
3. adds the groups that own the tuners in `/dev/dvb`;
4. drops to that user for good.

`docker exec` opens a root shell; add `-u 1000` (your `PUID`) to work as the
same user as DVBZig.

**To have no root step at all**, set `user: "1000:1000"` and
`group_add: ["44"]` in the compose file. DVBZig then starts directly, `PUID`
and `PGID` are ignored, and the data folder must already belong to that user.
Compose files written for 0.3.0 and earlier do this and keep working.

`PUID=0` runs DVBZig as root. Use it only with rootless Docker, where root in
the container is your own user on the host.

## Server variables

These are what the `dvbzig` program itself reads. In Docker, Compose sets
them from `.env`. Without Docker, put them in `/etc/dvbzig/dvbzig.env` (see
[`deploy/systemd/dvbzig.env`](../deploy/systemd/dvbzig.env)).

### `DVBZIG_HTTP_PORT`

Default `6565`. The single TCP port for everything: the console, the API,
the HDHomeRun surface Plex uses, playlists, the guide export and live
streams.

Pick a port browsers will open. Chrome and Firefox refuse a fixed list of
"unsafe" ports, including 6566 and 6665–6669. On such a port DVBZig runs fine,
but the console page won't load in a browser. Ports below 1024 work in Docker
and under the supplied systemd unit, both of which grant the
`CAP_NET_BIND_SERVICE` capability.

HDHomeRun discovery always uses **UDP 65001**. That port is fixed by the
protocol: Plex broadcasts to it, so it can't be changed. If your firewall
filters LAN traffic, allow TCP on `DVBZIG_HTTP_PORT` and UDP 65001.

DVBZig also answers UPnP/SSDP searches on **UDP 1900**, so it shows up in
network browsers (Windows' Network folder, VLC, router device lists) with a
link to the console. It describes itself at `/device.xml` as a basic UPnP
device, not a media server, because it has no DLNA content browsing. Plex
and other HDHomeRun clients don't need it. The port is shared with any other
UPnP software on the host. If it can't be opened, DVBZig logs a warning and
carries on without it.

### Prometheus metrics

`/metrics` serves the Prometheus text format, so Prometheus,
VictoriaMetrics, Grafana Alloy or Telegraf can scrape it. It has no
password; like the Plex surface, it answers only `DVBZIG_TRUSTED_NETWORKS`.
Series include:

| Metric | Labels | Meaning |
|---|---|---|
| `dvbzig_frontend_locked` | `adapter`, `frontend` | 1 when the tuner has lock |
| `dvbzig_frontend_signal_strength_ratio` | `adapter`, `frontend` | Driver-reported strength, 0–1 |
| `dvbzig_frontend_cnr_decibels` | `adapter`, `frontend` | Carrier-to-noise ratio |
| `dvbzig_frontend_bit_error_ratio` | `adapter`, `frontend` | Post-FEC bit error ratio |
| `dvbzig_frontend_uncorrected_blocks` | `adapter`, `frontend` | Driver counter; resets on retune |
| `dvbzig_frontend_state` | `adapter`, `frontend`, `state` | 1 for the current state (`idle`, `serving`, …) |
| `dvbzig_frontend_in_use_elsewhere` | `adapter`, `frontend` | 1 when another program holds the tuner |
| `dvbzig_epg_last_success_timestamp_seconds` | | When guide data was last stored; absent until the first time |
| `dvbzig_frontend_frequency_hertz`, `dvbzig_frontend_clients` | `adapter`, `frontend` | Tuned frequency and readers |
| `dvbzig_streams_active` | | Live streams being served |
| `dvbzig_channel_viewers`, `dvbzig_channel_continuity_errors` | `channel_id`, `channel` | Per channel being watched |
| `dvbzig_channels`, `dvbzig_multiplexes`, `dvbzig_epg_programmes`, `dvbzig_scan_running` | | Catalogue and guide |
| `dvbzig_build_info`, `dvbzig_uptime_seconds`, `dvbzig_http_requests_total` | `version` | Process |

```yaml
scrape_configs:
  - job_name: dvbzig
    static_configs:
      - targets: ["192.168.1.20:6565"]
```

### `DVBZIG_BIND_ADDRESS`

Default: every IPv4 interface (`0.0.0.0`). Set an IP address to listen on
one interface only, for example `192.168.1.20`, or `::` for every IPv6 and
IPv4 interface. It must be an address, not an interface name such as `eth0`.

Discovery still answers on every interface and tells Plex to connect to the
address that the broadcast arrived on. If you bind to one address, make sure
Plex is on that network.

### `DVBZIG_TRUSTED_NETWORKS`

Default: `127.0.0.0/8,::1/128,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,169.254.0.0/16,fc00::/7,fe80::/10`,
which is every private and loopback range.

Plex and media players can't sign in, so the HDHomeRun surface
(`/discover.json`, `/lineup.json`, `/auto/…`), playlists (`/lineup.m3u`,
`/playlists/…`), the guide (`/xmltv.xml`) and live streams have no password.
This comma-separated list of CIDRs is what keeps them on your network: any
other address gets `403 Forbidden`, and the console's Plex page shows that a
client was refused.

Narrow it on a shared network, for example `192.168.1.0/24,127.0.0.0/8`. A
Plex server in a Docker bridge network connects from a `172.16.0.0/12`
address, so keep that range if Plex runs in Docker without host networking.

Each entry needs a prefix length. Write `192.168.1.50/32` for a single
machine; a bare `192.168.1.50` is refused at startup.

### `DVBZIG_ALLOWED_HOSTS`

Default: blank. DVBZig only answers requests addressed to a name it knows is
local: an IP address, `localhost`, this machine's host name, a name without
dots (`media-server`), or one ending in `.local`, `.lan`, `.home`,
`.internal` or `.home.arpa`. Anything else gets `421` and a message naming
this setting.

This stops DNS rebinding, where a website you visit points its own domain at
DVBZig's address so that your browser, which is inside your network, passes
the trusted-network check on the site's behalf.

If you reach DVBZig by a name of your own, list it here, comma-separated:
`tv.example.com` for one name, `.example.com` for that domain and everything
under it (a Tailscale name, for example `.tailnet-1234.ts.net`), or `*` to
turn the check off. A reverse proxy's public name goes here too, because
sign-ins and changes made through it carry that name.

### `DVBZIG_TUNER_LINGER_SECONDS`

Default `30`, range `0`–`3600`. How long a multiplex stays tuned after its
last viewer leaves. Plex often closes and reopens a stream when it starts
playing, and people flick back to the channel they were on; both are instant
while the tuner lingers. A lingering tuner is handed over immediately if
something else needs it, so a longer linger never blocks another channel. It
does keep the tuner powered, and closed to other programs, for that long.
`0` releases tuners at once. Once changed on the Tuners page, that value is
used instead of this one.

### `DVBZIG_FAST_START_SECONDS`

Default `5`, range `1`–`5`. How much recent video a new stream starts with.
DVBZig keeps this many seconds of each tuned multiplex, and a viewer joining
it is sent that history at once, from a key frame, so Plex can cut several
segments straight away instead of waiting for live ones.

- `5` suits players that wait for a few segments before showing a picture.
  On an Nvidia Shield a channel change on an already-tuned multiplex took
  about 2 seconds, against about 3 at `2`.
- Lower values start closer to live. Plex Web's DASH player (for example in
  Firefox) has been seen to stall at the start of live TV with `5`; try `2`
  if it does.

DVBZig can't tell these players apart: every stream is requested by Plex
itself, so the setting applies to all of them. It does not help the first
channel on a multiplex that isn't tuned yet, which has no history. Each tuned
multiplex uses about 5 MB of memory per second set here.

### `DVBZIG_INSTALL`

How this copy of DVBZig was installed: `docker`, `systemd` or `other`. The
console uses it to show the right update steps under Settings → Updates. You
rarely need to set it: the Docker image sets `docker`, and a systemd service
is recognised by itself. A container cannot update itself; Docker replaces
the image.

### `DVBZIG_INSTANCE_NAME`

Default: unset. The name Plex and the console show, applied only when a
database is **first created**. After that, rename the server in
Settings → General; this variable is then ignored, so a restart can't undo a
name chosen in the console.

### `DVBZIG_HTTPS_PORT`

Default `6443`. Port for DVBZig's built-in HTTPS, served alongside
`DVBZIG_HTTP_PORT` on the same address. The TV app needs it to play HD
channels in a web browser (browsers only let secure pages use their HD video
decoder); everything else works on either. `0` turns HTTPS off.

DVBZig makes its own certificate authority and server certificate in
`<data dir>/tls/` on first start, naming the host name, `<host name>.local`,
`localhost` and every address of the machine, and renews the certificate
before it expires or when the addresses change. Browsers warn once about a
certificate they don't recognise; see [INSTALL.md](INSTALL.md#hd-channels-in-a-browser)
for how to accept it or to install `/tls/dvbzig-ca.crt` so there is no warning.

HTTPS uses the system's OpenSSL library (`libssl.so.3`) and the `openssl`
command, which most Linux systems already have (`apt install openssl`
otherwise; the Docker image includes both). Without them DVBZig logs why and
serves plain HTTP only.

Viewers' own addresses still reach the trusted-network checks and the logs:
DVBZig passes them from its HTTPS side to its HTTP side over loopback. With
`DVBZIG_BIND_ADDRESS` set to one LAN address that isn't possible, and HTTPS
viewers then appear as that address (the log says so at start).

### `DVBZIG_TLS_CERT` and `DVBZIG_TLS_KEY`

Default: unset. A certificate chain and its private key, as PEM files, to
use for HTTPS instead of DVBZig's own (for example one from your own domain).
Set both or neither. In Docker, put the files in `DVBZIG_DATA_PATH` and name
them as `/var/lib/dvbzig/<file>`.

### `DVBZIG_COOKIE_SECURE`

Default `0`. Set to `1` (or `true`, `yes`, `on`) when people reach the
console only over HTTPS, usually through a reverse proxy. Leave it at `0`
with the built-in HTTPS, which serves `http://` and `https://` side by side. Sign-in cookies are then
marked HTTPS-only. Leave it at `0` for plain `http://` on your LAN, or
sign-in won't work.

### `DVBZIG_DATA_DIR`

Default `/var/lib/dvbzig`. Folder for the SQLite database
(`dvbzig.sqlite3` plus its `-wal` and `-shm` files). It's created if
missing, and must be writable by the user DVBZig runs as. DVBZig checks this
at startup and prints the exact `chown` to run if it isn't. In Docker, leave
it alone and set `DVBZIG_DATA_PATH` instead.

Two folders inside it hold channel logos:

- `logos/`: logos uploaded in the console (Channels → Edit channel), one per
  channel, named after the channel id. DVBZig manages this folder.
- `picons/`: create it and fill it yourself with picon-style images. A
  channel without an uploaded logo uses the file named after its name, folded
  to lowercase letters and digits, with `&` as `and` and `+` as `plus`.
  For example `BBC TWO HD` uses `bbctwohd.png` and `E4+1` uses `e4plus1.png`.
  The custom name is tried first, then the broadcast name. PNG, WebP and JPEG
  (`.png`, `.webp`, `.jpg`) work; SVG doesn't.

Logos are served at `/logos/<channel id>` to trusted networks and linked from
the M3U (`tvg-logo`) and XMLTV (`<icon>`) exports, so Plex and IPTV players
pick them up. An upload can be at most 512 KB.

### `DVBZIG_WEB_DIR`

Default `/usr/share/dvbzig/web`. Folder with the built web console
(`index.html`, `app.js`, `app.css` and `tv/`), as produced by
`cd web && npm run build` in `web/dist`. The Docker image sets this for you.
When DVBZig runs from a source checkout, `web/dist` is also tried, so
development needs no setting.

### `DVBZIG_LOG_LEVEL`

Default `info`. How much the log shows, from least to most: `error`, `warn`,
`info`, `debug`. At `info` you see startup, each tuner found, streams
starting and ending, tuning, scans, guide refreshes, sign-ins and account
changes, and every problem. `debug` adds detail for troubleshooting, such as
every HTTP request.

To look closer at one part of DVBZig without flooding the log, add
`scope=level` pairs after the default, separated by commas:

```sh
DVBZIG_LOG_LEVEL=info,http=debug          # every HTTP request (the access log)
DVBZIG_LOG_LEVEL=info,stream=debug,mux=debug   # live streams and tuning
DVBZIG_LOG_LEVEL=warn                      # only problems
```

| Scope | What it covers |
|---|---|
| `main` | Startup and shutdown |
| `config` | Checking these variables |
| `http` | Requests. Failed (5xx) and slow (over 2 s) requests are warnings; everything else is `debug` |
| `auth` | Sign-ins, failed sign-ins, lock-outs, password and account changes |
| `stream` | Live streams: who watched what, for how long, data sent, picture errors, and why each one ended |
| `mux` | Tuning multiplexes, sharing them between viewers, warm pins losing and regaining signal |
| `dvb` | The tuner hardware found at startup (`debug` lists every capability) |
| `devices` | Tuners plugged in or removed while running, signal history |
| `scan` | Channel scans and their results |
| `epg` | Guide refreshes and the refresh schedule |
| `discovery` | Plex's UDP discovery of DVBZig |
| `db` | The database |
| `app` | Everything else, including when Plex or another media client first gets in touch |
| `httpz`, `websocket` | The bundled HTTP library |

Each level is the most detailed one shown. A name or level DVBZig doesn't
recognise stops startup and lists the valid ones.

### `DVBZIG_LOG_FORMAT`

Default `auto`. How each log line is written:

- `text`: for people. Local time (from `TZ`) with milliseconds and the UTC
  offset, level, scope, message:
  `2026-11-28 19:22:01.123 +00:00 INFO  stream    "BBC ONE East" started for 192.168.1.20:53211 …`
  Colours are used when the log goes to a terminal.
- `json`: one JSON object per line, for Loki, Elasticsearch and other log
  collectors: `{"time":"2026-11-28T19:22:01.123Z","level":"info","scope":"stream","thread":41,"msg":"…"}`.
  Times are UTC.
- `journal`: for systemd. No timestamp (the journal records its own), and each
  line carries its priority, so `journalctl -u dvbzig -p warning` works.
- `auto`: `journal` when DVBZig's output really goes to the systemd journal,
  otherwise `text`.

## Settings in the console

These aren't environment variables. Change them in the web console:

| Where | What |
|---|---|
| Settings → General | The server's name, as you and Plex see it |
| Settings → Transmitter & channels | Your transmitter (and optional second one), channel scans |
| Settings → Guide | Automatic guide updates (daily at a set time, in `TZ`, or every few hours), how long to keep finished programmes |
| Settings → Plex & apps | Plex connection status, the channel list Plex gets, playlist and guide addresses for other apps, who was refused |
| Settings → Users / Your account | Accounts, passwords, signing out other devices |
| Settings → About | Version and a copyable diagnostic report for bug reports |
| Channels | Hide channels, pick a regional variant where two share a number, build playlists |
| Channels → Edit channel | A custom name and logo (used everywhere, Plex included), and fallback channels to try when this one can't be tuned |
| Tuners | Keep a multiplex permanently tuned ("keep ready"), share, reserve or disable each tuner, how long tuners linger |
