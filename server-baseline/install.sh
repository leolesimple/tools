#!/bin/bash
# SPDX-FileCopyrightText: 2026 Léo Lesimple
# SPDX-License-Identifier: AGPL-3.0-only
#
# server-baseline : socle de sécurité pour un serveur Debian ou Ubuntu
#   sudo bash install.sh [--user NOM] [--port PORT] [--allow PORT/PROTO]... [--skip-crowdsec] [--yes]
# Fonctionne aussi avec : curl -fsSL https://raw.githubusercontent.com/leolesimple/tools/main/server-baseline/install.sh | sudo bash
#
# L'accès SSH est modifié en dernier. Sans confirmation depuis une nouvelle connexion,
# un timer systemd remet l'ancienne configuration (SSH et UFW).
set -euo pipefail
export LC_ALL=C.UTF-8
umask 022

HELPER=/usr/local/sbin/server-baseline
STATE=/var/lib/server-baseline
SSHD_DROPIN=/etc/ssh/sshd_config.d/00-server-baseline.conf
LOG=/var/log/server-baseline.log
DELAY_MIN=10

ADMIN=""
PORT=""
ALLOW=()
SKIP_CROWDSEC=0
YES=0

info() { echo "[INFO] $*"; }
ok() { echo "[OK] $*"; }
warn() { echo "[WARN] $*" >&2; }
die() { echo "[ERROR] $*" >&2; exit 1; }

usage() {
  cat <<'USAGE'
Usage: install.sh [options]
  --user NAME         Admin account allowed to log in over SSH (default: the sudo user)
  --port PORT         SSH port (default: current port)
  --allow PORT/PROTO  Extra port to open in UFW, repeatable (example: --allow 443/tcp)
  --skip-crowdsec     Do not install CrowdSec
  --yes               Do not ask for confirmation before applying
USAGE
}

run() { "$@" >>"$LOG" 2>&1 </dev/null; }

apt_install() {
  run env DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 \
    apt-get install -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@" ||
    die "Package installation failed: $* (see $LOG)"
}

installed() { [ "$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null)" = installed ]; }

ask() { # ask QUESTION : réponse lue sur le terminal, même avec curl | bash
  local reply
  { : </dev/tty; } 2>/dev/null || die "No terminal available. Use --user, --port and --yes."
  read -rp "$1" reply </dev/tty
  printf '%s' "$reply"
}

sshd_effective() { # configuration réellement appliquée à un compte, blocs Match compris
  install -d -m 755 /run/sshd
  /usr/sbin/sshd -T -C "user=$1,host=client.example,addr=203.0.113.10,laddr=203.0.113.1,lport=${2:-22}" 2>>"$LOG"
}

# ---------------------------------------------------------------- vérifications

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --user) [ $# -ge 2 ] || die "--user requires a value."; ADMIN=$2; shift 2 ;;
      --port) [ $# -ge 2 ] || die "--port requires a value."; PORT=$2; shift 2 ;;
      --allow)
        [ $# -ge 2 ] || die "--allow requires a value."
        [[ "$2" =~ ^[0-9]{1,5}(:[0-9]{1,5})?/(tcp|udp)$ ]] || die "Invalid --allow value: $2 (expected: 443/tcp)."
        ALLOW+=("$2"); shift 2 ;;
      --skip-crowdsec) SKIP_CROWDSEC=1; shift ;;
      --yes) YES=1; shift ;;
      -h|--help) usage; exit 0 ;;
      *) usage >&2; die "Unknown option: $1" ;;
    esac
  done
}

check_system() {
  [ "$(id -u)" -eq 0 ] || die "This script must be run as root (sudo)."
  [ -d /run/systemd/system ] || die "systemd is required."
  # shellcheck source=/dev/null
  case "$(. /etc/os-release && echo "$ID")" in
    debian|ubuntu) ;;
    *) die "Unsupported distribution. Debian or Ubuntu required." ;;
  esac
  [ -x /usr/sbin/sshd ] || die "OpenSSH server is not installed."
  command -v sudo >/dev/null || die "sudo is not installed."
  [ ! -e "$STATE/pending" ] || die "A previous run is waiting for confirmation. Run: sudo server-baseline confirm (or rollback)."
}

