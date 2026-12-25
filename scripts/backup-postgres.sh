#!/usr/bin/env bash
#
# Backs up one PostgreSQL database that runs in Docker Compose.
#
#   sudo backup-postgres --app <app> --db-user <user> --db-name <name>
#
# Dumps the database, restores the dump into a throwaway container to prove it
# works, and only then keeps it. setup-backup.sh runs this every night.

set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 027

APP=""
DB_USER=""
DB_NAME=""
SERVICE=db
KEEP_DAYS=14

log() { printf '==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  [[ $# -ge 2 ]] || die "Missing value for $1"
  case "$1" in
    --app)       APP="$2" ;;
    --db-user)   DB_USER="$2" ;;
    --db-name)   DB_NAME="$2" ;;
    --service)   SERVICE="$2" ;;
    --keep-days) KEEP_DAYS="$2" ;;
    *) die "Unknown option: $1" ;;
  esac
  shift 2
done

[[ $EUID -eq 0 ]] || die "Run with sudo"
[[ "$APP" =~ ^[a-z][a-z0-9-]*$ ]] || die "--app must be the folder name in /opt"
[[ -n "$DB_USER" && -n "$DB_NAME" ]] || die "--db-user and --db-name are required"
[[ "$KEEP_DAYS" =~ ^[1-9][0-9]*$ ]] || die "--keep-days must be a whole number above 0"

BACKUP_DIR="/var/backups/postgres/$APP"
[[ -d "$BACKUP_DIR" ]] || die "$BACKUP_DIR is missing. Run setup-backup.sh first"
cd "/opt/$APP"

work="$(mktemp -d "$BACKUP_DIR/.work.XXXXXX")"
test_container=""
cleanup() {
  if [[ -n "$test_container" ]]; then docker rm -fv "$test_container" >/dev/null 2>&1 || true; fi
  rm -rf "$work"
}
trap cleanup EXIT

log "Dumping $DB_NAME"
docker compose exec -T "$SERVICE" pg_dump -U "$DB_USER" -d "$DB_NAME" -Fc > "$work/dump"
[[ -s "$work/dump" ]] || die "The dump is empty"

log "Testing the dump by restoring it into a throwaway container"
image="$(docker inspect --format '{{.Config.Image}}' "$(docker compose ps -q "$SERVICE")")"
# No network, so the copy of your data can't be reached while it exists.
test_container="$(docker run -d --network none --memory 512m \
  -e POSTGRES_HOST_AUTH_METHOD=trust -e POSTGRES_USER="$DB_USER" -e POSTGRES_DB="$DB_NAME" "$image")"
# -h 127.0.0.1 skips the temporary server that runs during first start.
for _ in $(seq 1 60); do
  if docker exec "$test_container" pg_isready -q -h 127.0.0.1 -U "$DB_USER" -d "$DB_NAME"; then break; fi
  sleep 2
done
docker exec -i "$test_container" pg_restore -h 127.0.0.1 -U "$DB_USER" -d "$DB_NAME" \
  --no-owner --exit-on-error < "$work/dump"
tables="$(docker exec "$test_container" psql -h 127.0.0.1 -U "$DB_USER" -d "$DB_NAME" -Atc \
  "SELECT count(*) FROM information_schema.tables WHERE table_type = 'BASE TABLE'
   AND table_schema NOT IN ('pg_catalog', 'information_schema')")"
[[ "$tables" -gt 0 ]] || die "The restored database has no tables"

# Moved into place last, so a file with this name is always complete and tested.
file="$BACKUP_DIR/$APP-$(date -u +%Y%m%dT%H%M%SZ).dump"
chgrp --reference="$BACKUP_DIR" "$work/dump"
chmod 640 "$work/dump"
mv "$work/dump" "$file"

# Only reached after a good backup, so failures never delete the old ones.
find "$BACKUP_DIR" -maxdepth 1 -name "$APP-*.dump" -mtime "+$KEEP_DAYS" -delete

log "Saved $file ($(du -h "$file" | cut -f1), $tables table(s) restored)"
