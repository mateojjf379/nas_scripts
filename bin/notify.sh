#!/bin/sh
# Shared notification helper for the NAS scripts.
#
# Reads config from NOTIFY_CONF (default: /usr/local/etc/mateo-scripts/notify.conf).
# See config/notify.conf.example for the format. Supports either or both of:
#   NTFY_TOPIC=your-private-topic-name
#   WEBHOOK_URL=https://hooks.slack.com/services/...  (or any Slack/Discord-style webhook)
#
# Usage: notify.sh "message text" ["priority"]
#   priority is only used by ntfy (min|low|default|high|urgent), ignored otherwise.

CONF="${NOTIFY_CONF:-/usr/local/etc/mateo-scripts/notify.conf}"
[ -f "$CONF" ] && . "$CONF"

MSG="$1"
PRIORITY="${2:-default}"

if [ -z "$MSG" ]; then
  echo "Usage: $0 \"message\" [priority]" >&2
  exit 1
fi

if [ -n "$NTFY_TOPIC" ]; then
  curl -fsS -H "Priority: $PRIORITY" -H "Title: NAS Scripts" -d "$MSG" \
    "https://ntfy.sh/${NTFY_TOPIC}" >/dev/null 2>&1
fi

if [ -n "$WEBHOOK_URL" ]; then
  ESCAPED=$(printf '%s' "$MSG" | sed 's/\\/\\\\/g; s/"/\\"/g')
  curl -fsS -X POST -H "Content-Type: application/json" \
    -d "{\"text\":\"${ESCAPED}\"}" "$WEBHOOK_URL" >/dev/null 2>&1
fi

if [ -z "$NTFY_TOPIC" ] && [ -z "$WEBHOOK_URL" ]; then
  echo "$(date): $MSG" >> "${NOTIFY_FALLBACK_LOG:-/usr/local/etc/mateo-scripts/logs/alerts.log}"
fi