check_admin() {
  local home keys path sudoers
  if [ -z "$ADMIN" ]; then
    ADMIN=${SUDO_USER:-root}
    [ "$ADMIN" != root ] || ADMIN=$(ask "Admin account (not root): ")
  fi
  [ "$ADMIN" != root ] || die "The admin account cannot be root."
  [[ "$ADMIN" =~ ^[a-z_][a-z0-9_-]*$ ]] || die "Invalid account name: $ADMIN"
  id "$ADMIN" >/dev/null 2>&1 || die "Account not found: $ADMIN"

  # root n'aura plus d'accès SSH : ce compte doit pouvoir utiliser sudo
  sudoers=$(sudo -l -U "$ADMIN" 2>/dev/null || true)
  grep -q 'may run the following' <<<"$sudoers" || die "$ADMIN cannot use sudo."
  if ! grep -q NOPASSWD <<<"$sudoers" && [ "$(passwd -S "$ADMIN" | awk '{print $2}')" != P ]; then
    die "$ADMIN has no password and could not use sudo. Run: sudo passwd $ADMIN"
  fi

  # les mots de passe seront refusés : une clé valide est indispensable
  home=$(getent passwd "$ADMIN" | cut -d: -f6)
  keys="$home/.ssh/authorized_keys"
  [ -s "$keys" ] || die "No SSH key found for $ADMIN: $keys"
  ssh-keygen -lf "$keys" >/dev/null 2>&1 || die "No valid SSH key in $keys"
  for path in "$home" "$home/.ssh" "$keys"; do
    # sshd ignore les clés si un de ces chemins est modifiable par un autre compte (StrictModes)
    [ $((0$(stat -c %a "$path") & 022)) -eq 0 ] || die "$path is writable by other accounts, sshd would ignore the key."
    [[ "$(stat -c %U "$path")" =~ ^(root|"$ADMIN")$ ]] || die "$path is not owned by $ADMIN."
  done
}

