#!/bin/sh
# Runs Lenticular as PUID:PGID (Unraid: 99:100, nobody:users) with UMASK, so the files it writes
# belong to you, not root.
set -e

PUID="${PUID:-99}"
PGID="${PGID:-100}"
UMASK="${UMASK:-022}"
umask "$UMASK"

if [ "$(id -u)" = "0" ]; then
  mkdir -p /config /output
  # /config is Lenticular's own: make sure the runtime user owns it (only what isn't theirs yet).
  find /config -xdev \( ! -user "$PUID" -o ! -group "$PGID" \) -exec chown "$PUID:$PGID" {} + 2>/dev/null || true
  # /output: the folder itself only; what's inside is yours.
  if [ "$(stat -c %u /output)" = "0" ] && [ "$PUID" != "0" ]; then chown "$PUID:$PGID" /output 2>/dev/null || true; fi
  if ! setpriv --reuid="$PUID" --regid="$PGID" --clear-groups true 2>/dev/null; then
    echo "entrypoint: can't switch to $PUID:$PGID, running as root" >&2
    exec /usr/local/bin/lenticular-server "$@"
  fi
  export HOME=/config
  exec setpriv --reuid="$PUID" --regid="$PGID" --clear-groups /usr/local/bin/lenticular-server "$@"
fi
exec /usr/local/bin/lenticular-server "$@"
