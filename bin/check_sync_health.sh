#!/bin/sh
# Independent watchdog for the nightly backup (sync_backup.sh).
#
# Run this on its own cron schedule a bit after the backup is expected to
# finish (e.g. the sync runs at 2:30 AM and takes ~15-20 min on this
# dataset, so 3:15 AM gives a comfortable buffer). It exists specifically
# to catch failures sync_backup.sh can't report on itself — like a missing
# dependency that kills the script (exit 127) before it ever writes a log,
# which is exactly how this script came to exist: an app uninstall silently
# deleted the rclone binary the sync job depended on, and the failure sat
# unnoticed for a day before anyone checked by hand.
#
# Checks, in order:
#   1. A log file was created for today at all.
#   2. That log reached the SYNC_RESULT marker sync_backup.sh appends at
#      the very end (if it's missing, the script crashed or was killed
#      mid-run and never got that far).
#   3. SYNC_RESULT reports exit_code=0.

LOGDIR="/usr/local/etc/mateo-scripts/logs"
NOTIFY="$(dirname "$0")/notify.sh"
TODAY=$(date +%Y%m%d)

LOG=$(ls -1t "$LOGDIR"/sync-"$TODAY"-*.log 2>/dev/null | head -1)

if [ -z "$LOG" ]; then
  "$NOTIFY" "[$(hostname)] Backup watchdog: no sync log found for today ($TODAY). The nightly job may not have run at all — check cron and that the rclone binary still exists." high
  exit 1
fi

RESULT_LINE=$(grep "^SYNC_RESULT" "$LOG")

if [ -z "$RESULT_LINE" ]; then
  "$NOTIFY" "[$(hostname)] Backup watchdog: $(basename "$LOG") exists but never finished — no SYNC_RESULT marker. It was likely killed mid-run or crashed." high
  exit 1
fi

if [ "$RESULT_LINE" != "SYNC_RESULT exit_code=0" ]; then
  "$NOTIFY" "[$(hostname)] Backup watchdog: $(basename "$LOG") reports $RESULT_LINE. Check the log for details." high
  exit 1
fi

exit 0
