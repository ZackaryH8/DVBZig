#!/usr/bin/env bash
# Prepare a Docker Compose install of DVBZig: check the host, ask a few
# questions (each has a sensible default) and write `.env`.
#
#   ./scripts/setup.sh          ask before each setting
#   ./scripts/setup.sh --yes    accept every default without asking
#
# Running it again keeps the answers already in `.env` as the new defaults.
set -euo pipefail

cd "$(dirname "$0")/.."
env_file=.env
assume_yes=0

for argument in "$@"; do
  case "$argument" in
    -y|--yes) assume_yes=1 ;;
    -h|--help) sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown option: $argument (try --help)" >&2; exit 2 ;;
  esac
done

bold() { printf '\033[1m%s\033[0m\n' "$*"; }
ok() { printf '  \033[32m✓\033[0m %s\n' "$*"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$*"; }
fail() { printf '  \033[31m✗\033[0m %s\n' "$*"; }

# ask VARIABLE "Question" default
ask() {
  local name=$1 question=$2 default=$3 answer
  if [[ $assume_yes == 1 || ! -t 0 ]]; then
    printf -v "$name" '%s' "$default"
    return
  fi
  read -r -p "  $question [$default]: " answer || true
  printf -v "$name" '%s' "${answer:-$default}"
}

confirm() {
  local question=$1 default=${2:-n} answer
  if [[ $assume_yes == 1 || ! -t 0 ]]; then [[ $default == y ]]; return; fi
  read -r -p "  $question [$( [[ $default == y ]] && echo Y/n || echo y/N )]: " answer || true
  answer=${answer:-$default}
  [[ $answer == [yY]* ]]
}

# Read a value from an existing .env so a re-run keeps earlier answers.
existing() {
  local name=$1 fallback=$2 line
  if [[ -f $env_file ]] && line=$(grep -E "^${name}=" "$env_file" | tail -n 1); then
    printf '%s' "${line#*=}"
  else
    printf '%s' "$fallback"
  fi
}

# Ports Chrome and Firefox refuse to open (net::ERR_UNSAFE_PORT).
browser_blocked_port() {
  case " 1 7 9 11 13 15 17 19 20 21 22 23 25 37 42 43 53 69 77 79 87 95 101 102 103 104 109 110 111 113 115 117 119 123 135 137 139 143 161 179 389 427 465 512 513 514 515 526 530 531 532 540 548 554 556 563 587 601 636 989 990 993 995 1719 1720 1723 2049 3659 4045 4190 5060 5061 6000 6566 6665 6666 6667 6668 6669 6679 6697 10080 " in
    *" $1 "*) return 0 ;;
  esac
  return 1
}

port_in_use() {
  command -v ss >/dev/null 2>&1 || return 1
  ss -Hltn "sport = :$1" 2>/dev/null | grep -q .
}

bold "DVBZig setup"
echo

bold "Checking this computer"
if command -v docker >/dev/null 2>&1; then
  ok "Docker $(docker --version 2>/dev/null | sed 's/^Docker version //; s/,.*//')"
else
  fail "Docker is not installed. See https://docs.docker.com/engine/install/"
  exit 1
fi
if docker compose version >/dev/null 2>&1; then
  ok "Docker Compose $(docker compose version --short 2>/dev/null)"
else
  fail "The Docker Compose plugin is missing (the 'docker compose' command)."
  exit 1
fi

