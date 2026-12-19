#!/bin/bash
# Sync edits from ~/i/fund-radar/ into the live Omarchy plugin directory.
# Runs as a systemd user service; reacts to file events with a short debounce.
set -u

SRC="$HOME/i/fund-radar"
DST="$HOME/.config/omarchy/plugins/deus.fund-radar"

sync_now() {
  rsync -a --delete \
    --exclude='sync.sh' \
    "$SRC/" "$DST/"
}

# Initial sync so the two are identical from the start.
sync_now

# Debounce: editors often fire several events per save.
while true; do
  inotifywait -r -q -e close_write,moved_to,create,delete,move --exclude 'sync\.sh$' "$SRC" >/dev/null 2>&1 || sleep 2
  sleep 0.5
  while inotifywait -r -q -t 1 -e close_write,moved_to,create,delete,move --exclude 'sync\.sh$' "$SRC" >/dev/null 2>&1; do
    sleep 0.5
  done
  sync_now
done
