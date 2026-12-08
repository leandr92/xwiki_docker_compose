#!/bin/sh

set -e

# Clock time, not an interval. Europe/Moscow has no daylight-saving time.
# 02:00 keeps the archive (about 3 hours) inside the night.
# BACKUP_INIT_SLEEP and BACKUP_INTERVAL are ignored: a container restart
# waits for the next clock time and does not start a backup immediately.
BACKUP_AT="${BACKUP_AT:-02:00}"
BACKUP_TZ="${BACKUP_TZ:-Europe/Moscow}"

XWIKI_BACKUPS_PATH="${XWIKI_BACKUPS_PATH:-/srv/xwiki/backups}"
DATA_PATH="${DATA_PATH:-/usr/local/xwiki}"
XWIKI_BACKUP_NAME="${XWIKI_BACKUP_NAME:-xwiki-backup}"
BACKUP_PRUNE_DAYS="${BACKUP_PRUNE_DAYS:-7}"

# Fixed member names inside each bundle archive.
BACKUP_POSTGRES_MEMBER="postgres.sql.gz"
BACKUP_DATA_MEMBER="application-data.tar.gz"

sleep_until_backup_time() {
  wait_seconds="$(
    TZ="${BACKUP_TZ}" python3 - "${BACKUP_AT}" << 'PY'
import os, sys
from datetime import datetime, timedelta
from zoneinfo import ZoneInfo
hour, minute = (int(part) for part in sys.argv[1].split(":", 1))
tz = ZoneInfo(os.environ["TZ"])
now = datetime.now(tz)
target = now.replace(hour=hour, minute=minute, second=0, microsecond=0)
if target <= now:
    target += timedelta(days=1)
print(int((target - now).total_seconds()))
PY
  )"
  echo "xwiki-backup-runner: next backup at ${BACKUP_AT} ${BACKUP_TZ}, sleeping ${wait_seconds}s"
  sleep "${wait_seconds}"
}

echo "xwiki-backup-runner: schedule is ${BACKUP_AT} ${BACKUP_TZ}"
sleep_until_backup_time

mkdir -p "${XWIKI_BACKUPS_PATH}"

while true; do
  # Filename clock is the container clock (UTC). The run itself starts at BACKUP_AT in BACKUP_TZ.
  TIMESTAMP="$(date '+%Y-%m-%d_%H-%M')"
  BUNDLE_FILE="${XWIKI_BACKUPS_PATH}/${XWIKI_BACKUP_NAME}-${TIMESTAMP}.tar.gz"
  WORKDIR="$(mktemp -d)"

  echo "xwiki-backup-runner: starting backup cycle at ${TIMESTAMP}"

  cleanup_workdir() {
    rm -rf "${WORKDIR}"
  }
  trap cleanup_workdir EXIT

  echo "xwiki-backup-runner: dumping PostgreSQL to ${WORKDIR}/${BACKUP_POSTGRES_MEMBER}"
  if ! pg_dump -h postgres -p 5432 -d "${XWIKI_DB_NAME}" -U "${XWIKI_DB_USER}" | gzip > "${WORKDIR}/${BACKUP_POSTGRES_MEMBER}"; then
    echo "xwiki-backup-runner: PostgreSQL backup failed, skipping cycle" >&2
    cleanup_workdir
    trap - EXIT
    sleep_until_backup_time
    continue
  fi

  echo "xwiki-backup-runner: archiving application data to ${WORKDIR}/${BACKUP_DATA_MEMBER}"
  # GNU tar exits 1 when a file changes while it is read (Solr index, attachments).
  # Any non-zero status discards this cycle: the workdir is removed and no bundle is uploaded.
  if ! tar -zcpf "${WORKDIR}/${BACKUP_DATA_MEMBER}" "${DATA_PATH}"; then
    echo "xwiki-backup-runner: application data backup failed, skipping cycle" >&2
    cleanup_workdir
    trap - EXIT
    sleep_until_backup_time
    continue
  fi

  echo "xwiki-backup-runner: creating bundle ${BUNDLE_FILE}"
  if ! tar -zcf "${BUNDLE_FILE}" -C "${WORKDIR}" "${BACKUP_POSTGRES_MEMBER}" "${BACKUP_DATA_MEMBER}"; then
    echo "xwiki-backup-runner: failed to create bundle archive" >&2
    cleanup_workdir
    trap - EXIT
    sleep_until_backup_time
    continue
  fi

  cleanup_workdir
  trap - EXIT

  if [ -n "${S3_BUCKET_NAME:-}" ]; then
    echo "xwiki-backup-runner: uploading bundle to S3"
    if ! python3 /scripts/xwiki_backup_to_s3.py upload --backups-dir "${XWIKI_BACKUPS_PATH}"; then
      echo "xwiki-backup-runner: S3 upload failed" >&2
    fi
  else
    echo "xwiki-backup-runner: S3_BUCKET_NAME not set, skipping S3 upload"
  fi

  echo "xwiki-backup-runner: pruning old local bundles"
  find "${XWIKI_BACKUPS_PATH}" -type f -name "${XWIKI_BACKUP_NAME}-*.tar.gz" -mtime +"${BACKUP_PRUNE_DAYS}" -delete || true

  sleep_until_backup_time
done
