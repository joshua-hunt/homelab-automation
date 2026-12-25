#!/usr/bin/env bash
#
# Prepares a server so GitHub Actions can deploy one app to it.
#
#   sudo bash setup-runner.sh --repo <owner>/<app> --env-file <path>
#
# Creates, named after the repo:
#   /opt/<app>                     Clone of the repo, plus its .env file
#   /usr/local/sbin/deploy-<app>   The repo's deploy script, owned by root
#   /opt/runner-<app>              GitHub runner, with its own user of that name
#
# The runner's user has no password, SSH access or docker group. The only thing
# it can use sudo for is deploy-<app>.
#
# Run it again to install a newer version of the deploy script. It asks for a
# runner token the first time only.

set -euo pipefail

REPO=""
ENV_FILE=""
DEPLOY_SCRIPT=scripts/deploy.sh
RUNNER_VERSION=2.339.1  # Only for the first install. The runner updates itself.
RUNNER_SHA256=54f810059f43463d2caf9d57fec2fc04fab8f57fd207c6d77be57ff7f07ba11f

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  [[ $# -ge 2 ]] || die "Missing value for $1"
  case "$1" in
    --repo)          REPO="$2" ;;
    --env-file)      ENV_FILE="$2" ;;
    --deploy-script) DEPLOY_SCRIPT="$2" ;;
    *) die "Unknown option: $1" ;;
  esac
  shift 2
done

# --- Checks: fail before changing anything -----------------------------------

# The name is used for a Linux user and a sudo rule, which limit what it can be.
[[ "$REPO" =~ ^[A-Za-z0-9-]+/[a-z][a-z0-9-]{0,24}$ ]] ||
  die "--repo must be <owner>/<app>, with <app> in lowercase and up to 25 characters"
APP="${REPO#*/}"
APP_DIR="/opt/$APP"
RUNNER="runner-$APP"
RUNNER_DIR="/opt/$RUNNER"
DEPLOY_COMMAND="/usr/local/sbin/deploy-$APP"

[[ $EUID -eq 0 ]] || die "Run with sudo"
[[ "$(uname -m)" == x86_64 ]] || die "This script only supports x86_64"
for command in docker git curl; do
  command -v "$command" >/dev/null || die "$command is not installed"
done
[[ -f "$APP_DIR/.env" || -f "$ENV_FILE" ]] || die "--env-file must point to the app's .env file"

# --- App ---------------------------------------------------------------------

log "Setting up $APP_DIR"
[[ -d "$APP_DIR/.git" ]] || git clone --quiet "https://github.com/$REPO.git" "$APP_DIR"
if [[ ! -f "$APP_DIR/.env" ]]; then
  install -m 600 -o root -g root "$ENV_FILE" "$APP_DIR/.env"
fi

log "Installing $DEPLOY_COMMAND"
# Takes the latest version from main, without changing which commit is checked
# out, because that records what is deployed.
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
git -C "$APP_DIR" fetch --quiet origin main
git -C "$APP_DIR" show "origin/main:$DEPLOY_SCRIPT" > "$work/deploy" ||
  die "$REPO has no $DEPLOY_SCRIPT on its main branch"
install -m 755 -o root -g root "$work/deploy" "$DEPLOY_COMMAND"

# --- Runner ------------------------------------------------------------------

log "Creating the $RUNNER user"
id "$RUNNER" >/dev/null 2>&1 ||
  useradd --system --home-dir "$RUNNER_DIR" --shell /usr/sbin/nologin "$RUNNER"
install -d -m 750 -o "$RUNNER" -g "$RUNNER" "$RUNNER_DIR"

echo "$RUNNER ALL=(root) NOPASSWD: $DEPLOY_COMMAND" > "$work/sudoers"
visudo -cqf "$work/sudoers" || die "Invalid sudo rule"
install -m 440 -o root -g root "$work/sudoers" "/etc/sudoers.d/deploy-$APP"

if [[ -f "$RUNNER_DIR/.runner" ]]; then
  log "Runner is already registered"
else
  log "Installing the GitHub runner"
  read -rsp "Runner registration token: " token
  echo
  [[ -n "$token" ]] || die "No token given"
  cd "$RUNNER_DIR"
  sudo -u "$RUNNER" curl -fsSL -o runner.tar.gz \
    "https://github.com/actions/runner/releases/download/v$RUNNER_VERSION/actions-runner-linux-x64-$RUNNER_VERSION.tar.gz"
  echo "$RUNNER_SHA256  runner.tar.gz" | sha256sum -c -
  sudo -u "$RUNNER" tar xzf runner.tar.gz
  rm runner.tar.gz
  sudo -u "$RUNNER" ./config.sh --unattended --url "https://github.com/$REPO" \
    --token "$token" --name "$(hostname)" --labels deploy
  ./svc.sh install "$RUNNER"
  ./svc.sh start
fi

log "Done. The runner should show as Idle in the repo's Settings > Actions > Runners"
