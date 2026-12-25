#!/usr/bin/env bash
#
# Set up, harden and check an Ubuntu Server install as a Docker host.
#
#   sudo bash bootstrap.sh --user <user> --ssh-key <file.pub> --ssh-from <subnet>
#
#   (default)  Check everything, then ask before fixing what is missing
#   --check    Report only. Exits 1 if anything is missing
#   --yes      Fix without asking
#
# Each step is a pair: check_<step> tests the live system, apply_<step> fixes it.
# To add a step, write both functions and add a line to STEPS.
# Problems that need a person to decide are warn_<name> functions, listed in
# WARNINGS. They print a message if something is wrong, and never change anything.
#
# Language SDKs are not installed here. Builds and tests run in containers that
# bring their own.

set -euo pipefail

ADMIN_USER=""
SSH_KEY_FILE=""
SSH_FROM=""
MODE=ask

BASE_PACKAGES=(ca-certificates curl openssh-server ufw unattended-upgrades)
DOCKER_PACKAGES=(docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin)

# Order matters: the SSH key must be in place before password login is disabled.
STEPS=(
  "base_packages|Base packages installed"
  "updates|Package updates applied"
  "auto_updates|Automatic security updates enabled"
  "ssh_key|SSH key installed for the admin user"
  "ssh_config|SSH limited to key login, no root"
  "lxd_group|Admin user not in the lxd group"
  "firewall|Firewall on, SSH allowed from chosen subnet"
  "apparmor|AppArmor enabled"
  "sysctl|Network redirects ignored"
  "journald|System log size capped"
  "clock|Clock sync on, corrects large jumps"
  "crash_memory|No memory reserved for crash dumps"
  "docker_config|Docker log size capped"
  "docker|Docker installed and running"
)

WARNINGS=(reboot clock_offset disk_space open_ports)
DISK_WARN_PERCENT=80

# --- Output ------------------------------------------------------------------

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  RED=$'\e[31m' GREEN=$'\e[32m' YELLOW=$'\e[33m' BOLD=$'\e[1m' RESET=$'\e[0m'
else
  RED="" GREEN="" YELLOW="" BOLD="" RESET=""
fi

log() { printf '\n%s==> %s%s\n' "$BOLD" "$*" "$RESET"; }
warn() { printf '%sWARNING: %s%s\n' "$YELLOW" "$*" "$RESET" >&2; }
die() { printf '%sERROR: %s%s\n' "$RED" "$*" "$RESET" >&2; exit 2; }
status() { printf '  %s%-9s%s  %s\n' "$1" "$2" "$RESET" "$3"; }

# --- Helpers -----------------------------------------------------------------

apt_get() {
  DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a \
    apt-get -o DPkg::Lock::Timeout=300 "$@"
}

packages_installed() {
  local pkg state
  for pkg in "$@"; do
    state="$(dpkg-query -W -f='${db:Status-Status}' "$pkg" 2>/dev/null)" || return 1
    [[ "$state" == installed ]] || return 1
  done
}

# --- Packages and updates ----------------------------------------------------

check_base_packages() { packages_installed "${BASE_PACKAGES[@]}"; }
apply_base_packages() { apt_get -y install "${BASE_PACKAGES[@]}"; }

check_updates() {
  local plan
  plan="$(LC_ALL=C apt-get -s upgrade 2>/dev/null)" || return 1
  ! grep -q '^Inst ' <<<"$plan"
}
apply_updates() { apt_get -y upgrade; }

check_auto_updates() {
  local conf
  conf="$(apt-config dump)" || return 1
  grep -qxF 'APT::Periodic::Update-Package-Lists "1";' <<<"$conf" &&
    grep -qxF 'APT::Periodic::Unattended-Upgrade "1";' <<<"$conf"
}
apply_auto_updates() {
  cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
}

# --- SSH ---------------------------------------------------------------------

