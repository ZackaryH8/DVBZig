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
- **A living-room TV interface** at `/tv/` for a remote control, which plays
  live TV (SD and HD, with subtitles and audio description) in an ordinary
  desktop browser.

![The programme guide in the DVBZig web console](docs/screenshots/guide.png)

| Dark mode | Living-room TV guide at `/tv/` |
|---|---|
| ![The guide in dark mode](docs/screenshots/guide-dark.png) | ![The remote-control TV guide](docs/screenshots/tv-guide.png) |

Recording and transcoding aren't included; Plex DVR handles recording.

## Quick start

You need a Linux machine with Docker and a USB DVB-T2 tuner that shows up in
`/dev/dvb`.

Save this as `docker-compose.yml` in an empty folder:

```yaml
services:
  dvbzig:
    image: ghcr.io/zackaryh8/dvbzig:latest
    container_name: dvbzig
    network_mode: host            # required: Plex finds tuners by UDP broadcast
    device_cgroup_rules:
      - 'c 212:* rwm'             # allows DVB tuners, including ones plugged in later
    volumes:
      - /dev/dvb:/dev/dvb:ro
      - ./data:/var/lib/dvbzig
    environment:
      PUID: "1000"                # your user and group: id -u ; id -g
      PGID: "1000"
      DVBZIG_HTTP_PORT: "6565"    # web console, Plex and stream port
      TZ: Europe/London           # time zone for the daily guide refresh
    stop_grace_period: 20s
    restart: unless-stopped
```

Then start it:

```sh
docker compose up -d
```

`PUID` and `PGID` are the user and group that will own `./data`; 1000 is the
first user on most Linux machines. The container creates the folder, gives it
to that user and finds your tuners' group by itself.

Open `http://<server-address>:6565`, sign in as `admin` / `admin`, choose a
new password, and follow the three setup steps. Images are published for
amd64 and arm64 (including Raspberry Pi 4/5). To update later:
`docker compose pull && docker compose up -d`.

### Or use the setup script

It checks your tuners, asks a few questions, writes the settings to `.env`
and offers to start DVBZig:

```sh
git clone https://github.com/ZackaryH8/DVBZig.git dvbzig
cd dvbzig
./scripts/setup.sh
```

**The full guide, including installing without Docker, connecting Plex and
troubleshooting, is in [docs/INSTALL.md](docs/INSTALL.md).**

## Watching in a browser

Open `https://<server-address>:6443/tv/`. DVBZig serves HTTPS with a
certificate it makes itself, because browsers only let secure pages use their
HD video decoder.

**The first time, your browser warns that the connection isn't private.
That's expected: approve it once** (Chrome/Edge: **Advanced → Proceed to
…**; Firefox: **Advanced → Accept the risk and continue**; Safari: **Show
details → visit this website**). Each browser asks once. To get rid of the
warning for good, install DVBZig's certificate authority from
`http://<server-address>:6565/tls/dvbzig-ca.crt` on each device; see
[docs/INSTALL.md](docs/INSTALL.md#hd-channels-in-a-browser).

The plain `http://…:6565/tv/` address also works for SD channels; an HD
channel there offers to switch to the secure address.

## Configuration

With the compose file above, add settings under `environment:`;
[`examples/docker-compose.yml`](examples/docker-compose.yml) lists the common
ones.

If you cloned the repository, settings go in `.env` instead (copy
[`.env.example`](.env.example), or let the setup script write it). The most
common ones:

```sh
DVBZIG_PORT=6565            # web console, Plex and stream port
DVBZIG_DATA_PATH=./data     # where the database is kept on the host
DVBZIG_TRUSTED_NETWORKS=    # who may use Plex/streams; blank = private ranges
DVBZIG_ALLOWED_HOSTS=       # a host name of your own, e.g. tv.example.com; blank = local names only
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
- DVBZig only answers to its IP addresses and local names (`.local`, `.lan`,
  a bare host name), so a website can't point its own domain at your server
  and use your browser to reach it. Add any other name you use to
  `DVBZIG_ALLOWED_HOSTS`.
- **Don't forward DVBZig's port to the internet.** Use a VPN to reach it from
  outside. If you put the console behind a reverse proxy, read
  [the proxy section of the install guide](docs/INSTALL.md#reaching-the-console-from-outside-your-home)
  first; the proxy must block the media routes.

## Ports

| Port | Use |
|---|---|
| `6565/tcp` (change with `DVBZIG_PORT`) | Web console, API, HDHomeRun HTTP, playlists, guide, streams |
| `6443/tcp` (change with `DVBZIG_HTTPS_PORT`, `0` turns it off) | HTTPS, for the TV app's HD channels in a browser |
| `65001/udp` (fixed by the HDHomeRun protocol) | Plex's automatic discovery |
| `1900/udp` (SSDP, shared with other UPnP software) | Optional: lists DVBZig in network browsers such as Windows' Network folder |

## Documentation

- [Install guide](docs/INSTALL.md): Docker, systemd, Plex, updating, backups, troubleshooting
- [Configuration reference](docs/CONFIGURATION.md)
- [TV interface and desktop host](docs/TV_APP.md)
- [Reporting bugs and contributing](CONTRIBUTING.md), and [reporting security problems](SECURITY.md)
- [Development](docs/DEVELOPMENT.md): building from source, checks, architecture notes

## Licence

[MIT](LICENSE).
