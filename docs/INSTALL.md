# Installing DVBZig

This guide takes you from a bare Linux machine to watching Freeview through
Plex. It takes about 15 minutes, most of which is the first channel scan.

- [What you need](#what-you-need)
- [1. Check your tuner](#1-check-your-tuner)
- [2. Install with Docker](#2-install-with-docker-recommended)
- [3. First run](#3-first-run)
- [4. Connect Plex](#4-connect-plex)
- [Changing settings later](#changing-settings-later)
- [Updating](#updating)
- [Backing up](#backing-up-and-restoring)
- [Install without Docker](#install-without-docker)
- [Reaching the console from outside your home](#reaching-the-console-from-outside-your-home)
- [Troubleshooting](#troubleshooting)
- [Uninstalling](#uninstalling)

## What you need

- **A Linux computer that stays on**: a home server, a NAS that runs Docker,
  a mini PC, or a Raspberry Pi 4/5 with a 64-bit OS. DVBZig itself uses very
  little CPU; it passes the broadcast through without transcoding.
- **One or more USB DVB-T2 tuners with a Linux driver.** Most Hauppauge
  WinTV-dualHD/soloHD, PCTV and Astrometa (MN88472/MN88473, Si2168) sticks
  work. Each tuner can show one multiplex at a time, and every channel on
  that multiplex can be watched at once.
- **A TV aerial** pointed at a UK Freeview transmitter. DVBZig knows all
  1,163 UK transmitter and relay sites and helps you find yours from your
  postcode.
- **Plex Media Server** if you want Live TV in Plex. Plex Pass is needed for
  Live TV & DVR. VLC, Kodi, Jellyfin, Emby and Channels can use DVBZig's
  playlist instead.

Ready-made images are published for 64-bit PCs (amd64) and 64-bit Arm
(arm64: Raspberry Pi 4/5 and most Arm NAS boxes). A 32-bit Raspberry Pi OS
won't run them; install the 64-bit edition.

## 1. Check your tuner

Plug the tuner in, then:

```sh
ls /dev/dvb
```

You should see `adapter0` (plus `adapter1` and so on for more tuners). If
`/dev/dvb` doesn't exist, the driver or its firmware didn't load:

```sh
dmesg | grep -i -E 'dvb|firmware'
```

A "firmware … failed to load" line usually means the firmware package is
missing. On Debian and Ubuntu install `linux-firmware` (and, for some
Hauppauge sticks, `firmware-linux-nonfree` on Debian), then unplug and
replug the tuner.

Note which group owns the tuner devices. It's almost always `video` (GID 44).
The Docker image finds it by itself:

```sh
stat -c '%G (GID %g)' /dev/dvb/adapter0/frontend0
```

## 2. Install with Docker (recommended)

You need Docker Engine with the Compose plugin. If `docker compose version`
doesn't work, follow [Docker's install guide](https://docs.docker.com/engine/install/)
for your distribution first.

Get the code and run the setup script:

```sh
git clone https://github.com/ZackaryH8/DVBZig.git dvbzig
cd dvbzig
./scripts/setup.sh
```

The script:

1. checks Docker and lists the tuners it can see,
2. asks for the port (default **6565**), the data folder, your time zone,
   and a few optional settings, each with a sensible default,
3. creates the data folder owned by you,
4. writes your answers to `.env`, and
5. offers to download and start DVBZig.

`./scripts/setup.sh --yes` accepts every default without asking.

### Or do it by hand

```sh
cp .env.example .env
nano .env                      # set DVBZIG_PORT, DVBZIG_UID/GID…
docker compose up -d
```

The container creates the data folder and gives it to `DVBZIG_UID` when it
starts, then runs DVBZig as that user. Every variable is described in [CONFIGURATION.md](CONFIGURATION.md).

### Or use one compose file, without cloning

If you'd rather not clone the repository, copy
[`examples/docker-compose.yml`](../examples/docker-compose.yml) into an empty
folder. It has every setting inline. Set `PUID` and `PGID` to your
user and group (`id -u`, `id -g`), then:

```sh
docker compose up -d
```

To change the port, uncomment `DVBZIG_HTTP_PORT`. DVBZig uses host
networking, so a `ports:` mapping has no effect.

### Check it started

The first start downloads the image, which takes a minute or so. Then:

```sh
docker compose ps              # STATUS should become "healthy"
docker compose logs -f dvbzig  # Ctrl-C to stop following
```

The log lists each tuner it found and ends with a line like
`HTTP server listening on 0.0.0.0:6565 (every interface)`.

### Building the image yourself

To run your own changes, or on a machine that can't reach `ghcr.io`, build
the image from the checkout instead of downloading it:

```sh
docker compose up -d --build
```

This compiles DVBZig and the web console inside Docker and takes a few
minutes. `docker compose pull` swaps back to the published image.

## 3. First run

Open `http://<server-address>:6565` in a browser, using your own port if
you changed it. `./scripts/setup.sh` prints the exact address at the end.

1. **Sign in** as `admin` with password `admin`. You'll be asked to choose
   a new password straight away (at least 12 characters).
2. **Find your transmitter.** Enter your postcode and DVBZig lists the
   nearest main transmitters first. Pick the one your aerial points at. If
   you're unsure, the biggest nearby one is usually right. Two transmitters
   can be combined if your aerial receives both.
3. **Scan for channels.** The scan visits every multiplex your transmitter
   broadcasts and shows progress as it goes. It takes a few minutes. The
   programme guide fills in on its own afterwards and keeps itself up to
   date, with no internet or subscription needed.
4. **Connect Plex.** The last step shows the address to give Plex and turns
   green as soon as Plex connects (see below).

The Home page then shows what each tuner is doing, who's watching, and
anything that needs your attention.

## 4. Connect Plex

In Plex Web: **Settings → Live TV & DVR → Set Up Plex DVR**.

1. Plex searches the network and should find **DVBZig**. If it doesn't,
   choose to enter the address yourself and type `<server-address>:6565`.
2. Plex shows the channel list. Leave the channels you want ticked.
3. For the guide, choose **XMLTV** and enter
   `http://<server-address>:6565/xmltv.xml`, or use Plex's own online guide
   if you prefer.

Settings → Plex & apps in DVBZig confirms whether Plex has connected, and
whether any device was turned away.

**Plex in Docker:** automatic discovery only works if the Plex container
also uses `network_mode: host`. In a bridge network, enter the address by
hand, using the host's LAN address, not `localhost`. Plex then connects from
a `172.x` address, which the default trusted networks already allow.

**Other apps** (VLC, Kodi with the IPTV Simple client, Jellyfin, Emby,
Channels DVR): use the playlist `http://<server-address>:6565/lineup.m3u` and
the guide `http://<server-address>:6565/xmltv.xml`. Settings → Plex & apps
lists these addresses with copy buttons.

**Living-room TV:** DVBZig also serves a remote-control style TV interface at
`/tv/`, which plays live TV in any modern desktop browser. See
[TV_APP.md](TV_APP.md).

### HD channels in a browser

Browsers only let secure (HTTPS) pages use their HD video decoder, so DVBZig
also serves HTTPS, on port 6443, with nothing to set up. Open the TV app at
`https://<server-address>:6443/tv/`. If you open the plain `http://` address
instead, an HD channel says so and SELECT takes you there.

The first time, the browser warns that it doesn't recognise the site's
certificate, because DVBZig made the certificate itself rather than buying
one. Choose **Advanced → Proceed** (Chrome, Edge), **Advanced → Accept the
risk and continue** (Firefox) or **Show details → visit this website**
(Safari). Each browser asks once.

To get rid of the warning altogether, install DVBZig's certificate authority
on each device: download it from `http://<server-address>:6565/tls/dvbzig-ca.crt`
and add it as a trusted root (Windows: double-click it, **Install
Certificate → Local Machine → Trusted Root Certification Authorities**;
macOS: open it in Keychain Access and set it to **Always Trust**; Android:
**Settings → Security → Encryption & credentials → Install a certificate →
CA certificate**). It's restricted to this machine's own names and to
private, link-local and Tailscale addresses, so browsers refuse anything it
signs for a real website, even if its key were stolen. Its private key never
leaves the server.

Older versions of DVBZig made an unrestricted authority. A newer version
replaces it on its first start and destroys the old key, so a copy already
installed on a device can no longer be misused. Install the new one the same
way; you can delete the old "DVBZig on …" entry from each device.

The certificate names the server's host name (and `<host name>.local`) and
every address it has, and DVBZig renews it on its own. If you change the
server's address, it issues a new one at the next start. See
[`DVBZIG_HTTPS_PORT`](CONFIGURATION.md#dvbzig_https_port) to change the port
or use a certificate of your own.

## Changing settings later

Edit `.env`, then apply it:

```sh
docker compose up -d
```

For example, to move DVBZig to port 8000:

```sh
sed -i 's/^DVBZIG_PORT=.*/DVBZIG_PORT=8000/' .env
docker compose up -d
```

If Plex is already set up, check Settings → Live TV & DVR in Plex afterwards.
If it still shows the old address, edit the device there and enter the new
one.

The transmitter, guide schedule, users and channel choices are set in the web
console and don't need `.env` changes or restarts.

## Updating

```sh
cd dvbzig
git pull                       # newer compose file, docs and setup script
docker compose pull            # newer image
docker compose up -d
```

`latest` is the newest release. To stay on one version, set
`DVBZIG_VERSION=0.1.0` (for example) in `.env`; to follow every change as it's
made, set `DVBZIG_VERSION=edge`.

The database is upgraded automatically on start. [Back it up](#backing-up-and-restoring)
first if you want to be able to go back.

Administrators see "Update available" in the console's sidebar when a newer
release is out. **Settings → Updates** shows what changed and the commands for
your kind of install. Your browser fetches the release list from GitHub;
DVBZig itself never contacts it.

## Backing up and restoring

### Settings only, from the console

**Settings → Backup & restore** downloads your configuration as one JSON
file: the server name, transmitter plan, guide schedule, Plex device ID,
playlists, which channels you hid or renamed, and the fallbacks you set for
when a channel can't be tuned. Uploaded channel logos aren't in it: they're
files in the data folder's `logos/` folder (see below). DVBZig doesn't need
stopping for this.
Tick "Include user accounts" to add the accounts. The file then holds their
password hashes, so keep it private.

To move to a new machine or a fresh install, run the first channel scan,
then restore the file on the same page. Restoring the Plex device ID means
Plex treats the new install as the same tuner. Playlist entries and channel
choices for channels the new install hasn't found yet are skipped, and the
page tells you how many were skipped. After a rescan, restore the same file
again. The same thing is available to scripts as `GET /api/v1/backup` and
`POST /api/v1/backup/restore`. Both need an administrator session.

### Everything, from the data folder

Everything DVBZig knows (channels, guide, users, settings, uploaded logos
and picons) is in the data folder (`./data` unless you changed `DVBZIG_DATA_PATH`). To back it up
safely, stop DVBZig first, so the database files are consistent:

```sh
docker compose stop
tar czf dvbzig-backup-$(date +%F).tar.gz data
docker compose start
```

To restore, stop DVBZig, replace the data folder with the backup's contents,
and start it again. The container fixes the files' owner when it starts.

## Install without Docker

Use this if you would rather run DVBZig as a normal systemd service.

**Build requirements:** [Zig 0.16.0](https://ziglang.org/download/), Node.js
22 or newer with npm, a C compiler, and the SQLite development headers
(`sudo apt install build-essential libsqlite3-dev` on Debian/Ubuntu).

```sh
git clone https://github.com/ZackaryH8/DVBZig.git dvbzig
cd dvbzig

# Build the server, the TV app's browser decoder, and the web apps
zig build -Doptimize=ReleaseSafe
zig build wasm
(cd web && npm ci && npm run build)

# Install them
sudo install -m 0755 zig-out/bin/dvbzig /usr/local/bin/dvbzig
sudo mkdir -p /usr/share/dvbzig
sudo rm -rf /usr/share/dvbzig/web
sudo cp -r web/dist /usr/share/dvbzig/web

# A system user that can open the tuners
sudo useradd --system --home-dir /var/lib/dvbzig --shell /usr/sbin/nologin --groups video dvbzig

# Configuration and the service
sudo install -D -m 0644 deploy/systemd/dvbzig.env /etc/dvbzig/dvbzig.env
sudo install -m 0644 deploy/systemd/dvbzig.service /etc/systemd/system/dvbzig.service
sudo systemctl daemon-reload
sudo systemctl enable --now dvbzig
```

Check it with `systemctl status dvbzig` and `journalctl -u dvbzig -f`. Change
settings in `/etc/dvbzig/dvbzig.env`, where the port is `DVBZIG_HTTP_PORT`,
then run `sudo systemctl restart dvbzig`. The database is in
`/var/lib/dvbzig`. To update, pull, rebuild, and repeat the two `install`
steps for the binary and `web/dist`.

Always use an optimised build (`-Doptimize=ReleaseSafe`). A plain
`zig build` is a debug build, many times slower at guide exports and
sign-ins.

## Reaching the console from outside your home

DVBZig is built to stay on your home network. **Never forward its port on
your router.** Plex, playlists, the guide export and live streams have no
password; only the trusted-network list protects them.

To manage DVBZig while away, use a VPN into your home network
(WireGuard, Tailscale and similar). It's the simplest safe option; add the
VPN's address range to `DVBZIG_TRUSTED_NETWORKS` if you also want to stream
over it.

If you do publish the console through an HTTPS reverse proxy, the proxy
reaches DVBZig from a private address, which DVBZig trusts. So the proxy
**must** let through only the console and block every media route. An
nginx example:

```nginx
server {
    listen 443 ssl;
    server_name tv.example.com;
    # ssl_certificate … ;

    # Live streams are authorised by network, not by sign-in: never proxy them.
    location ~ ^/api/v1/channels/[^/]+/stream { return 403; }
    location /api/  { proxy_pass http://192.168.1.20:6565; }
    location = /    { proxy_pass http://192.168.1.20:6565; }
    location ~ ^/(index\.html|app\.js|app\.css)$ { proxy_pass http://192.168.1.20:6565; }
    # Everything else (discover.json, lineup.*, auto/, xmltv.xml, playlists…)
    location /      { return 403; }
}
```

Then set `DVBZIG_COOKIE_SECURE=1` and `DVBZIG_ALLOWED_HOSTS=tv.example.com`
(the proxy's public name; without it DVBZig refuses sign-ins made through
the proxy). DVBZig doesn't read `X-Forwarded-For`, so
every sign-in through the proxy appears to come from the proxy's address.
Ten failed attempts within 15 minutes, from anyone, lock out sign-ins through
the proxy for five minutes.

## Troubleshooting

**DVBZig won't start.** Read the log (`docker compose logs dvbzig`). Startup
problems are reported in plain words:

| Message | Fix |
|---|---|
| `the data directory … is not writable by uid …` | Run the `chown` it prints, on the host folder set by `DVBZIG_DATA_PATH`. |
| `DVBZIG_HTTP_PORT must be a port number …` | Fix `DVBZIG_PORT` in `.env`. |
| `DVBZIG_TRUSTED_NETWORKS entry "…" is not a network in CIDR form` | Give every entry a prefix length, such as `192.168.1.50/32`. |
| `AddressInUse` | Another program uses that port. Pick another `DVBZIG_PORT`. |
| `DVBZIG_LOG_LEVEL "…" is not valid` | Use `error`, `warn`, `info` or `debug`, optionally with `scope=level` pairs; the message lists the scopes. |

**Reading the log.** Every line has a time, a level (`ERROR`, `WARN`,
`INFO`, `DEBUG`) and the part of DVBZig that wrote it. To see only problems:
`docker compose logs dvbzig | grep -E " (WARN|ERROR) "`, or
`journalctl -u dvbzig -p warning` without Docker. For more detail about one
area, set for example `DVBZIG_LOG_LEVEL=info,stream=debug,mux=debug` and
restart. See [`DVBZIG_LOG_LEVEL`](CONFIGURATION.md#dvbzig_log_level).

**No tuners appear.** Check `ls /dev/dvb` on the host first (see
[step 1](#1-check-your-tuner)). If the host sees them but DVBZig logs a
permission error, restart the container so it finds the tuners' group again.
If your compose file sets `user:`, `group_add` must match the group that owns
`/dev/dvb/adapter0/frontend0`. Tuners plugged in after DVBZig starts are
picked up automatically.

**The page won't open in the browser.** Make sure you used `http://`, not
`https://`, and the right port. Chrome and Firefox refuse some ports (6566,
6665–6669 and others) with `ERR_UNSAFE_PORT`; choose another. Check any
firewall on the server: `sudo ufw allow 6565/tcp` and `sudo ufw allow 65001/udp`.

**Can't sign in, though the password is right.** If you browse over plain
`http://`, `DVBZIG_COOKIE_SECURE` must be `0`.

**Plex doesn't find DVBZig.** Discovery needs UDP port 65001 open on the
server, and Plex on the same network or in host-network mode. Otherwise
enter the address by hand.

**Plex finds DVBZig but can't load channels, or reports an error.** Look at
Settings → Plex & apps → Who can connect. If Plex was refused, add its
network to `DVBZIG_TRUSTED_NETWORKS`.

**"All tuners in use".** Every tuner is busy on a different multiplex.
Channels on a multiplex that's already tuned still work. Add a tuner, or check
Tuners for a multiplex kept permanently ready.

**Channels are missing or the picture breaks up.** Check signal quality on
the Tuners page. Try the other transmitter suggestions in Settings →
Transmitter & channels, then scan again. A rescan never loses channel numbers
you already had.

**Reporting a bug:** Settings → About → *Copy diagnostic report*, and paste it
into a [bug report](https://github.com/ZackaryH8/DVBZig/issues/new/choose)
together with the relevant part of the log. Remove anything private first.
For questions, use [Discussions](https://github.com/ZackaryH8/DVBZig/discussions).

## Uninstalling

```sh
docker compose down --rmi all
rm -rf data          # deletes your channels, guide and users
```

Without Docker: `sudo systemctl disable --now dvbzig`, then remove
`/usr/local/bin/dvbzig`, `/usr/share/dvbzig`, `/etc/dvbzig`,
`/etc/systemd/system/dvbzig.service` and `/var/lib/dvbzig`.