shopt -s nullglob
frontends=(/dev/dvb/adapter*/frontend*)
shopt -u nullglob
if ((${#frontends[@]})); then
  ok "${#frontends[@]} tuner(s) found: ${frontends[*]}"
  detected_dvb_gid=$(stat -c %g "${frontends[0]}")
  ok "Tuners belong to group $(stat -c %G "${frontends[0]}") (GID $detected_dvb_gid)"
else
  warn "No tuners under /dev/dvb. Plug one in (DVBZig picks it up later), or"
  warn "check its driver/firmware with: dmesg | grep -i dvb"
  detected_dvb_gid=44
fi
echo

if [[ -f $env_file ]]; then
  bold "An existing $env_file was found; its values are the defaults below."
  echo
fi

bold "Settings (press Enter to keep the value in brackets)"

interactive=1
[[ $assume_yes == 1 || ! -t 0 ]] && interactive=0
while :; do
  ask port "Web/Plex port" "$(existing DVBZIG_PORT 6565)"
  problem=
  if ! [[ $port =~ ^[0-9]+$ ]] || ((port < 1 || port > 65535)); then
    problem="$port is not a port number between 1 and 65535"
  elif browser_blocked_port "$port"; then
    problem="Browsers refuse to open port $port. Pick another (6565 is the default)."
  fi
  if [[ -n $problem ]]; then
    fail "$problem"
    ((interactive)) || exit 1
    continue
  fi
  if port_in_use "$port" && ! docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$(existing DVBZIG_CONTAINER_NAME dvbzig)"; then
    warn "Something is already listening on port $port; DVBZig will fail to start while it is."
    if ((interactive)) && ! confirm "Use port $port anyway?" n; then continue; fi
  fi
  break
done

ask data_path "Where to keep the database on this computer" "$(existing DVBZIG_DATA_PATH ./data)"

# Run as whoever is setting this up (or the sudo caller), so they own the data.
default_uid=${SUDO_UID:-$(id -u)}
default_gid=${SUDO_GID:-$(id -g)}
if [[ $default_uid == 0 ]]; then default_uid=10001; default_gid=10001; fi
run_uid=$(existing DVBZIG_UID "$default_uid")
run_gid=$(existing DVBZIG_GID "$default_gid")

ask dvb_gid "Group ID that owns the tuners" "$(existing DVBZIG_DVB_GID "$detected_dvb_gid")"

detected_tz=$( (timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null) | head -n 1 )
ask tz "Time zone" "$(existing TZ "${detected_tz:-Europe/London}")"

ask trusted "Networks allowed to use Plex/streams (blank = all private ranges)" "$(existing DVBZIG_TRUSTED_NETWORKS '')"
ask linger "Seconds to keep a channel tuned after the last viewer" "$(existing DVBZIG_TUNER_LINGER_SECONDS 30)"
ask instance_name "Name for this tuner in Plex (blank = default)" "$(existing DVBZIG_INSTANCE_NAME '')"
echo

bold "Preparing the data directory"
if [[ ! -d $data_path ]]; then
  mkdir -p "$data_path"
  ok "Created $data_path"
fi
owner=$(stat -c %u "$data_path")
if [[ $owner == "$run_uid" ]]; then
  ok "$data_path is owned by UID $run_uid"
else
  warn "$data_path is owned by UID $owner, but the container will run as UID $run_uid."
  if confirm "Fix it now with: sudo chown -R $run_uid:$run_gid $data_path ?" y; then
    sudo chown -R "$run_uid:$run_gid" "$data_path"
    ok "Ownership fixed"
  else
    warn "DVBZig will refuse to start until that directory is writable by UID $run_uid."
  fi
fi
echo

if [[ -f $env_file ]]; then
  cp "$env_file" "$env_file.bak"
  ok "Saved the previous settings to $env_file.bak"
fi
cat >"$env_file" <<EOF
# Written by scripts/setup.sh on $(date -u +%Y-%m-%d). Edit freely; see
# .env.example or docs/CONFIGURATION.md for every option, then run
#   docker compose up -d
DVBZIG_PORT=$port
DVBZIG_HTTPS_PORT=$(existing DVBZIG_HTTPS_PORT 6443)
DVBZIG_TLS_CERT=$(existing DVBZIG_TLS_CERT '')
DVBZIG_TLS_KEY=$(existing DVBZIG_TLS_KEY '')
DVBZIG_BIND_ADDRESS=$(existing DVBZIG_BIND_ADDRESS '')
DVBZIG_TRUSTED_NETWORKS=$trusted
DVBZIG_DATA_PATH=$data_path
DVBZIG_UID=$run_uid
DVBZIG_GID=$run_gid
DVBZIG_DVB_GID=$dvb_gid
DVBZIG_TUNER_LINGER_SECONDS=$linger
DVBZIG_INSTANCE_NAME=$instance_name
DVBZIG_COOKIE_SECURE=$(existing DVBZIG_COOKIE_SECURE 0)
DVBZIG_LOG_LEVEL=$(existing DVBZIG_LOG_LEVEL '')
DVBZIG_LOG_FORMAT=$(existing DVBZIG_LOG_FORMAT '')
TZ=$tz
EOF
ok "Wrote $env_file"
echo

address=$(hostname -I 2>/dev/null | awk '{print $1}')
address=${address:-localhost}

if confirm "Download and start DVBZig now?" y; then
  # The prebuilt image, or a local build when it can't be downloaded (no
  # network, or a fork with no published image yet).
  if ! docker compose pull; then
    warn "Couldn't download the prebuilt image; building it here instead (a few minutes)."
    docker compose build
  fi
  docker compose up -d
  echo
  bold "DVBZig is starting."
else
  echo
  bold "When you are ready, start it with:"
  echo "    docker compose up -d"
fi
echo
https_port=$(existing DVBZIG_HTTPS_PORT 6443)
echo "  Open http://$address:$port in a browser."
echo "  Sign in as admin / admin; you will be asked to choose a new password."
if [[ $https_port != 0 ]]; then
  echo "  TV app with HD channels: https://$address:$https_port/tv/"
  echo "    (the first time, your browser asks whether to trust DVBZig's certificate)"
fi
echo "  Logs:   docker compose logs -f dvbzig"
echo "  Guide:  docs/INSTALL.md"