check_ssh_key() { grep -qsF -- "$KEY_ID" "$USER_HOME/.ssh/authorized_keys"; }
apply_ssh_key() {
  local group keys="$USER_HOME/.ssh/authorized_keys"
  group="$(id -gn "$ADMIN_USER")"
  install -d -m 700 -o "$ADMIN_USER" -g "$group" "$USER_HOME/.ssh"
  printf '%s\n' "$KEY" >> "$keys"
  chown "$ADMIN_USER:$group" "$keys"
  chmod 600 "$keys"
}

SSHD_SETTINGS=(
  "PermitRootLogin no"
  "PasswordAuthentication no"
  "KbdInteractiveAuthentication no"
  "PubkeyAuthentication yes"
  "MaxAuthTries 4"
  "X11Forwarding no"
)

# Asks sshd for the settings it really uses, not just what our file says.
check_ssh_config() {
  local effective setting
  mkdir -p /run/sshd  # sshd -T needs this, and it may not exist when SSH is idle
  effective="$(sshd -T 2>/dev/null)" || return 1
  for setting in "${SSHD_SETTINGS[@]}" "AllowUsers $ADMIN_USER"; do
    grep -qixF -- "$setting" <<<"$effective" || return 1
  done
}
apply_ssh_config() {
  # sshd uses the FIRST value it reads, so 00- wins over 50-cloud-init.conf.
  local conf=/etc/ssh/sshd_config.d/00-homelab.conf
  check_ssh_key || die "No SSH key installed. Refusing to disable password login"
  printf '%s\n' "${SSHD_SETTINGS[@]}" "AllowUsers $ADMIN_USER" > "$conf"
  mkdir -p /run/sshd
  if ! sshd -t; then
    rm -f "$conf"
    die "Invalid SSH config. Removed $conf"
  fi
  systemctl try-reload-or-restart ssh
}

# --- Access and firewall -----------------------------------------------------

# Membership can amount to root access, and LXD isn't used here.
check_lxd_group() {
  local groups
  groups="$(id -nG "$ADMIN_USER")" || return 1
  ! grep -qw lxd <<<"$groups"
}
apply_lxd_group() { gpasswd -d "$ADMIN_USER" lxd; }

# Docker's published ports bypass ufw. Control those with the ports: setting in
# Compose, e.g. "<server-ip>:8080:8080", or don't publish them at all.
check_firewall() {
  local rules
  rules="$(LC_ALL=C ufw status verbose 2>/dev/null)" || return 1
  grep -qx 'Status: active' <<<"$rules" &&
    grep -q '^Default: deny (incoming), allow (outgoing)' <<<"$rules" &&
    awk -v from="${SSH_FROM%/32}" \
      '$1 == "22/tcp" && $2 == "ALLOW" && $3 == "IN" && $4 == from { found = 1 }
       END { exit !found }' <<<"$rules"
}
apply_firewall() {
  ufw default deny incoming
  ufw default allow outgoing
  ufw allow from "$SSH_FROM" to any port 22 proto tcp comment 'SSH'
  ufw --force enable
}

check_apparmor() {
  [[ "$(cat /sys/module/apparmor/parameters/enabled 2>/dev/null)" == Y ]] &&
    systemctl is-active -q apparmor
}
apply_apparmor() { systemctl enable --now apparmor; }

# --- Kernel and logs ---------------------------------------------------------

# IP forwarding is deliberately left alone, because Docker needs it.
SYSCTL_SETTINGS=(
  net.ipv4.conf.all.accept_redirects
  net.ipv4.conf.default.accept_redirects
  net.ipv4.conf.all.send_redirects
  net.ipv4.conf.default.send_redirects
  net.ipv6.conf.all.accept_redirects
  net.ipv6.conf.default.accept_redirects
)
check_sysctl() {
  local name
  for name in "${SYSCTL_SETTINGS[@]}"; do
    [[ "$(sysctl -n "$name" 2>/dev/null)" == 0 ]] || return 1
  done
}
apply_sysctl() {
  printf '%s = 0\n' "${SYSCTL_SETTINGS[@]}" > /etc/sysctl.d/90-homelab.conf
  sysctl -q -p /etc/sysctl.d/90-homelab.conf
}

