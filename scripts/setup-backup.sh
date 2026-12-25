#!/usr/bin/env bash
#
# Schedules a nightly, tested backup of an app's PostgreSQL database.
#
#   sudo bash setup-backup.sh --app <app> --db-user <user> --db-name <name> --reader <user>
#
# The app must be a Compose project in /opt/<app>. --reader is the login that
# may copy backups off this server. Run it again to change the settings.

set -euo pipefail

APP=""
DB_USER=""
DB_NAME=""
READER=""
SERVICE=db
TIME=03:00
KEEP_DAYS=14

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  [[ $# -ge 2 ]] || die "Missing value for $1"
  case "$1" in
    --app)       APP="$2" ;;
    --db-user)   DB_USER="$2" ;;
    --db-name)   DB_NAME="$2" ;;
    --reader)    READER="$2" ;;
    --service)   SERVICE="$2" ;;
    --time)      TIME="$2" ;;
    --keep-days) KEEP_DAYS="$2" ;;
    *) die "Unknown option: $1" ;;
  esac
  shift 2
done

# These end up in a systemd unit, so only allow plain names.
name='^[A-Za-z_][A-Za-z0-9_-]*$'
[[ "$APP" =~ ^[a-z][a-z0-9-]*$ ]] || die "--app must be the folder name in /opt"
[[ "$DB_USER" =~ $name && "$DB_NAME" =~ $name && "$SERVICE" =~ $name ]] ||
  die "--db-user, --db-name and --service must be plain names"
[[ "$TIME" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || die "--time must look like 03:00"
[[ "$KEEP_DAYS" =~ ^[1-9][0-9]*$ ]] || die "--keep-days must be a whole number above 0"
[[ $EUID -eq 0 ]] || die "Run with sudo"
id "$READER" >/dev/null 2>&1 || die "--reader must be an existing user"
[[ -f "/opt/$APP/compose.yaml" ]] || die "/opt/$APP/compose.yaml does not exist"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
unit="backup-postgres-$APP"

log "Installing the backup command and folder"
install -m 755 -o root -g root "$here/backup-postgres.sh" /usr/local/sbin/backup-postgres
install -d -m 755 -o root -g root /var/backups/postgres
# The reader can copy backups, but not change or delete them.
install -d -m 750 -o root -g "$(id -gn "$READER")" "/var/backups/postgres/$APP"

log "Scheduling $unit for $TIME every night"
cat > "/etc/systemd/system/$unit.service" <<EOF
[Unit]
Description=Back up the $APP database
Requires=docker.service
After=docker.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/backup-postgres --app $APP --db-user $DB_USER --db-name $DB_NAME --service $SERVICE --keep-days $KEEP_DAYS
Nice=10
TimeoutStartSec=30min
EOF
cat > "/etc/systemd/system/$unit.timer" <<EOF
[Unit]
Description=Back up the $APP database every night

[Timer]
OnCalendar=*-*-* $TIME:00
# Runs at the next chance if the server was off at the time.
Persistent=true

[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
systemctl enable "$unit.timer"
systemctl restart "$unit.timer"

log "Running the first backup"
systemctl start "$unit.service" || { journalctl -u "$unit" -n 30 --no-pager; die "The backup failed"; }
journalctl -u "$unit" -n 6 --no-pager -o cat
systemctl list-timers "$unit.timer" --no-pager
