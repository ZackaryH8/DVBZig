# DVBZig

**Watch UK Freeview through Plex, using a cheap USB TV tuner.**

DVBZig is a self-hosted live TV server for UK DVB-T/T2 (Freeview). Plug one
or more USB tuners into a Linux machine, point DVBZig at your local
transmitter, and Plex sees it as an HDHomeRun network tuner, with channel
numbers, an 8-day programme guide and fast channel changes. VLC, Kodi,
Jellyfin, Emby and other IPTV apps can use its M3U playlist and XMLTV guide.

- **Easy setup in a browser.** Enter your postcode, pick a transmitter from
  the nearest ones, scan, connect Plex. No DVB knowledge needed.
- **Guide from the broadcast.** About 8 days of listings, read off air. No
  internet service or subscription.
- **Quick channel changes.** Tuners stay ready briefly after use, and a new
  viewer starts from the latest key frame instead of a blank screen.
- **Shares tuners well.** Every channel on a multiplex can be watched at
  once from one tuner, and you can keep favourite multiplexes permanently
  tuned. If a channel can't be tuned, DVBZig tries the same channel from your
  other transmitter, then any fallbacks you chose.
- **A web console** for everything else: what's on, who's watching, tuner
  signal, hiding and renaming channels, logos, regional variants, playlists,
  users. Works on a
  phone, in light or dark mode.
- **A living-room TV interface** at `/tv/` for a remote control.

![The programme guide in the DVBZig web console](docs/screenshots/guide.png)

| Dark mode | Living-room TV guide at `/tv/` |
|---|---|
| ![The guide in dark mode](docs/screenshots/guide-dark.png) | ![The remote-control TV guide](docs/screenshots/tv-guide.png) |

Recording and transcoding aren't included; Plex DVR handles recording.

## Quick start

You need a Linux machine with Docker and a USB DVB-T2 tuner that shows up in
`/dev/dvb`.

```sh
git clone https://github.com/ZackaryH8/DVBZig.git dvbzig
cd dvbzig
./scripts/setup.sh          # checks your tuners, asks a few questions, writes .env
```

The script can download and start DVBZig for you (images are published for
amd64 and arm64, including Raspberry Pi 4/5). Otherwise run
`docker compose up -d`. Then open `http://<server-address>:6565`,
sign in as `admin` / `admin`, choose a new password, and follow the three
setup steps.

Prefer a single compose file to paste into Portainer, Dockge or similar? Use
[`examples/docker-compose.yml`](examples/docker-compose.yml).

**The full guide, including installing without Docker, connecting Plex and
troubleshooting, is in [docs/INSTALL.md](docs/INSTALL.md).**

## Configuration

Docker settings go in `.env` (copy [`.env.example`](.env.example)). The most
common ones:

```sh
DVBZIG_PORT=6565            # web console, Plex and stream port
DVBZIG_DATA_PATH=./data     # where the database is kept on the host
DVBZIG_TRUSTED_NETWORKS=    # who may use Plex/streams; blank = private ranges
TZ=Europe/London            # time zone for the daily guide refresh
```

Apply changes with `docker compose up -d`. Everything else (transmitter,
guide schedule, users, channels) is set in the web console. Every option is
in [docs/CONFIGURATION.md](docs/CONFIGURATION.md).

## Security

- On first run the only account is `admin` / `admin`, and it must choose a
  new password (12 or more characters) before anything else. Passwords are
  stored as Argon2id hashes. Repeated failed sign-ins are locked out.
- Plex and media players can't sign in, so the HDHomeRun surface, playlists,
  guide export and live streams are open to `DVBZIG_TRUSTED_NETWORKS` only
  (by default, private and loopback addresses).
- **Don't forward DVBZig's port to the internet.** Use a VPN to reach it from
  outside. If you put the console behind a reverse proxy, read
  [the proxy section of the install guide](docs/INSTALL.md#reaching-the-console-from-outside-your-home)
  first; the proxy must block the media routes.

## Ports

| Port | Use |
|---|---|
| `6565/tcp` (change with `DVBZIG_PORT`) | Web console, API, HDHomeRun HTTP, playlists, guide, streams |
| `65001/udp` (fixed by the HDHomeRun protocol) | Plex's automatic discovery |
| `1900/udp` (SSDP, shared with other UPnP software) | Optional: lists DVBZig in network browsers such as Windows' Network folder |

## Documentation

- [Install guide](docs/INSTALL.md): Docker, systemd, Plex, updating, backups, troubleshooting
- [Configuration reference](docs/CONFIGURATION.md)
- [TV interface and desktop host](docs/TV_APP.md)
- [Development](docs/DEVELOPMENT.md): building from source, checks, architecture notes

## Licence

[MIT](LICENSE).
