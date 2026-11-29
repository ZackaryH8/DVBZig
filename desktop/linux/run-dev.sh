#!/usr/bin/env bash
# Try the TV UI with the native Linux player, straight from the source tree.
#
# Starts the TV dev server (web/tv, port 5174), which proxies API and stream
# requests to a DVBZig instance (default http://127.0.0.1:6565), then opens
# the Linux host in a window pointed at it. Closing the window stops the dev
# server again. Nothing is built or installed, and the DVBZig instance itself
# is not touched.
#
#   desktop/linux/run-dev.sh                 # DVBZig on this machine
#   DVBZIG=http://tv-box:6565 desktop/linux/run-dev.sh
#   desktop/linux/run-dev.sh --fullscreen
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
web="$here/../../web"
backend=${DVBZIG:-http://127.0.0.1:6565}
port=${DVBZIG_TV_DEV_PORT:-5174}
windowed=--windowed
[[ ${1:-} == --fullscreen ]] && windowed=

if ! python3 -c 'import gi; gi.require_version("WebKit2", "4.1"); gi.require_version("Gst", "1.0"); from gi.repository import WebKit2, Gst' 2>/dev/null; then
	cat >&2 <<'EOF'
The Linux host needs WebKitGTK and GStreamer. On Ubuntu/Debian:

  sudo apt install gir1.2-webkit2-4.1 gir1.2-gst-plugins-base-1.0 \
    gstreamer1.0-gtk3 gstreamer1.0-plugins-good gstreamer1.0-plugins-bad \
    gstreamer1.0-libav gstreamer1.0-tools
EOF
	exit 1
fi

[[ -d "$web/node_modules" ]] || (cd "$web" && npm install)

dev_pid=
if curl -fsS -o /dev/null "http://127.0.0.1:$port/tv/" 2>/dev/null; then
	echo "Using the TV dev server already running on port $port."
else
	echo "Starting the TV dev server on port $port (API: $backend)…"
	# Its own process group, so npm, the shell and Vite all stop together.
	(cd "$web" && VITE_API_TARGET="$backend" exec setsid npm run -s dev:tv -- --port "$port" --strictPort) >/tmp/dvbzig-tv-dev.log 2>&1 &
	dev_pid=$!
	trap 'kill -- -$dev_pid 2>/dev/null || kill $dev_pid 2>/dev/null || true' EXIT
	for _ in $(seq 1 100); do
		curl -fsS -o /dev/null "http://127.0.0.1:$port/tv/" 2>/dev/null && break
		kill -0 $dev_pid 2>/dev/null || { cat /tmp/dvbzig-tv-dev.log >&2; exit 1; }
		sleep 0.2
	done
fi

python3 "$here/dvbzig-tv-linux.py" --url "http://127.0.0.1:$port/tv/" $windowed
