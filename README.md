# nas_scripts

Scripts for automating my ASUSTOR NAS: a copy-only nightly backup to S3
Deep Archive, a watchdog that catches when that backup silently fails, a
checksum-based integrity check for bit rot, and an S3 cost/storage
trip-wire that watches the AWS bill from the Mac side.

This replaced ASUSTOR's own Cloud Backup Center app after it turned out to
have a serious bug: its internal "move" step interacted badly with S3
object versioning and silently duplicated storage for over a year, turning
a ~$23/month bill into ~$360/month before anyone noticed. These scripts are
deliberately simple and inspectable — plain shell calling `rclone`
directly, nothing that can hide that kind of bug behind a black box.

## What's in here

```
bin/
  sync_backup.sh          nightly copy-only backup, runs on the NAS
  check_sync_health.sh    watchdog, runs on the NAS a bit after the backup
  checksum_integrity.sh   bit-rot checker, runs on the NAS (manual/weekly)
  notify.sh               shared alert helper (ntfy.sh / webhook), NAS-side
mac/
  check_s3_cost.py        S3 cost + storage trip-wire, runs on the Mac
config/
  rclone.conf.example     template — copy to rclone.conf, fill in, never commit
  notify.conf.example     template — copy to notify.conf, fill in, never commit
  backup.conf.example     template — copy to backup.conf, fill in, never commit
  crontab.example         example NAS cron entries
```

**No real credentials, bucket names, share paths, or webhook URLs live in
this repo.** `rclone.conf`, `notify.conf`, and `backup.conf` are gitignored;
only their `.example` templates are tracked, with placeholders instead of
real values. Treat the real versions the same way you'd treat a password
file — `rclone.conf` genuinely is one.

## Design choices worth knowing

- **Copy-only, never sync.** `sync_backup.sh` uses `rclone copy`, not
  `sync`. It will never delete anything from the backup, even if a file
  disappears locally. Deletions are a manual, deliberate action — this
  script will never be the reason something irreplaceable vanishes.
- **rclone lives in its own directory, not inside an app.** An earlier
  version pointed at the rclone binary bundled with Cloud Backup Center.
  When that app got uninstalled, the binary went with it and the nightly
  backup started failing with no visible error until someone checked by
  hand. rclone is now installed standalone at
  `/usr/local/etc/mateo-scripts/bin/rclone`, owned by nothing but this repo.
- **The watchdog is a separate script on a separate cron line**, not a
  check bolted onto the end of the backup script. If the backup script
  itself can't run (missing binary, bad permissions, whatever), it can't be
  trusted to report its own failure. A script with no dependency on the
  backup succeeding is what actually catches that case.

## One-time setup

### 1. Get AWS credentials

You need an IAM user scoped as narrowly as possible — not your root
account, not an admin user.

**For the NAS (S3 read/write on one bucket only):**

1. In the AWS Console, go to **IAM → Users → Create user**. Name it
   something like `nas-backup`. Do **not** grant console access.
2. Attach an inline policy (or a customer-managed policy) scoped to just
   your backup bucket:

   ```json
   {
     "Version": "2012-10-17",
     "Statement": [
       {
         "Effect": "Allow",
         "Action": ["s3:ListBucket"],
         "Resource": "arn:aws:s3:::YOUR_BUCKET_NAME"
       },
       {
         "Effect": "Allow",
         "Action": ["s3:GetObject", "s3:PutObject"],
         "Resource": "arn:aws:s3:::YOUR_BUCKET_NAME/*"
       }
     ]
   }
   ```

3. Go to the user's **Security credentials** tab → **Create access key**
   → choose "Application running outside AWS" (or similar) → copy the
   **Access key ID** and **Secret access key**. The secret is shown only
   once — save it now.

**For the Mac (cost/storage watching only — can be the same or a
different IAM user):**

Attach a separate read-only policy:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": ["ce:GetCostAndUsage", "cloudwatch:GetMetricStatistics"],
      "Resource": "*"
    }
  ]
}
```

(Cost Explorer and CloudWatch don't support resource-level scoping down to
a single bucket for these calls — `"*"` is as narrow as it gets here. The
permissions themselves are read-only, so the blast radius is "someone can
see your AWS bill," not "someone can touch your data.")

If you already have AWS CLI / boto3 set up on your Mac with credentials
that can do this (check with `aws sts get-caller-identity`), you can reuse
that instead of creating a second user.

### 2. Set up the NAS

SSH into the NAS, then:

```sh
# Create the script + config directory
sudo mkdir -p /usr/local/etc/mateo-scripts/bin
sudo mkdir -p /usr/local/etc/mateo-scripts/logs
sudo mkdir -p /usr/local/etc/mateo-scripts/checksums
```

**Install rclone standalone** (don't rely on any app's bundled copy).
Check your NAS's architecture first — `uname -m` — and use the matching
build; an `amd64` binary silently won't run at all on an `arm64` box:

```sh
cd /tmp
ARCH=amd64   # or arm64 — match whatever `uname -m` actually reports
             # (x86_64 -> amd64, aarch64 -> arm64)
