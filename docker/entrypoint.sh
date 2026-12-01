#!/bin/sh
# Container start: work out which user and groups DVBZig should run as, make
# the data folder theirs, then give up root for good and start DVBZig.
#
#   PUID, PGID      user and group to run as. Unset: whoever owns the data
#                   folder, or 1000 if that's root (Docker just created it).
#   DVBZIG_DVB_GID  an extra group for the tuners; normally detected.
#
# With `user:` in the compose file there is no root to give up, so this only
# starts DVBZig and the owner and groups are up to whoever set it.
set -eu

server=/usr/local/bin/dvbzig

if [ "$(id -u)" != 0 ]; then
  exec "$server" "$@"
fi

say() { echo "dvbzig-entrypoint: $*" >&2; }

# check_id NAME VALUE: VALUE must be a plain number.
check_id() {
  case "$2" in
    *[!0-9]*) say "$1 must be a number, not \"$2\" (find yours with: id -u ; id -g)"; exit 1 ;;
  esac
}

data=${DVBZIG_DATA_DIR:-/var/lib/dvbzig}
puid=${PUID:-}
pgid=${PGID:-}
extra_gid=${DVBZIG_DVB_GID:-}
check_id PUID "$puid"
check_id PGID "$pgid"
check_id DVBZIG_DVB_GID "$extra_gid"

mkdir -p "$data" || true
owner=$(stat -c %u "$data" 2>/dev/null || echo 0)
group=$(stat -c %g "$data" 2>/dev/null || echo 0)
if [ -z "$puid" ]; then
  puid=$owner
  [ "$puid" != 0 ] || puid=1000
fi
if [ -z "$pgid" ]; then
  pgid=$group
  [ "$pgid" != 0 ] || pgid=$puid
fi

# Only take over a folder that is clearly DVBZig's: empty, or holding its
# database or picons. A mistyped path to someone's home or media folder must
# not be re-owned; DVBZig says what to do if it can't write there.
ours() {
  [ -e "$data/dvbzig.sqlite3" ] || [ -d "$data/picons" ] ||
    [ -z "$(find "$data" -mindepth 1 -maxdepth 1 ! -name lost+found ! -name @eaDir -print -quit)" ]
}

# PUID=0 can already write everywhere, so it changes nothing.
if [ "$puid" != 0 ] && [ -n "$(find "$data" -xdev ! -user "$puid" -print -quit 2>/dev/null)" ]; then
  if ours; then
    if find "$data" -xdev ! -user "$puid" -exec chown -h "$puid:$pgid" {} +; then
      say "data folder now belongs to $puid:$pgid"
    else
      say "could not change the owner of everything in the data folder to $puid:$pgid (network share or read-only?)"
    fi
  elif [ "$owner" != "$puid" ]; then
    say "data folder belongs to uid $owner and holds files that aren't DVBZig's, so its owner was left alone"
  fi
fi

# Every group that owns a tuner device, plus any from `group_add:`. 44 is
# "video" on Debian and Ubuntu, for tuners that get plugged in later.
groups=
add_group() {
  case ",$groups," in
    *",$1,"*) ;;
    *) groups="${groups:+$groups,}$1" ;;
  esac
}
add_group "$pgid"
for gid in $(id -G); do
  [ "$gid" = 0 ] || add_group "$gid"
done
tuners=0
for node in /dev/dvb/adapter*/*; do
  [ -c "$node" ] || continue
  tuners=1
  add_group "$(stat -c %g "$node")"
done
[ "$tuners" = 1 ] || add_group 44
[ -z "$extra_gid" ] || add_group "$extra_gid"

say "running as $puid:$pgid, groups $groups"
export HOME="$data"
exec setpriv --reuid="$puid" --regid="$pgid" --groups="$groups" "$server" "$@"
