#!/bin/sh
# Nightly copy-only backup from the NAS to S3 Deep Archive.
#
# Deliberately uses `rclone copy`, not `sync`: this never deletes anything
# from the backup, even if a file is removed locally. File deletions are
# managed manually, on purpose — this script will never be the reason
# something irreplaceable disappears from storage.
#
# Requires:
#   - rclone installed at RCLONE below (see README for how to install it
#     standalone — do NOT point this at a path inside an app like Cloud
#     Backup Center; if that app gets uninstalled, the binary goes with it)
#   - an rclone.conf with an S3 remote configured (see config/rclone.conf.example)
#   - a backup.conf with your own paths (see config/backup.conf.example)

RCLONE="/usr/local/etc/mateo-scripts/bin/rclone"
CONFIG="/usr/local/etc/mateo-scripts/rclone.conf"
BACKUP_CONF="/usr/local/etc/mateo-scripts/backup.conf"
[ -f "$BACKUP_CONF" ] && . "$BACKUP_CONF"

REMOTE="${RCLONE_REMOTE:?Set RCLONE_REMOTE in backup.conf}"
SRC="${SRC_PATH:?Set SRC_PATH in backup.conf}"
DST="${DST_PATH:?Set DST_PATH in backup.conf}"
LOGDIR="/usr/local/etc/mateo-scripts/logs"
LOGFILE="${LOGDIR}/sync-$(date +%Y%m%d-%H%M%S).log"
NOTIFY="$(dirname "$0")/notify.sh"

mkdir -p "$LOGDIR"

"$RCLONE" copy "$SRC" "$DST" \
  --config="$CONFIG" \
  --s3-storage-class DEEP_ARCHIVE \
  --transfers=8 \
  --checkers=8 \
  --stats=1m \
  --stats-one-line \
  --log-file="$LOGFILE" \
  --log-level=INFO

EXIT_CODE=$?

# Machine-checkable marker for check_sync_health.sh — don't rely on parsing
# rclone's own log wording, which varies depending on whether anything
# actually transferred that night.
echo "SYNC_RESULT exit_code=$EXIT_CODE" >> "$LOGFILE"

# Keep only the last 30 log files
ls -1t "$LOGDIR"/sync-*.log 2>/dev/null | tail -n +31 | xargs -r rm -f

if [ $EXIT_CODE -ne 0 ]; then
  echo "$(date): sync FAILED with exit code $EXIT_CODE" >> "${LOGDIR}/failures.log"
  "$NOTIFY" "[$(hostname)] NAS backup FAILED (exit $EXIT_CODE). Check $LOGFILE" high
fi

exit $EXIT_CODE