curl -fsSL -o rclone.zip "https://downloads.rclone.org/rclone-current-linux-${ARCH}.zip"
unzip -q -o rclone.zip
DIR=$(find /tmp -maxdepth 1 -iname "rclone-*-linux-${ARCH}" -type d | head -1)
sudo cp "$DIR/rclone" /usr/local/etc/mateo-scripts/bin/rclone
sudo chmod 755 /usr/local/etc/mateo-scripts/bin/rclone
sudo chown root:root /usr/local/etc/mateo-scripts/bin/rclone
rm -rf rclone.zip "$DIR"
/usr/local/etc/mateo-scripts/bin/rclone version   # sanity check
```

**Copy this repo's scripts onto the NAS.** The NAS doesn't have `git`
installed, so clone this repo on your Mac and `scp` the files over instead:

```sh
# From your Mac, inside a clone of this repo:
scp bin/*.sh your-nas-user@<nas-ip>:/tmp/
ssh your-nas-user@<nas-ip>
  sudo cp /tmp/sync_backup.sh /tmp/check_sync_health.sh /tmp/checksum_integrity.sh /tmp/notify.sh \
    /usr/local/etc/mateo-scripts/bin/
  sudo chmod 755 /usr/local/etc/mateo-scripts/bin/*.sh
  sudo chown root:root /usr/local/etc/mateo-scripts/bin/*.sh
  rm -f /tmp/*.sh
```

**Create your real config files** (on the NAS):

```sh
sudo cp config/rclone.conf.example /usr/local/etc/mateo-scripts/rclone.conf
sudo vi /usr/local/etc/mateo-scripts/rclone.conf   # fill in your access key / secret

sudo cp config/notify.conf.example /usr/local/etc/mateo-scripts/notify.conf
sudo vi /usr/local/etc/mateo-scripts/notify.conf   # fill in your ntfy topic or webhook

sudo cp config/backup.conf.example /usr/local/etc/mateo-scripts/backup.conf
sudo vi /usr/local/etc/mateo-scripts/backup.conf   # fill in your share path, bucket, remote name

# Lock down the credentials file
sudo chmod 600 /usr/local/etc/mateo-scripts/rclone.conf
sudo chown root:root /usr/local/etc/mateo-scripts/rclone.conf
```

`sync_backup.sh` and `checksum_integrity.sh` both read their paths from
`backup.conf` at runtime rather than having them hardcoded, so the scripts
themselves stay generic and shareable — only `backup.conf` (gitignored)
needs to know your actual share path and bucket name.

**Add the cron entries** from `config/crontab.example`:

```sh
sudo crontab -e
# paste in the three lines from config/crontab.example, adjusted as needed
```

### 3. Set up notifications (ntfy.sh)

1. Pick a long, random, hard-to-guess topic name — e.g.
   `nas-mateo-x7f2k9d3`. Public ntfy.sh topics aren't secret, just obscure;
   don't use something guessable like `mateo-nas-alerts`.
2. Put that topic name in both `notify.conf` files (NAS and Mac).
3. Subscribe to it: install the ntfy app (iOS/Android) and add the topic,
   or just open `https://ntfy.sh/<your-topic>` in a browser to watch it
   live.
4. Test it:
   ```sh
   /usr/local/etc/mateo-scripts/bin/notify.sh "test message" default
   ```
   You should see it show up within a few seconds.

### 4. Set up the Mac-side cost watcher

```sh
mkdir -p ~/.nas_scripts
cp config/notify.conf.example ~/.nas_scripts/notify.conf
# edit it with the same topic/webhook as the NAS

cp config/backup.conf.example ~/.nas_scripts/backup.conf
# edit it — this script only needs BUCKET_NAME set

# make sure boto3 is available
pip3 install boto3   # if not already installed

# test it manually
python3 mac/check_s3_cost.py
```

Then schedule it daily — e.g. with cron (`crontab -e`):

```
0 9 * * * /usr/bin/python3 /Users/you/Documents/nas_scripts/mac/check_s3_cost.py
```

or a `launchd` plist if you prefer that over cron on macOS.

## Testing a deploy

Don't trust a new cron job until you've seen it actually run unattended.
The cheapest way: drop a small canary file into the source tree before the
scheduled run, then check the next day that it landed in S3 with the right
storage class:

```sh
# on the NAS, before tonight's run (path relative to your SRC_PATH in backup.conf)
echo "canary $(date)" > "$SRC_PATH/.sync-test/canary-$(date +%Y%m%d).txt"

# the next day, from anywhere with the right AWS credentials
aws s3api head-object --bucket YOUR_BUCKET_NAME \
  --key "YOUR_PATH_INSIDE_BUCKET/.sync-test/canary-YYYYMMDD.txt"
# check LastModified and StorageClass in the output
```

## Using the integrity checker

```sh
# First time: build the manifest. On a large archive this can take many
# hours — run it manually, during low-usage hours, and just re-run it if
# it gets interrupted (it skips files already in the manifest).
/usr/local/etc/mateo-scripts/bin/checksum_integrity.sh --build

# After that, verify on a schedule (see crontab.example). This re-hashes
# every file whose size/mtime haven't changed since the last build/verify,
# and alerts if any hash no longer matches — that's silent corruption, not
# a normal edit (a normal edit changes the mtime too).
/usr/local/etc/mateo-scripts/bin/checksum_integrity.sh --verify
```

## Troubleshooting

- **Backup failed, exit code 127**: usually means the `rclone` binary at
  the path in `sync_backup.sh` doesn't exist. Check it wasn't living inside
  an app directory that got uninstalled.
- **No alert arrived**: test `notify.sh`/`check_s3_cost.py` manually first
  — if nothing happens, double check the topic name matches in both
  `notify.conf` files and that you're actually subscribed to it in ntfy.
- **Watchdog fires but the sync log looks fine**: check for the
  `SYNC_RESULT exit_code=...` line at the very end of the log — if it's
  missing, the script was killed before finishing, which is itself the
  thing to investigate (OOM, manual interruption, etc).