check_journald() { grep -qsx 'SystemMaxUse=200M' /etc/systemd/journald.conf.d/90-homelab.conf; }
apply_journald() {
  install -d /etc/systemd/journald.conf.d
  printf '[Journal]\nSystemMaxUse=200M\n' > /etc/systemd/journald.conf.d/90-homelab.conf
  systemctl restart systemd-journald
}

# By default chrony only makes large corrections just after it starts. A VM that
# was paused wakes up with the wrong time, so allow them at any time.
CHRONY_CONF=/etc/chrony/conf.d/90-homelab.conf
check_clock() {
  [[ "$(timedatectl show -p NTP --value 2>/dev/null)" == yes ]] || return 1
  [[ ! -d "${CHRONY_CONF%/*}" ]] || grep -qsx 'makestep 1 -1' "$CHRONY_CONF"
}
apply_clock() {
  if [[ -d "${CHRONY_CONF%/*}" ]]; then
    echo 'makestep 1 -1' > "$CHRONY_CONF"
    systemctl restart chrony
  fi
  timedatectl set-ntp true
}

# kdump reserves RAM at boot to save a report if the kernel crashes. That is a
# lot to give up on a small server. The memory is freed at the next reboot.
check_crash_memory() {
  ! packages_installed kdump-tools && ! grep -qs 'crashkernel=' /boot/grub/grub.cfg
}
apply_crash_memory() {
  apt_get -y purge kdump-tools
  update-grub
}

# --- Docker ------------------------------------------------------------------

# Runs before the install, so Docker starts with it. "local" rotates logs.
check_docker_config() { grep -qsE '"log-driver": *"local"' /etc/docker/daemon.json; }
apply_docker_config() {
  if [[ -e /etc/docker/daemon.json ]]; then
    warn "/etc/docker/daemon.json has other settings. Add \"log-driver\": \"local\" by hand"
    return 0
  fi
  install -d /etc/docker
  cat > /etc/docker/daemon.json <<'EOF'
{
  "log-driver": "local",
  "log-opts": { "max-size": "10m", "max-file": "3" }
}
EOF
  if systemctl is-active -q docker; then systemctl restart docker; fi
}

check_docker() {
  packages_installed "${DOCKER_PACKAGES[@]}" &&
    systemctl is-enabled -q docker && systemctl is-active -q docker
}
apply_docker() {
  install -d -m 755 /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  cat > /etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: $(. /etc/os-release && echo "$VERSION_CODENAME")
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF
  apt_get update
  apt_get -y install "${DOCKER_PACKAGES[@]}"
  systemctl enable --now docker
}

# --- Warnings ----------------------------------------------------------------

warn_reboot() {
  if [[ -f /var/run/reboot-required ]]; then
    echo "Reboot needed to finish updates"
  elif check_crash_memory && [[ "$(cat /sys/kernel/kexec_crash_size 2>/dev/null || echo 0)" != 0 ]]; then
    echo "Reboot needed to free the crash dump memory"
  fi
}

warn_clock_offset() {
  if [[ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" != yes ]]; then
    echo "Clock is not synchronised yet"
  elif command -v chronyc >/dev/null; then
    { LC_ALL=C chronyc tracking 2>/dev/null || true; } |
      awk '/^System time/ && $4 > 1 { printf "Clock is %.0f seconds out\n", $4 }'
  fi
}

warn_disk_space() {
  df --output=pcent / | awk -v max="$DISK_WARN_PERCENT" \
    'NR == 2 && $1 + 0 >= max { print "Disk is " $1 " full" }'
}

# Lists ports open on every address, apart from SSH. Services should listen on
# one chosen address, which matters most for Docker because it bypasses ufw.
warn_open_ports() {
  ss -Htulnp | awk '
    {
      port = $5; sub(/.*:/, "", port)
      addr = $5; sub(/:[^:]*$/, "", addr)
      if (addr != "0.0.0.0" && addr != "[::]" && addr != "*") next
      if ($1 == "tcp" && port == 22) next
      name = "unknown"
      if (match($0, /\(\("[^"]+"/)) name = substr($0, RSTART + 3, RLENGTH - 4)
      key = $1 "/" port
      if (!seen[key]++) print "Port " key " (" name ") is open on all addresses"
    }'
}

# --- Main --------------------------------------------------------------------

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --check) MODE=check; shift; continue ;;
      --yes)   MODE=yes; shift; continue ;;
    esac
    [[ $# -ge 2 ]] || die "Unknown option or missing value: $1"
    case "$1" in
      --user)     ADMIN_USER="$2" ;;
      --ssh-key)  SSH_KEY_FILE="$2" ;;
      --ssh-from) SSH_FROM="$2" ;;
      *) die "Unknown option: $1" ;;
    esac
    shift 2
  done
}

