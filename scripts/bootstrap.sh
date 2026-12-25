#!/usr/bin/env bash
#
# Set up and harden a fresh Ubuntu Server install as a Docker host.
# Safe to run again: each step sets a desired state instead of appending.
#
#   sudo bash bootstrap.sh --user <user> --ssh-key <file.pub> --ssh-from <subnet>
#
# Language SDKs are not installed here. Builds and tests run in containers that
# bring their own.

set -euo pipefail

ADMIN_USER=""
SSH_KEY_FILE=""
SSH_FROM=""

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  [[ $# -ge 2 ]] || die "Missing value for $1"
  case "$1" in
    --user)     ADMIN_USER="$2" ;;
    --ssh-key)  SSH_KEY_FILE="$2" ;;
    --ssh-from) SSH_FROM="$2" ;;
    *) die "Unknown option: $1" ;;
  esac
  shift 2
done

# --- Checks: fail before changing anything -----------------------------------

[[ -n "$ADMIN_USER" && "$ADMIN_USER" != root ]] || die "--user must be a non-root user"
[[ "$SSH_FROM" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]] ||
  die "--ssh-from must be an IPv4 subnet, such as 192.168.1.0/24"
[[ $EUID -eq 0 ]] || die "Run with sudo"
id "$ADMIN_USER" >/dev/null 2>&1 || die "User $ADMIN_USER does not exist"
[[ -f "$SSH_KEY_FILE" ]] || die "--ssh-key must point to a public key file"
grep -q 'PRIVATE KEY' "$SSH_KEY_FILE" && die "That is a PRIVATE key. Use the .pub file"
ssh-keygen -l -f "$SSH_KEY_FILE" >/dev/null || die "Not a valid SSH public key"

. /etc/os-release
[[ "$ID" == ubuntu ]] || die "This script only supports Ubuntu"

export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
apt_get() { apt-get -o DPkg::Lock::Timeout=300 "$@"; }

# --- Updates -----------------------------------------------------------------

log "Installing updates and base packages"
apt_get update
apt_get -y upgrade
apt_get -y install ca-certificates curl openssh-server ufw unattended-upgrades

log "Enabling automatic security updates"
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF

# --- SSH: keys only, no root -------------------------------------------------

log "Installing SSH key for $ADMIN_USER"
USER_HOME="$(getent passwd "$ADMIN_USER" | cut -d: -f6)"
USER_GROUP="$(id -gn "$ADMIN_USER")"
AUTH_KEYS="$USER_HOME/.ssh/authorized_keys"
install -d -m 700 -o "$ADMIN_USER" -g "$USER_GROUP" "$USER_HOME/.ssh"
touch "$AUTH_KEYS"
KEY="$(tr -d '\r' < "$SSH_KEY_FILE")"
grep -qxF -- "$KEY" "$AUTH_KEYS" || printf '%s\n' "$KEY" >> "$AUTH_KEYS"
chown "$ADMIN_USER:$USER_GROUP" "$AUTH_KEYS"
chmod 600 "$AUTH_KEYS"

log "Hardening SSH"
# sshd uses the FIRST value it reads, so 00- wins over Ubuntu's 50-cloud-init.conf.
SSHD_CONF=/etc/ssh/sshd_config.d/00-homelab.conf
cat > "$SSHD_CONF" <<EOF
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
AllowUsers $ADMIN_USER
MaxAuthTries 4
X11Forwarding no
EOF
mkdir -p /run/sshd
if ! sshd -t; then
  rm -f "$SSHD_CONF"
  die "Invalid SSH config. Removed it, and SSH is unchanged"
fi
EFFECTIVE="$(sshd -T)"
grep -qx 'passwordauthentication no' <<<"$EFFECTIVE" || die "Password login is still enabled"
grep -qx 'permitrootlogin no' <<<"$EFFECTIVE" || die "Root login is still enabled"
systemctl try-reload-or-restart ssh

log "Removing $ADMIN_USER from the lxd group"
# Membership can amount to root access, and LXD isn't used here.
if id -nG "$ADMIN_USER" | grep -qw lxd; then
  gpasswd -d "$ADMIN_USER" lxd
fi

# --- Firewall ----------------------------------------------------------------

log "Configuring firewall"
# Docker's published ports bypass ufw. Control those with the ports: setting in
# Compose, e.g. "<server-ip>:8080:8080", or don't publish them at all.
ufw default deny incoming
ufw default allow outgoing
ufw allow from "$SSH_FROM" to any port 22 proto tcp comment 'SSH'
ufw --force enable

# --- Kernel and logs ---------------------------------------------------------

log "Applying kernel network settings and log limits"
# IP forwarding is deliberately left alone, because Docker needs it.
cat > /etc/sysctl.d/90-homelab.conf <<'EOF'
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
EOF
sysctl -q -p /etc/sysctl.d/90-homelab.conf

install -d /etc/systemd/journald.conf.d
cat > /etc/systemd/journald.conf.d/90-homelab.conf <<'EOF'
[Journal]
SystemMaxUse=200M
EOF
systemctl restart systemd-journald

# --- Docker ------------------------------------------------------------------

log "Installing Docker from Docker's apt repository"
install -d -m 755 /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc
cat > /etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: $VERSION_CODENAME
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF

# Written before the install, so Docker starts with it. "local" rotates logs.
install -d /etc/docker
if [[ ! -e /etc/docker/daemon.json ]]; then
  cat > /etc/docker/daemon.json <<'EOF'
{
  "log-driver": "local",
  "log-opts": { "max-size": "10m", "max-file": "3" }
}
EOF
fi

apt_get update
apt_get -y install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
systemctl enable --now docker

# --- Summary -----------------------------------------------------------------

log "Done: $(hostname) is set up"
docker --version
docker compose version
ufw status
[[ -f /var/run/reboot-required ]] && echo "Reboot needed: sudo reboot"
echo "Keep this session open and test key login from a second terminal."
