#!/usr/bin/env python3
"""
Watches S3 cost and total stored bytes for the backup bucket, and alerts via
ntfy/webhook if either jumps abnormally.

This runs on the Mac (or any machine with AWS credentials configured), not
the NAS — Cost Explorer and CloudWatch calls need an IAM principal, and the
NAS's rclone setup deliberately only has S3 permissions on the one bucket,
nothing account-level like ce:GetCostAndUsage.

Required IAM permissions (read-only):
  - ce:GetCostAndUsage
  - cloudwatch:GetMetricStatistics

Config: reads BUCKET_NAME from ~/.nas_scripts/backup.conf (see
config/backup.conf.example) and notify settings from ~/.nas_scripts/notify.conf
(see config/notify.conf.example) — same format as the NAS scripts' configs:
  BUCKET_NAME=your-bucket-name
  NTFY_TOPIC=your-private-topic-name
and/or:
  WEBHOOK_URL=https://hooks.slack.com/services/...

Intended to run once a day via cron or launchd. See README for setup.
"""
import boto3
import json
import os
import sys
import urllib.request
from datetime import date, timedelta

# Alert if yesterday's S3 cost is more than this many times the trailing
# daily average AND above the dollar floor (the floor avoids alerting on
# normal noise when costs are only a few cents).
COST_SPIKE_MULTIPLIER = 3.0
COST_SPIKE_FLOOR_USD = 2.00

# Alert if total stored bytes grow by more than this between checks.
STORAGE_JUMP_GB = 500

STATE_DIR = os.path.expanduser("~/.nas_scripts")
STATE_FILE = os.path.join(STATE_DIR, "last_storage_bytes.txt")
NOTIFY_CONF = os.environ.get("NOTIFY_CONF", os.path.join(STATE_DIR, "notify.conf"))
BACKUP_CONF = os.environ.get("BACKUP_CONF", os.path.join(STATE_DIR, "backup.conf"))


def load_conf(path):
    conf = {}
    if os.path.exists(path):
        with open(path) as f:
            for line in f:
                line = line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                k, v = line.split("=", 1)
                conf[k.strip()] = v.strip()
    return conf


def notify(message, priority="default"):
    conf = load_conf(NOTIFY_CONF)
    if not conf:
        print(f"[no notify.conf found at {NOTIFY_CONF}] {message}")
        return
    if "NTFY_TOPIC" in conf:
        req = urllib.request.Request(
            f"https://ntfy.sh/{conf['NTFY_TOPIC']}",
            data=message.encode(),
            headers={"Priority": priority, "Title": "AWS S3 Watch"},
            method="POST",
        )
        urllib.request.urlopen(req, timeout=10)
    if "WEBHOOK_URL" in conf:
        payload = json.dumps({"text": message}).encode()
        req = urllib.request.Request(
            conf["WEBHOOK_URL"], data=payload,
            headers={"Content-Type": "application/json"}, method="POST",
        )
        urllib.request.urlopen(req, timeout=10)


def get_daily_s3_cost(days=8):
    ce = boto3.client("ce", region_name="us-east-1")
    end = date.today()
    start = end - timedelta(days=days)
    resp = ce.get_cost_and_usage(
        TimePeriod={"Start": start.isoformat(), "End": end.isoformat()},
        Granularity="DAILY",
        Metrics=["UnblendedCost"],
        Filter={"Dimensions": {"Key": "SERVICE", "Values": ["Amazon Simple Storage Service"]}},
    )
    return [
        (r["TimePeriod"]["Start"], float(r["Total"]["UnblendedCost"]["Amount"]))
        for r in resp["ResultsByTime"]
    ]


def get_bucket_storage_bytes(bucket):
    cw = boto3.client("cloudwatch", region_name="us-east-1")
    end = date.today()
    start = end - timedelta(days=4)
    storage_types = [
        "StandardStorage",
        "StandardIAStorage",
        "IntelligentTieringFAStorage",
        "GlacierInstantRetrievalStorage",
        "GlacierStorage",
        "DeepArchiveStorage",
    ]
    total = 0
    for storage_type in storage_types:
        resp = cw.get_metric_statistics(
            Namespace="AWS/S3",
            MetricName="BucketSizeBytes",
            Dimensions=[
                {"Name": "BucketName", "Value": bucket},
                {"Name": "StorageType", "Value": storage_type},
            ],
            StartTime=start.isoformat(),
            EndTime=end.isoformat(),
            Period=86400,
            Statistics=["Average"],
        )
        points = sorted(resp["Datapoints"], key=lambda d: d["Timestamp"])
        if points:
            total += points[-1]["Average"]
    return total


def check_cost():
    costs = get_daily_s3_cost()
    if len(costs) < 2:
        return
    yesterday_date, yesterday_cost = costs[-1]
    history = [c for _, c in costs[:-1]]
    baseline = sum(history) / len(history) if history else 0
    if (
        yesterday_cost > COST_SPIKE_FLOOR_USD
        and baseline > 0
        and yesterday_cost > baseline * COST_SPIKE_MULTIPLIER
    ):
        notify(
            f"S3 cost spike: {yesterday_date} cost ${yesterday_cost:.2f} vs "
            f"${baseline:.2f}/day trailing average ({yesterday_cost / baseline:.1f}x). "
            f"Check Cost Explorer for what changed.",
            priority="high",
        )


def check_storage_growth(bucket):
    current_bytes = get_bucket_storage_bytes(bucket)
    if not current_bytes:
        return
    os.makedirs(STATE_DIR, exist_ok=True)
    if os.path.exists(STATE_FILE):
        with open(STATE_FILE) as f:
            prev_bytes = float(f.read().strip() or 0)
        delta_gb = (current_bytes - prev_bytes) / 1024**3
        if delta_gb > STORAGE_JUMP_GB:
            notify(
                f"S3 storage jumped by {delta_gb:,.1f} GB since the last check "
                f"(now {current_bytes / 1024**3:,.1f} GB total). Check for a "
                f"duplication bug before it compounds.",
                priority="high",
            )
    with open(STATE_FILE, "w") as f:
        f.write(str(current_bytes))


def main():
    backup_conf = load_conf(BACKUP_CONF)
    bucket = backup_conf.get("BUCKET_NAME")
    if not bucket:
        sys.exit(
            f"BUCKET_NAME not set in {BACKUP_CONF}. "
            f"Copy config/backup.conf.example there and fill it in."
        )
    check_cost()
    check_storage_growth(bucket)


if __name__ == "__main__":
    main()