check_port() {
  local reply
  mapfile -t OLD_PORTS < <(sshd_effective "$ADMIN" | awk '$1 == "port" {print $2}')
  [ ${#OLD_PORTS[@]} -gt 0 ] || die "Unable to read the sshd configuration (see $LOG)."
  if [ -z "$PORT" ]; then
    PORT=${OLD_PORTS[0]}
    if [ "$YES" -eq 0 ]; then
      reply=$(ask "SSH port [$PORT]: ")
      PORT=${reply:-$PORT}
    fi
  fi
  if ! [[ "$PORT" =~ ^[1-9][0-9]{0,4}$ ]] || [ "$PORT" -gt 65535 ]; then die "Invalid port: $PORT"; fi
  if [[ " ${OLD_PORTS[*]} " != *" $PORT "* ]] && [ -n "$(ss -Hltn "sport = :$PORT")" ]; then
    die "Port $PORT is already in use."
  fi
}

show_plan() {
  local listening
  echo
  echo "Planned changes on $(hostname):"
  echo "  SSH            port $PORT (current: ${OLD_PORTS[*]}), key only, no root login, account: $ADMIN"
  echo "  UFW            deny incoming, allow $PORT/tcp${ALLOW[*]:+ ${ALLOW[*]}}, existing rules kept"
  echo "  Updates        automatic security updates, no automatic reboot"
  if [ "$SKIP_CROWDSEC" -eq 0 ]; then echo "  CrowdSec       engine and nftables bouncer, sshd logs"; fi
  echo "  LLMNR          disabled if systemd-resolved is running"
  echo
  listening=$(ss -Hltnu | awk '{print $1, $5}' |
    grep -vE ' (127\.|\[::1\]|\[::ffff:127\.|\[fe80|[^ ]*%lo:)' | sed -E 's/^([a-z]+) .*:([0-9]+)$/\2\/\1/' | sort -un |
    grep -vxE "($(IFS='|'; echo "${OLD_PORTS[*]}"))/tcp" | paste -sd' ' - || true)
  if [ -n "$listening" ]; then
    warn "Other ports are listening on this server: $listening"
    warn "UFW will block them unless they are already allowed or passed with --allow."
  fi
  if command -v docker >/dev/null; then
    warn "Ports published by Docker bypass UFW. Bind them to 127.0.0.1 to keep them private."
  fi
  if [ "$YES" -eq 0 ]; then
    [[ "$(ask "Apply these changes? [y/N] ")" =~ ^[Yy]$ ]] || die "Aborted, nothing was changed."
  fi
}

# ---------------------------------------------------------------- étapes sans risque pour l'accès

setup_packages() {
  info "Updating package lists"
  run apt-get update || die "apt-get update failed (see $LOG)."
  info "Installing packages: ufw unattended-upgrades"
  apt_install ufw unattended-upgrades ca-certificates curl
}

setup_updates() {
  cat >/etc/apt/apt.conf.d/20auto-upgrades <<'CONF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
CONF
  run systemctl enable --now unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer
  info "Automatic security updates enabled"
}

setup_llmnr() {
  systemctl is-active -q systemd-resolved || return 0
  install -d -m 755 /etc/systemd/resolved.conf.d
  printf '[Resolve]\nLLMNR=no\n' >/etc/systemd/resolved.conf.d/server-baseline.conf
  run systemctl restart systemd-resolved
  info "LLMNR disabled"
}

setup_crowdsec() {
  local key=/etc/apt/keyrings/crowdsec_crowdsec-archive-keyring.asc sources
  [ "$SKIP_CROWDSEC" -eq 0 ] || return 0
  if ! installed crowdsec; then
    # dépôt officiel : la version de Debian et d'Ubuntu est trop ancienne
    install -d -m 755 /etc/apt/keyrings
    curl -fsSL https://packagecloud.io/crowdsec/crowdsec/gpgkey -o "$key" 2>>"$LOG" ||
      die "Unable to download the CrowdSec repository key."
    chmod 644 "$key"
    echo "deb [signed-by=$key] https://packagecloud.io/crowdsec/crowdsec/any any main" \
      >/etc/apt/sources.list.d/crowdsec_crowdsec.list
    printf 'Package: crowdsec*\nPin: origin packagecloud.io\nPin-Priority: 1001\n' \
      >/etc/apt/preferences.d/crowdsec
    run apt-get update || die "apt-get update failed (see $LOG)."
    if [ -n "$(ss -Hltn 'sport = :8080')" ]; then
      warn "Port 8080 is in use. CrowdSec uses it by default for its local API."
    fi
    info "Installing CrowdSec"
    apt_install crowdsec
  fi
  if ! dpkg-query -W -f='${db:Status-Status} ${Package}\n' 'crowdsec-firewall-bouncer*' 2>/dev/null | grep -q '^installed '; then
    info "Installing the CrowdSec firewall bouncer"
    apt_install crowdsec-firewall-bouncer-nftables
  fi
  run cscli collections install crowdsecurity/sshd || die "Unable to install the CrowdSec sshd collection (see $LOG)."

  # une seule source pour les logs sshd : deux sources compteraient chaque échec deux fois
  sources=$(cat /etc/crowdsec/acquis.yaml /etc/crowdsec/acquis.d/*.yaml 2>/dev/null || true)
  if ! grep -q 'ssh.service' <<<"$sources" && ! { grep -q 'auth.log' <<<"$sources" && [ -f /var/log/auth.log ]; }; then
    install -d -m 755 /etc/crowdsec/acquis.d
    cat >/etc/crowdsec/acquis.d/server-baseline-sshd.yaml <<'CONF'
source: journalctl
journalctl_filter:
  - "_SYSTEMD_UNIT=ssh.service"
labels:
  type: syslog
CONF
  fi
  run systemctl restart crowdsec || die "CrowdSec does not start (see: journalctl -u crowdsec)."
  systemctl is-active -q crowdsec-firewall-bouncer || run systemctl restart crowdsec-firewall-bouncer ||
    die "The CrowdSec bouncer does not start (see: journalctl -u crowdsec-firewall-bouncer)."
  info "CrowdSec running"
}

# ---------------------------------------------------------------- commande server-baseline

write_helper() {
  cat <<'HELPER'
#!/bin/bash
# SPDX-FileCopyrightText: 2026 Léo Lesimple
# SPDX-License-Identifier: AGPL-3.0-only
# Généré par server-baseline/install.sh : modifier l'installeur plutôt que ce fichier
set -uo pipefail
export LC_ALL=C.UTF-8
umask 022
STATE=/var/lib/server-baseline
SSHD_DROPIN=/etc/ssh/sshd_config.d/00-server-baseline.conf

info() { echo "[INFO] $*"; }
ok() { echo "[OK] $*"; }
die() { echo "[ERROR] $*" >&2; exit 1; }

apply_ssh() {
  install -d -m 755 /run/sshd
  /usr/sbin/sshd -t || return 1
  if systemctl is-active -q ssh.socket; then
    # Ubuntu : le port est lu par un générateur systemd
    systemctl daemon-reload && systemctl restart ssh.socket && systemctl try-reload-or-restart ssh.service
  else
    systemctl reload-or-restart ssh.service
  fi
}

load_state() {
  [ -e "$STATE/pending" ] || die "Nothing is waiting for confirmation."
  # shellcheck source=/dev/null
  . "$STATE/pending"
}

stop_timer() { systemctl disable -q --now server-baseline-rollback.timer 2>/dev/null; }

session_connection() { # SSH_CONNECTION de la session, cherché dans les processus parents (sudo l'efface)
  local pid=$$ value
  while [ "${pid:-0}" -gt 1 ]; do
    value=$(tr '\0' '\n' <"/proc/$pid/environ" 2>/dev/null | sed -n 's/^SSH_CONNECTION=//p' | head -n1)
    [ -z "$value" ] || { echo "$value"; return; }
    pid=$(awk '/^PPid:/ {print $2}' "/proc/$pid/status" 2>/dev/null)
  done
}

cmd_confirm() {
  local client_port server_port port
  load_state
  if [ "${1:-}" != --force ]; then
    read -r _ client_port _ server_port <<<"$(session_connection)"
    [ -n "${server_port:-}" ] || die "Not an SSH session. Run this from a new SSH connection, or use --force from a console."
    if [ "$server_port" != "$NEW_PORT" ] || [[ " $OLD_CLIENTS " == *" $client_port "* ]]; then
      die "This session was opened before the change. Open a new one: ssh -p $NEW_PORT $ADMIN@<server>"
    fi
  fi
  stop_timer
  for port in $OLD_PORTS; do
    [ "$port" != "$NEW_PORT" ] || continue
    ufw delete allow "$port/tcp" >/dev/null 2>&1
    ufw delete allow "$port" >/dev/null 2>&1
    [ "$port" != 22 ] || ufw delete allow OpenSSH >/dev/null 2>&1
    info "Port $port/tcp closed"
  done
  rm -f "$STATE/pending"
  ok "Configuration confirmed."
}

cmd_rollback() {
  local failed=0
  load_state
  info "Restoring the previous SSH and UFW configuration"
  ufw --force disable >/dev/null 2>&1 || failed=1
  rm -f "$SSHD_DROPIN"
  tar -xpf "$STATE/backup.tar" -C / || failed=1
  if [ "$UFW_ACTIVE" = 1 ]; then ufw --force enable >/dev/null 2>&1 || failed=1; fi
  apply_ssh || failed=1
  [ "$failed" = 0 ] || die "Rollback incomplete, check sshd and UFW. Backup: $STATE/backup.tar"
  rm -f "$STATE/pending"
  ok "Previous configuration restored."
  # en dernier : la commande peut avoir été lancée par ce timer
  stop_timer
}

cmd_status() {
  local conf
  install -d -m 755 /run/sshd
  conf=$(/usr/sbin/sshd -T 2>/dev/null)
  value() { awk -v k="$1" '$1 == k {$1=""; print substr($0, 2)}' <<<"$conf" | paste -sd' ' -; }
  state() { systemctl is-active "$1" 2>/dev/null || true; }
  echo "SSH port               $(value port)"
  echo "SSH root login         $(value permitrootlogin)"
  echo "SSH password login     $(value passwordauthentication)"
  echo "SSH allowed accounts   $(value allowusers)"
  echo "UFW                    $(ufw status 2>/dev/null | sed -n 's/^Status: //p')"
  echo "Automatic updates      $(apt-config dump APT::Periodic::Unattended-Upgrade 2>/dev/null | grep -q '"1"' && echo enabled || echo disabled)"
  echo "CrowdSec               $(state crowdsec)"
  echo "CrowdSec bouncer       $(state crowdsec-firewall-bouncer)"
  if [ -e "$STATE/pending" ]; then
    echo "Pending                yes, run from a new SSH session: sudo server-baseline confirm"
  else
    echo "Pending                no"
  fi
}

[ "$(id -u)" -eq 0 ] || die "This command must be run as root (sudo)."
exec 9>/run/server-baseline.lock
flock 9
case "${1:-}" in
  status) cmd_status ;;
  confirm) cmd_confirm "${2:-}" ;;
  rollback) cmd_rollback ;;
  *) echo "Usage: server-baseline status | confirm [--force] | rollback" >&2; exit 2 ;;
esac
HELPER
}

install_helper() {
  local tmp
  tmp=$(mktemp)
  write_helper >"$tmp"
  install -m 755 "$tmp" "$HELPER"
  rm -f "$tmp"
  cat >/etc/systemd/system/server-baseline-rollback.service <<CONF
[Unit]
Description=Restore the previous SSH and UFW configuration

[Service]
Type=oneshot
ExecStart=$HELPER rollback
CONF
  # activé au démarrage : un reboot avant la confirmation relance le délai
  cat >/etc/systemd/system/server-baseline-rollback.timer <<CONF
[Unit]
Description=Restore the previous SSH and UFW configuration if not confirmed

[Timer]
OnActiveSec=${DELAY_MIN}min
AccuracySec=1s

[Install]
WantedBy=timers.target
CONF
  run systemctl daemon-reload
}

# ---------------------------------------------------------------- accès : SSH et UFW

arm_rollback() {
  local ufw_active=0 clients port paths=()
  if ufw status | grep -q '^Status: active'; then ufw_active=1; fi
  install -d -m 700 "$STATE"
  for port in etc/ssh/sshd_config etc/ssh/sshd_config.d etc/ufw etc/default/ufw; do
    if [ -e "/$port" ]; then paths+=("$port"); fi
  done
  tar -cpf "$STATE/backup.tar" -C / "${paths[@]}"
  chmod 600 "$STATE/backup.tar"
  # connexions déjà ouvertes : elles ne prouvent pas que la nouvelle configuration fonctionne
  clients=$(for port in "${OLD_PORTS[@]}"; do ss -Htn state established "sport = :$port"; done |
    awk '{sub(/.*:/, "", $4); print $4}' | paste -sd' ' -)
  cat >"$STATE/pending" <<CONF
ADMIN='$ADMIN'
NEW_PORT='$PORT'
OLD_PORTS='${OLD_PORTS[*]}'
OLD_CLIENTS='$clients'
UFW_ACTIVE='$ufw_active'
CONF
  chmod 600 "$STATE/pending"
  run systemctl enable server-baseline-rollback.timer
  run systemctl restart server-baseline-rollback.timer
}

abort_access() {
  warn "$*"
  "$HELPER" rollback || true
  die "SSH and UFW changes were cancelled."
}

setup_ufw() {
  local rule
  # l'ancien port reste ouvert jusqu'à la confirmation, pour ne pas couper la session en cours
  for rule in "${OLD_PORTS[@]}"; do
    [ "$rule" = "$PORT" ] || run ufw allow "$rule/tcp" comment 'SSH (old port)' || return 1
  done
  run ufw allow "$PORT/tcp" comment SSH || return 1
  for rule in "${ALLOW[@]}"; do run ufw allow "$rule" || return 1; done
  run ufw default deny incoming || return 1
  run ufw default allow outgoing || return 1
  run ufw --force enable || return 1
  ufw status | grep -q '^Status: active'
}

setup_sshd() {
  local file conf want
  install -d -m 755 /etc/ssh/sshd_config.d
  # Port est cumulatif : un autre fichier garderait l'ancien port ouvert
  for file in /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf; do
    if [ ! -f "$file" ] || [ "$file" = "$SSHD_DROPIN" ]; then continue; fi
    if grep -qiE '^[[:space:]]*Port[[:space:]=]' "$file"; then
      sed -i -E 's/^([[:space:]]*Port[[:space:]=])/# server-baseline: \1/I' "$file"
    fi
  done
  cat >"$SSHD_DROPIN" <<CONF
# Généré par server-baseline. sshd garde la première valeur lue : ce fichier doit rester le premier.
Port $PORT
PermitRootLogin no
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
AllowUsers $ADMIN
X11Forwarding no
LoginGraceTime 30
CONF
  chmod 644 "$SSHD_DROPIN"

  # contrôle sur la configuration effective : un autre fichier ou un bloc Match peut tout annuler
  conf=$(sshd_effective "$ADMIN" "$PORT") || { warn "Invalid sshd configuration (see $LOG)."; return 1; }
  for want in "port $PORT" "permitrootlogin no" "pubkeyauthentication yes" "passwordauthentication no" "kbdinteractiveauthentication no"; do
    grep -qx "$want" <<<"$conf" || { warn "Setting overridden by another sshd file: $want"; return 1; }
  done
  if awk '$1 == "listenaddress"' <<<"$conf" | grep -qv ":$PORT\$"; then
    warn "A ListenAddress directive forces another port."; return 1
  fi
  if awk '$1 == "allowgroups" {print $2}' <<<"$conf" | grep -q . &&
    ! awk '$1 == "allowgroups" {print $2}' <<<"$conf" | grep -qxFf <(id -nG "$ADMIN" | tr ' ' '\n'); then
    warn "$ADMIN is not a member of any AllowGroups group."; return 1
  fi
  if awk '$1 == "allowusers" {print $2}' <<<"$conf" | grep -qvx "$ADMIN"; then
    warn "Other accounts are still allowed by AllowUsers: $(awk '$1 == "allowusers" {print $2}' <<<"$conf" | paste -sd' ' -)"
  fi

  if systemctl is-active -q ssh.socket; then
    run systemctl daemon-reload && run systemctl restart ssh.socket && run systemctl try-reload-or-restart ssh.service || return 1
  else
    run systemctl reload-or-restart ssh.service || return 1
  fi
  for _ in {1..20}; do
    [ -z "$(ss -Hltn "sport = :$PORT")" ] || return 0
    sleep 0.5
  done
  warn "sshd is not listening on port $PORT."
  return 1
}

main() {
  parse_args "$@"
  [ "$(id -u)" -eq 0 ] || die "This script must be run as root (sudo)."
  install -m 600 /dev/null "$LOG"
  check_system
  check_admin
  check_port
  show_plan

  setup_packages
  setup_updates
  setup_llmnr
  setup_crowdsec
  install_helper

  arm_rollback
  setup_ufw || abort_access "UFW configuration failed (see $LOG)."
  info "UFW enabled"
  setup_sshd || abort_access "SSH configuration failed."
  info "SSH configuration applied"

  echo
  warn "Not confirmed yet. Keep this session open."
  echo "Within $DELAY_MIN minutes, from another terminal:"
  echo "  1. ssh -p $PORT $ADMIN@<server>"
  echo "  2. sudo server-baseline confirm"
  echo "Without confirmation, the previous SSH and UFW configuration is restored."
}

main "$@"