validate() {
  [[ -n "$ADMIN_USER" && "$ADMIN_USER" != root ]] || die "--user must be a non-root user"
  [[ "$SSH_FROM" == */* ]] &&
    python3 -c 'import ipaddress, sys; ipaddress.IPv4Network(sys.argv[1])' "$SSH_FROM" 2>/dev/null ||
    die "--ssh-from must be an IPv4 subnet, such as 192.168.1.0/24"
  [[ $EUID -eq 0 ]] || die "Run with sudo"
  grep -qx 'ID=ubuntu' /etc/os-release || die "This script only supports Ubuntu"
  id "$ADMIN_USER" >/dev/null 2>&1 || die "User $ADMIN_USER does not exist"
  [[ -f "$SSH_KEY_FILE" ]] || die "--ssh-key must point to a public key file"
  if grep -q 'PRIVATE KEY' "$SSH_KEY_FILE"; then die "That is a PRIVATE key. Use the .pub file"; fi
  ssh-keygen -l -f "$SSH_KEY_FILE" >/dev/null || die "Not a valid SSH public key"
}

# Prints the report and fills MISSING with the steps that failed.
MISSING=()
run_checks() {
  local step name message
  MISSING=()
  log "$1 on $(hostname)"
  for step in "${STEPS[@]}"; do
    name="${step%%|*}"
    if "check_$name"; then
      status "$GREEN" "[OK]" "${step#*|}"
    else
      status "$RED" "[MISSING]" "${step#*|}"
      MISSING+=("$name")
    fi
  done
  for name in "${WARNINGS[@]}"; do
    while IFS= read -r message; do
      status "$YELLOW" "[WARN]" "$message"
    done < <("warn_$name")
  done
  printf '\n  %d of %d OK\n' "$((${#STEPS[@]} - ${#MISSING[@]}))" "${#STEPS[@]}"
}

main() {
  local answer name
  parse_args "$@"
  validate
  USER_HOME="$(getent passwd "$ADMIN_USER" | cut -d: -f6)"
  KEY="$(head -n 1 "$SSH_KEY_FILE" | tr -d '\r')"
  KEY_ID="$(awk '{ print $1, $2 }' <<<"$KEY")"  # Ignores the comment at the end

  if [[ "$MODE" != check ]]; then
    log "Refreshing package lists"
    apt_get -qq update
  fi

  run_checks "Checking setup"
  [[ ${#MISSING[@]} -gt 0 ]] || exit 0
  [[ "$MODE" != check ]] || exit 1

  if [[ "$MODE" == ask ]]; then
    [[ -t 0 ]] || die "No terminal to ask on. Use --yes to fix or --check to report"
    read -r -p "  Fix ${#MISSING[@]} missing item(s)? [y/N] " answer
    [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]] || { echo "  Nothing changed."; exit 1; }
  fi

  # Not called inside an "if", because that would make bash ignore failures.
  for name in "${MISSING[@]}"; do
    log "Fixing: $name"
    "apply_$name"
  done

  run_checks "Checking again"
  echo "  Keep this session open and test key login from a second terminal."
  [[ ${#MISSING[@]} -eq 0 ]] || exit 1
}

main "$@"
