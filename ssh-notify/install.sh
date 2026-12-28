#!/bin/bash
# SPDX-FileCopyrightText: 2026 Léo Lesimple
# SPDX-License-Identifier: AGPL-3.0-only
#
# ssh-notify : notification Discord à chaque connexion et déconnexion SSH (Debian, Ubuntu)
#   Installer ou mettre à jour : sudo bash install.sh
#   Désinstaller               : sudo bash install.sh --uninstall
# Fonctionne aussi avec : curl -fsSL https://raw.githubusercontent.com/leolesimple/tools/main/ssh-notify/install.sh | sudo bash
set -euo pipefail

SCRIPT=/usr/local/sbin/ssh-discord-notify.sh
WEBHOOK_FILE=/etc/ssh-discord-webhook
PAM_FILE=/etc/pam.d/sshd
PAM_LINE="session optional pam_exec.so quiet $SCRIPT"
BACKUP=/root/ssh-notify-backup

info() { echo "[INFO] $*"; }
ok() { echo "[OK] $*"; }
die() { echo "[ERROR] $*" >&2; exit 1; }

backup() {
  install -d -m 700 "$BACKUP"
  cp -p "$1" "$BACKUP/$(basename "$1").$(date +%Y%m%d-%H%M%S)"
}

write_script() {
  cat <<'NOTIFY'
#!/bin/bash
# Notifie Discord à l'ouverture et à la fermeture d'une session SSH (appelé par pam_exec).
# Généré par ssh-notify/install.sh : modifier l'installeur plutôt que ce fichier
[ "$PAM_SERVICE" = "sshd" ] || exit 0
case "$PAM_TYPE" in
  open_session)  TITLE="🔓 Connexion SSH"; COLOR=3066993 ;;
  close_session) TITLE="🔒 Déconnexion SSH"; COLOR=9807270 ;;
  *) exit 0 ;;
esac
WEBHOOK=$(cat /etc/ssh-discord-webhook 2>/dev/null) || exit 0
[ -n "$WEBHOOK" ] || exit 0

notify() {
  local ip="${PAM_RHOST:-inconnue}" geo port payload
  # SSH_CONNECTION = "ip_client port_client ip_serveur port_serveur"
  port="${SSH_CONNECTION##* }"
  case "$ip" in
    10.*|192.168.*|172.1[6-9].*|172.2?.*|172.3[01].*|127.*|::1|fe80:*|f[cd]??:*|inconnue)
      geo="réseau local" ;;
    *)
      # ip-api.com gratuit : HTTP uniquement, seule l'IP du client est transmise
      geo=$(curl -sf -m 3 "http://ip-api.com/line/${ip}?fields=country,city,isp&lang=fr" | paste -sd'|' - | sed 's/|/, /g') ;;
  esac
  payload=$(jq -n \
    --arg title "$TITLE" --argjson color "$COLOR" \
    --arg host "$(hostname)" --arg user "$PAM_USER" \
    --arg ip "$ip" --arg port "${port:-n/a}" --arg geo "${geo:-n/a}" \
    --arg time "$(date '+%d/%m/%Y %H:%M:%S %Z')" --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{embeds:[{title:$title,color:$color,timestamp:$ts,fields:[
       {name:"Serveur",value:$host,inline:true},
       {name:"Utilisateur",value:$user,inline:true},
       {name:"IP",value:$ip,inline:true},
       {name:"Port",value:$port,inline:true},
       {name:"Localisation",value:$geo,inline:true},
       {name:"Heure",value:$time,inline:true}]}]}')
  # URL lue sur l'entrée standard : elle n'apparaît pas dans la liste des processus
  printf 'url = "%s"\n' "$WEBHOOK" |
    curl -s -m 8 -K - -H "Content-Type: application/json" -d "$payload"
}

# Tout le réseau en arrière-plan : la connexion n'attend jamais Discord ni ip-api
notify </dev/null >/dev/null 2>&1 &
exit 0
NOTIFY
}

uninstall() {
  if grep -q "$SCRIPT" "$PAM_FILE"; then
    backup "$PAM_FILE"
    sed -i "\|$SCRIPT|d" "$PAM_FILE"
  fi
  rm -f "$SCRIPT"
  info "Webhook kept: $WEBHOOK_FILE"
  ok "Uninstall complete."
}

main() {
  [ "$(id -u)" -eq 0 ] || die "This script must be run as root (sudo)."
  [ -f "$PAM_FILE" ] || die "File not found: $PAM_FILE"
  if [ "${1:-}" = "--uninstall" ]; then uninstall; return; fi
  grep -qix 'usepam yes' <<<"$(/usr/sbin/sshd -T 2>/dev/null)" || die "UsePAM is disabled in the sshd configuration."

  local missing=() c url code tmp
  for c in curl jq; do command -v "$c" >/dev/null || missing+=("$c"); done
  if [ ${#missing[@]} -gt 0 ]; then
    info "Installing dependencies: ${missing[*]}"
    apt-get update -qq </dev/null
    apt-get install -y -qq "${missing[@]}" </dev/null
  fi

  if [ -s "$WEBHOOK_FILE" ]; then
    info "Existing webhook found: $WEBHOOK_FILE"
    url=$(cat "$WEBHOOK_FILE")
  else
    # /dev/tty : la saisie marche même si le script arrive par un pipe
    read -rsp "Discord webhook URL: " url </dev/tty; echo
  fi
  [[ "$url" =~ ^https://discord\.com/api/webhooks/[0-9]+/[A-Za-z0-9_-]+$ ]] || die "Invalid webhook URL."
  code=$(printf 'url = "%s"\n' "$url" | curl -s -m 10 -o /dev/null -w '%{http_code}' -K - || true)
  [ "$code" = 200 ] || die "Webhook rejected or unreachable (HTTP $code)."
  [ -s "$WEBHOOK_FILE" ] || install -m 600 /dev/null "$WEBHOOK_FILE"
  chown root:root "$WEBHOOK_FILE"; chmod 600 "$WEBHOOK_FILE"
  printf '%s\n' "$url" > "$WEBHOOK_FILE"

  tmp=$(mktemp)
  write_script > "$tmp"
  if [ -f "$SCRIPT" ] && ! cmp -s "$tmp" "$SCRIPT"; then backup "$SCRIPT"; fi
  install -m 755 -o root -g root "$tmp" "$SCRIPT"
  rm -f "$tmp"
  info "Script installed: $SCRIPT"

  if grep -qE "^[[:space:]]*session.*pam_exec\.so.*$SCRIPT" "$PAM_FILE"; then
    info "Existing PAM hook found: $PAM_FILE"
  else
    backup "$PAM_FILE"
    printf '\n%s\n' "$PAM_LINE" >> "$PAM_FILE"
    info "PAM hook added: $PAM_FILE"
  fi

  PAM_SERVICE=sshd PAM_TYPE=open_session PAM_USER=test-installation PAM_RHOST=127.0.0.1 "$SCRIPT"
  sleep 4
  info "Test notification sent."
  ok "Installation complete."
}

main "$@"
