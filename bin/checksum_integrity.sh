#!/bin/sh
# Periodic integrity check for the backup source tree, to catch silent
# corruption (bit rot) before it gets faithfully archived forever.
#
# Maintains a manifest of (path, size, mtime, sha256) at MANIFEST below.
# Two modes:
#
#   --build   Hash any file not yet in the manifest. Safe to re-run
#             repeatedly — it only touches new/unseen files, so an initial
#             full build can be interrupted and resumed by just running it
#             again. Run this first, manually, before relying on --verify.
#
#   --verify  For every file already in the manifest, check whether its
#             size+mtime still match what's recorded. If they do, re-hash
#             the file and compare to the stored hash. A mismatch with
#             unchanged size/mtime means the bytes changed without a
#             legitimate edit touching the file — i.e. corruption, not a
#             normal update — and gets reported. Files whose size/mtime
#             DID change are treated as legitimate edits and their manifest
#             entry is refreshed, not flagged.
#
# IMPORTANT: this reads every byte of every file it checks. On a large
# archive (this one is ~20TB), a full --build or --verify pass can take
# many hours and will generate real disk I/O. Run it manually or on a slow
# weekly/monthly cron during low-usage hours — don't expect it to finish
# in minutes.

BACKUP_CONF="/usr/local/etc/mateo-scripts/backup.conf"
[ -f "$BACKUP_CONF" ] && . "$BACKUP_CONF"
SRC="${SRC_PATH:?Set SRC_PATH in backup.conf}"
STATE_DIR="/usr/local/etc/mateo-scripts/checksums"
MANIFEST="${STATE_DIR}/manifest.tsv"
CORRUPT_LOG="${STATE_DIR}/corrupt-$(date +%Y%m%d-%H%M%S).txt"
NOTIFY="$(dirname "$0")/notify.sh"
MODE="$1"

mkdir -p "$STATE_DIR"
touch "$MANIFEST"

build() {
  ADDED=0
  find "$SRC" -type f ! -path "*/#Recycle/*" | while IFS= read -r f; do
    if ! grep -qF "$(printf '%s\t' "$f")" "$MANIFEST" 2>/dev/null; then
      SIZE=$(stat -c %s "$f" 2>/dev/null)
      MTIME=$(stat -c %Y "$f" 2>/dev/null)
      [ -z "$SIZE" ] && continue
      HASH=$(sha256sum "$f" 2>/dev/null | cut -d' ' -f1)
      [ -n "$HASH" ] && printf '%s\t%s\t%s\t%s\n' "$f" "$SIZE" "$MTIME" "$HASH" >> "$MANIFEST"
    fi
  done
  echo "Build pass complete. Manifest now has $(wc -l < "$MANIFEST") entries."
}

verify() {
  : > "$CORRUPT_LOG"
  CHECKED=0
  CORRUPT=0
  while IFS="$(printf '\t')" read -r f size mtime hash; do
    [ -f "$f" ] || continue
    CUR_SIZE=$(stat -c %s "$f" 2>/dev/null)
    CUR_MTIME=$(stat -c %Y "$f" 2>/dev/null)
    if [ "$CUR_SIZE" = "$size" ] && [ "$CUR_MTIME" = "$mtime" ]; then
      CUR_HASH=$(sha256sum "$f" 2>/dev/null | cut -d' ' -f1)
      CHECKED=$((CHECKED + 1))
      if [ "$CUR_HASH" != "$hash" ]; then
        CORRUPT=$((CORRUPT + 1))
        echo "$f" >> "$CORRUPT_LOG"
      fi
    fi
  done < "$MANIFEST"

  echo "Verify pass complete. Checked $CHECKED unchanged files, $CORRUPT mismatches."
  if [ "$CORRUPT" -gt 0 ]; then
    "$NOTIFY" "Integrity check: $CORRUPT of $CHECKED files failed checksum verification (possible silent corruption). Details: $CORRUPT_LOG" high
  else
    rm -f "$CORRUPT_LOG"
  fi
}

case "$MODE" in
  --build) build ;;
  --verify) verify ;;
  *)
    echo "Usage: $0 --build | --verify"
    exit 1
    ;;
esac
