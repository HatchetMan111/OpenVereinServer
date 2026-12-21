#!/usr/bin/env bash
# =============================================================================
#  🤝  OpenVerein – One-Click-Installer (Proxmox VE)
#  Repo: https://github.com/HatchetMan111/OpenVereinServer
#  Upstream: https://github.com/KI-Klub-Werder-e-V/openverein (AGPL-3.0)
#
#  Erstellt einen unprivilegierten LXC-Container und installiert OpenVerein:
#  die Open-Source-Vereinsverwaltung für eingetragene Vereine (e.V.) –
#  Mitglieder, Gruppen, Beiträge & Rechnungen, SEPA-Lastschrift, EÜR/GoBD-
#  Buchhaltung, XRechnung, Termine, Mail, Dokumente und Mitgliederportal.
#  Komplette REST-API unter /api/v1, OpenAPI-Doku unter /api/docs.
#
#  Architektur im Container (nativ, ohne Docker):
#    - Node.js 24 (TypeScript läuft direkt per Type-Stripping) + Fastify-API
#    - React/Vite-Frontend (wird beim Install gebaut, von Fastify ausgeliefert)
#    - PostgreSQL 18 (PGDG) + postgresql-contrib (unaccent)
#    - systemd-Service openverein.service (User openverein, Restart=always)
#    - Daten: PostgreSQL + /var/lib/openverein/files (bleiben bei --update)
#    - Konfiguration: /opt/openverein/.env (600, bleibt bei --update erhalten)
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenVereinServer/main/install/openverein.sh)"
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " --id 125 --port 3300 --memory 2048 --ip 192.168.1.50/24 --gateway 192.168.1.1
#
#  Update / Status / Deinstall / Debug:
#    ... " --update   |   ... " --status   |   ... " --uninstall   |   ... " --debug
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) sind Absicht
set -Eeuo pipefail
export LC_ALL=C  # stabile Zahlen-/Sortierausgabe (awk, sort -V) unabhängig vom Host-Locale

# ── Defaults / Metadaten ────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.0"
APP_NAME="OpenVerein"
APP_SLUG="openverein"
SERVICE_NAME="openverein"
INSTALL_DIR="/opt/openverein"
DATA_DIR="/var/lib/openverein"
HEALTH_PATH="/api/v1/health"
APP_PORT="${PORT:-3300}"
PORT_SET="false"
REPO_OWNER="HatchetMan111"
REPO_NAME="OpenVereinServer"
UPSTREAM_REPO="KI-Klub-Werder-e-V/openverein"
REPO_BRANCH="main"
SOURCE_TARBALL_URL="${SOURCE_TARBALL_URL:-https://codeload.github.com/KI-Klub-Werder-e-V/openverein/tar.gz/refs/heads/main}"
NODE_MIN_MAJOR=24
PG_MAJOR=18
TZ_NAME="${TZ_NAME:-Europe/Berlin}"
CT_SMTP_URL="${SMTP_URL:-smtp://localhost:25}"
CT_MAIL_FROM="${MAIL_FROM:-OpenVerein <verein@example.org>}"
CT_PUBLIC_URL="${PUBLIC_URL:-}"

# shellcheck disable=SC2016  # Absicht: Literal für Ausgabe/Hinweise
ONE_LINER="bash -c \"\$(wget -qLO - https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_BRANCH}/install/openverein.sh)\""

# Container-Defaults: Node 24 + PostgreSQL 18 + Vite-Build
CT_ID="${CTID:-}"
CT_HOSTNAME="${CT_HOSTNAME:-openverein}"
CT_STORAGE="${STORAGE:-}"          # leer = automatisch (Thin-Pool bevorzugt, mit Reserve)
CT_ROOTFS="${DISK:-8}"             # GB – Debian + Node + PG18 + node_modules + Daten
CT_CORES="${CPU:-2}"               # vCPU – Build + Node-Server + PostgreSQL
CT_MEMORY="${RAM:-2048}"           # MB – npm-Build + Laufzeit (für große Vereine erhöhen)
CT_SWAP="${SWAP:-1024}"            # MB – Puffer für den npm-Build
CT_BRIDGE="${BRIDGE:-vmbr0}"
CT_IP="${STATIC_IP:-}"             # z. B. 192.168.1.50/24, leer = DHCP
CT_GATEWAY="${GATEWAY:-}"          # z. B. 192.168.1.1 (nur bei statischer IP)
CT_PASSWORD="${CT_PASSWORD:-}"
CT_SSHKEY="${SSHKEY:-}"            # Pfad ODER URL zu einer Public-Key-Datei
SSH_KEY_FILE=""
CT_UNPRIV="${UNPRIV:-1}"           # 1 = unprivileged (empfohlen), 0 = privileged
EXISTING_CT_ID=""

# Aktionen
UPDATE="false"
UNINSTALL="false"
STATUS_CHECK="false"
FORCE_RECREATE="false"
ASSUME_YES="false"
NON_INTERACTIVE=0
DEBUG_TRACE=0

# Laufzeit-Zustand
TMP_DIR=""
CT_IP_ADDR=""
TEMPLATE_VOLID=""
CURRENT_STAGE="Initialisierung"
ERROR_REPORTED="0"
TMP_DIR=$(mktemp -d /tmp/openverein-install.XXXXXX)

# ── Farben & Logging ────────────────────────────────────────────────────────
if [[ -t 1 ]]; then
  GN=$'\033[1;32m'; YW=$'\033[1;33m'; RD=$'\033[1;31m'
  BL=$'\033[1;34m'; CY=$'\033[1;36m'; BOLD=$'\033[1m'; CL=$'\033[0m'
else
  GN=""; YW=""; RD=""; BL=""; CY=""; BOLD=""; CL=""
fi
info()  { printf '%s[INFO]%s %s\n' "$BL" "$CL" "$*"; }
ok()    { printf '%s[ OK ]%s %s\n' "$GN" "$CL" "$*"; }
warn()  { printf '%s[WARN]%s %s\n' "$YW" "$CL" "$*" >&2; }
err()   { printf '%s[FAIL]%s %s\n' "$RD" "$CL" "$*" >&2; }
header(){ printf '\n%s━━━ %s ━━━%s\n' "$CY" "$*" "$CL"; }
die() {
  local line="${BASH_LINENO[0]:-$LINENO}"
  err "$*"
  if [[ "${ERROR_REPORTED:-0}" != "1" ]]; then
    on_error 1 "$line" "die: $*"
  fi
  exit 1
}

# ── Aufräumen & vollständige Fehlerkette ────────────────────────────────────
cleanup() {
  if [[ -n "${TMP_DIR:-}" && -d "${TMP_DIR:-}" ]]; then
    rm -rf "$TMP_DIR"
  fi
}

on_error() {
  local exit_code=$1 line=$2 cmd=$3
  ERROR_REPORTED="1"
  trap - ERR
  {
    printf '\n==================== FEHLER ====================\n'
    printf 'Exit-Code : %s\n' "$exit_code"
    printf 'Zeile     : %s\n' "$line"
    printf 'Befehl    : %s\n' "$cmd"
    printf 'Phase     : %s\n' "$CURRENT_STAGE"
    printf 'CTID      : %s\n' "${CT_ID:-<noch nicht gesetzt>}"
    printf '================================================\n'
    if [[ -n "${CT_ID:-}" ]] && command -v pct >/dev/null 2>&1; then
      if pct status "$CT_ID" &>/dev/null; then
        printf '\n--- Container-Diagnose (%s) ---\n' "$CT_ID"
        pct status "$CT_ID" 2>&1 || true
        if pct status "$CT_ID" 2>/dev/null | grep -q running; then
          pct exec "$CT_ID" -- systemctl status "$SERVICE_NAME" --no-pager -l 2>&1 || true
          pct exec "$CT_ID" -- journalctl -u "$SERVICE_NAME" -n 30 --no-pager 2>&1 || true
        fi
      fi
    fi
    printf 'Komplette Ausgabe steht oben. Container bleibt zur Inspektion bestehen:\n'
    printf '  pct enter %s\n' "${CT_ID:-<id>}"
    printf 'Für den vollen bash -x-Trace erneut mit --debug starten.\n'
  } >&2
}

on_exit() {
  local ec=$?
  if (( ec != 0 )) && [[ "${ERROR_REPORTED:-0}" != "1" ]]; then
    on_error "$ec" "${BASH_LINENO[0]:-$LINENO}" "(Exit ohne ERR-Trap)"
  fi
  cleanup
}
trap on_exit EXIT
trap 'on_error "$?" "$LINENO" "$BASH_COMMAND"' ERR

# ── Hilfe ───────────────────────────────────────────────────────────────────
usage() {
  cat <<EOF
${APP_NAME} – Proxmox-VE-Installer (v${INSTALLER_VERSION})

  bash openverein.sh [Optionen]

Aktion (ohne Angabe = Installation):
  --update             Vorhandene Installation aktualisieren (Code + Frontend, Daten & .env bleiben)
  --uninstall          Container stoppen und löschen (Daten gehen verloren)
  --status             Status der Installation anzeigen
  --debug              Bash-Trace (set -x) für vollständige Fehlersuche
  --non-interactive    Keine Rückfragen, Defaults + Umgebungsvariablen verwenden
  --yes, -y            Rückfragen überspringen (z. B. bei --uninstall)

Container:
  --id ID              Container-ID (Default: nächste freie ID ab pvesh nextid)
  --hostname NAME      Container-Hostname (Default: ${CT_HOSTNAME})
  --storage NAME       Storage fürs rootfs (Default: automatisch, Thin-Pool bevorzugt)
  --rootfs GB          Disk-Größe in GB (Default: ${CT_ROOTFS})
  --cores N            vCPUs (Default: ${CT_CORES})
  --memory MB          RAM in MB (Default: ${CT_MEMORY})
  --swap MB            Swap in MB (Default: ${CT_SWAP})
  --bridge BR          Netzwerk-Bridge (Default: ${CT_BRIDGE})
  --ip CIDR            Statt DHCP, z. B. 192.168.1.50/24 (+ --gateway 192.168.1.1)
  --gateway GW         Gateway für statische IP
  --password PW        Root-Passwort des CTs (Default: automatisch generiert)
  --sshkey PFAD|URL    Public-Key-Datei oder URL – SSH-Login als root im CT
  --privileged         Privileged Container (nicht empfohlen)
  --unprivileged       Unprivileged Container (Default)
  --force              Vorhandenen CT gleichen Hostnamens löschen und neu anlegen
  --tz ZONE            Zeitzone im Container (Default: ${TZ_NAME})

App:
  --port PORT          Web-UI/API-Port im Container (Default: ${APP_PORT}, min. 1024)
  --public-url URL     Öffentliche Adresse für Links in Mails (Default: http://<CT-IP>:<PORT>)
  --smtp-url URL       Ausgehender Mailserver (Default: ${CT_SMTP_URL}; smtp:// oder smtps://)
  --mail-from TEXT     Absenderadresse (Default: ${CT_MAIL_FROM})

Umgebungsvariablen: CTID CPU RAM DISK SWAP UNPRIV BRIDGE STATIC_IP GATEWAY
                    STORAGE CT_PASSWORD SSHKEY PORT TZ_NAME SOURCE_TARBALL_URL
                    PUBLIC_URL SMTP_URL MAIL_FROM
EOF
}

# ── Argumente ───────────────────────────────────────────────────────────────
need_val() {
  if (( $2 < 2 )); then
    err "Option $1 braucht einen Wert."
    usage >&2
    exit 1
  fi
}

parse_args() {
  # ECHTES bash -c-Muster: Optionen hinter dem schließenden Anführungszeichen
  # landen als $0 beim Script – wieder einsortieren. Bei `bash -c "...script..." --
  # --force` ist $0 dagegen der Trenner "--" (die Optionen stehen schon in $@).
  if [[ "${0:-}" == --* && "${0:-}" != "--" ]]; then
    set -- "$0" "$@"
  fi

  local -a norm=()
  local a
  for a in "$@"; do
    if [[ "$a" == --*=* ]]; then
      norm+=("${a%%=*}" "${a#*=}")
    else
      norm+=("$a")
    fi
  done
  set -- ${norm[@]+"${norm[@]}"}

  while (($#)); do
    case "$1" in
      --id|--ctid)       need_val "$1" "$#"; CT_ID="$2"; shift 2 ;;
      --hostname)        need_val "$1" "$#"; CT_HOSTNAME="$2"; shift 2 ;;
      --storage)         need_val "$1" "$#"; CT_STORAGE="$2"; shift 2 ;;
      --rootfs)          need_val "$1" "$#"; CT_ROOTFS="$2"; shift 2 ;;
      --cores)           need_val "$1" "$#"; CT_CORES="$2"; shift 2 ;;
      --memory)          need_val "$1" "$#"; CT_MEMORY="$2"; shift 2 ;;
      --swap)            need_val "$1" "$#"; CT_SWAP="$2"; shift 2 ;;
      --bridge)          need_val "$1" "$#"; CT_BRIDGE="$2"; shift 2 ;;
      --ip)              need_val "$1" "$#"; CT_IP="$2"; shift 2 ;;
      --gateway)         need_val "$1" "$#"; CT_GATEWAY="$2"; shift 2 ;;
      --password)        need_val "$1" "$#"; CT_PASSWORD="$2"; shift 2 ;;
      --sshkey)          need_val "$1" "$#"; CT_SSHKEY="$2"; shift 2 ;;
      --port)            need_val "$1" "$#"; APP_PORT="$2"; PORT_SET="true"; shift 2 ;;
      --public-url)      need_val "$1" "$#"; CT_PUBLIC_URL="$2"; shift 2 ;;
      --smtp-url)        need_val "$1" "$#"; CT_SMTP_URL="$2"; shift 2 ;;
      --mail-from)       need_val "$1" "$#"; CT_MAIL_FROM="$2"; shift 2 ;;
      --tz)              need_val "$1" "$#"; TZ_NAME="$2"; shift 2 ;;
      --privileged)      CT_UNPRIV="0"; shift ;;
      --unprivileged)    CT_UNPRIV="1"; shift ;;
      --force)           FORCE_RECREATE="true"; shift ;;
      --yes|-y)          ASSUME_YES="true"; shift ;;
      --non-interactive) NON_INTERACTIVE=1; ASSUME_YES="true"; shift ;;
      --update)          UPDATE="true"; shift ;;
      --uninstall)       UNINSTALL="true"; shift ;;
      --status)          STATUS_CHECK="true"; shift ;;
      --debug|-x)        DEBUG_TRACE=1; set -x; shift ;;
      --)                shift ;;  # optionaler Trenner (z. B. bash script -- --force)
      -h|--help)         usage; exit 0 ;;
      -*)                err "Unbekannte Option: $1"; usage >&2; exit 1 ;;
      *)                 err "Unerwartetes Argument: $1"; usage >&2; exit 1 ;;
    esac
  done
}

validate_args() {
  local pair name val
  if ! [[ "$APP_PORT" =~ ^[0-9]+$ ]] || (( APP_PORT < 1024 || APP_PORT > 65535 )); then
    die "Ungültiger Port: '$APP_PORT' (1024–65535 erwartet; der Dienst läuft als non-root)."
  fi
  for pair in "CPU:$CT_CORES" "RAM:$CT_MEMORY" "Disk:$CT_ROOTFS" "Swap:$CT_SWAP"; do
    name="${pair%%:*}"
    val="${pair#*:}"
    if ! [[ "$val" =~ ^[0-9]+$ ]] || (( val < 1 )); then
      die "Ungültiger Wert für ${name}: '${val}' (positive Zahl erwartet)."
    fi
  done
  if (( CT_ROOTFS < 4 )); then
    die "Disk muss mindestens 4 GB groß sein (ist: ${CT_ROOTFS})."
  fi
  if [[ "$CT_UNPRIV" != "0" && "$CT_UNPRIV" != "1" ]]; then
    die "UNPRIV muss 0 oder 1 sein (ist: '$CT_UNPRIV')."
  fi
  if ! [[ "$CT_HOSTNAME" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; then
    die "Ungültiger Hostname '$CT_HOSTNAME' (nur a–z, 0–9 und -; max. 63 Zeichen)."
  fi
  if [[ ${#CT_HOSTNAME} -gt 63 ]]; then
    die "Hostname zu lang (max. 63 Zeichen)."
  fi
  if ! [[ "$CT_BRIDGE" =~ ^[A-Za-z0-9._-]+$ ]]; then
    die "Ungültige Bridge '$CT_BRIDGE'."
  fi
  if [[ -n "$CT_IP" ]]; then
    if ! [[ "$CT_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]]; then
      die "Ungültige statische IP '$CT_IP' (CIDR erwartet, z. B. 192.168.1.50/24)."
    fi
    if [[ -n "$CT_GATEWAY" ]] && ! [[ "$CT_GATEWAY" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      die "Ungültiges Gateway '$CT_GATEWAY' (IPv4 erwartet)."
    fi
  elif [[ -n "$CT_GATEWAY" ]]; then
    die "--gateway erfordert eine statische IP (--ip CIDR)."
  fi
  if [[ -n "$CT_ID" ]] && ! [[ "$CT_ID" =~ ^[0-9]+$ ]]; then
    die "CT-ID muss numerisch sein (ist: '$CT_ID')."
  fi
  if [[ -n "$TZ_NAME" ]] && ! [[ "$TZ_NAME" =~ ^[A-Za-z0-9_+./-]+$ ]]; then
    die "Ungültige Zeitzone '${TZ_NAME}'."
  fi
  if ! [[ "$CT_SMTP_URL" =~ ^smtps?://[^[:space:]]+$ ]]; then
    die "Ungültige SMTP-URL '${CT_SMTP_URL}' (erwartet: smtp://host:port oder smtps://host:port)."
  fi
  if [[ -z "$CT_MAIL_FROM" || "$CT_MAIL_FROM" == *'"'* || "$CT_MAIL_FROM" == *\\* || "$CT_MAIL_FROM" == *$'\n'* ]]; then
    die "Ungültiger --mail-from-Wert (nicht leer, ohne Anführungszeichen/Backslash/Zeilenumbruch)."
  fi
  if [[ -n "$CT_PUBLIC_URL" ]]; then
    if ! [[ "$CT_PUBLIC_URL" =~ ^https?://[^[:space:]]+$ ]]; then
      die "Ungültige --public-url '${CT_PUBLIC_URL}' (erwartet: http://host:port oder https://host)."
    fi
  fi
}

require_root() {
  if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
    die "Bitte als root ausführen (Proxmox-Shell oder sudo -i)."
  fi
}

require_pct() {
  if ! command -v pct >/dev/null 2>&1; then
    die "pct nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
  fi
}

# ── Proxmox-Helfer ──────────────────────────────────────────────────────────
id_in_use() {
  local id="$1"
  if pct status "$id" &>/dev/null; then return 0; fi
  if qm status "$id" &>/dev/null; then return 0; fi
  if pct list 2>/dev/null | awk -v id="$id" 'NR>1 && $1==id {found=1} END {exit !found}'; then return 0; fi
  if qm list 2>/dev/null | awk -v id="$id" '$1==id {found=1} END {exit !found}'; then return 0; fi
  return 1
}

find_ct_id_by_hostname() {
  pct list 2>/dev/null \
    | awk -v h="$CT_HOSTNAME" 'NR>1 && $1 ~ /^[0-9]+$/ && $0 ~ ("(^|[[:space:]])" h "([[:space:]]|$)") {print $1; exit}'
}

find_free_id() {
  local id=""
  id=$(pvesh get /cluster/nextid --output-format json 2>/dev/null | tr -d '"[:space:]' || true)
  if ! [[ "$id" =~ ^[0-9]+$ ]]; then id=100; fi
  while id_in_use "$id"; do id=$((id + 1)); done
  printf '%s\n' "$id"
}

ctid_problem() {
  local id="$1"
  if ! [[ "$id" =~ ^[0-9]+$ ]]; then echo "muss numerisch sein"; return 0; fi
  if (( id < 100 || id > 999999999 )); then echo "muss zwischen 100 und 999999999 liegen"; return 0; fi
  if [[ -n "${EXISTING_CT_ID:-}" && "$id" == "$EXISTING_CT_ID" && "$FORCE_RECREATE" == "true" ]]; then
    return 0
  fi
  if id_in_use "$id"; then echo "ist bereits belegt (CT oder VM)"; return 0; fi
  return 0
}

validate_ctid_for_install() {
  local id="$1" problem=""
  problem=$(ctid_problem "$id")
  if [[ -n "$problem" ]]; then
    die "Ungültige CT-ID '${id}': ${problem}."
  fi
}

get_ct_ip() {
  local id="$1"
  if [[ -n "${CT_IP_ADDR:-}" ]]; then echo "$CT_IP_ADDR"; return 0; fi
  if [[ -n "$CT_IP" ]]; then echo "${CT_IP%%/*}"; return 0; fi
  pct exec "$id" -- hostname -I 2>/dev/null | awk '{print $1}' || true
}

get_ct_port() {
  local id="$1" p=""
  p=$(pct exec "$id" -- sh -c 'cat /opt/openverein/.env 2>/dev/null' 2>/dev/null \
      | sed -n 's/^PORT=//p' | head -n1 | tr -d '[:space:]"' || true)
  if [[ "$p" =~ ^[0-9]+$ ]]; then echo "$p"; fi
}

wait_for_ct_ip() {
  CURRENT_STAGE="Container-Start"
  local id="$1" i ip=""
  for ((i = 1; i <= 60; i++)); do
    if pct status "$id" 2>/dev/null | grep -q running; then
      if [[ -n "$CT_IP" ]]; then
        ip="${CT_IP%%/*}"
        break
      fi
      ip=$(pct exec "$id" -- hostname -I 2>/dev/null | awk '{print $1}' || true)
      if [[ -n "$ip" ]]; then break; fi
    fi
    sleep 1
  done
  if [[ -z "$ip" ]]; then
    pct status "$id" 2>&1 || true
    pct exec "$id" -- ip addr 2>&1 || true
    die "Container ${id} läuft nicht oder hat keine IPv4-Adresse erhalten (Template-Arch ≠ Host-Arch?)."
  fi
  CT_IP_ADDR="$ip"
  ok "Container-IP: ${ip}"
}

verify_ct_dns() {
  CURRENT_STAGE="DNS-Prüfung"
  local id="$1" ok_count=0 tries=0 host_ns="" ns_list=""
  info "Prüfe DNS im Container (3x hintereinander) ..."
  while true; do
    if pct exec "$id" -- getent hosts codeload.github.com >/dev/null 2>&1; then
      ok_count=$((ok_count + 1))
      if (( ok_count >= 3 )); then
        ok "DNS im Container funktioniert (3x bestätigt)"
        return 0
      fi
    else
      ok_count=0
    fi
    tries=$((tries + 1))
    if (( tries >= 10 )); then break; fi
    sleep 2
  done

  host_ns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | grep -v '^127\.' | head -n1 || true)
  ns_list="1.1.1.1 8.8.8.8 9.9.9.9"
  if [[ -n "$host_ns" ]]; then ns_list="${host_ns} ${ns_list}"; fi
  warn "DNS im Container gestört – schreibe Fallback-Nameserver (${ns_list}) nach /etc/resolv.conf"
  # shellcheck disable=SC2086  # ns_list ist eine bewusst leerzeichengetrennte Liste
  pct exec "$id" -- sh -c "printf 'nameserver %s\n' ${ns_list} > /etc/resolv.conf"
  pct exec "$id" -- bash -c 'mkdir -p /etc/dhcp/dhclient-enter-hooks.d && printf "make_resolv_conf() { :; }\n" > /etc/dhcp/dhclient-enter-hooks.d/no-dns'
  if pct exec "$id" -- getent hosts codeload.github.com >/dev/null 2>&1; then
    ok "DNS-Fallback aktiv und gegen DHCP-Überschreiben geschützt – Auflösung funktioniert"
    return 0
  fi
  die "DNS im Container weiterhin ohne Funktion (auch mit Fallback).
  Prüfe: pct exec ${id} -- cat /etc/resolv.conf && pct exec ${id} -- ping -c2 1.1.1.1
  Firewall/Router: ausgehende DNS-Anfragen (Port 53) am Bridge-Netz erlauben."
}

ensure_ct_running() {
  local id="$1" state=""
  state=$(pct status "$id" 2>/dev/null || echo "unknown")
  if [[ "$state" == *running* ]]; then return 0; fi
  warn "Container ${id} läuft nicht (Status: ${state}) – starte ihn ..."
  if ! pct start "$id"; then
    die "Container ${id} konnte nicht gestartet werden. Manuell prüfen: pct start ${id}"
  fi
  CT_IP_ADDR=""
  wait_for_ct_ip "$id"
}

resolve_ct_id_or_die() {
  if [[ -n "$CT_ID" ]]; then
    if ! [[ "$CT_ID" =~ ^[0-9]+$ ]]; then
      die "CT-ID '${CT_ID}' ist nicht numerisch."
    fi
    if ! id_in_use "$CT_ID"; then
      die "Container ${CT_ID} existiert nicht."
    fi
  else
    CT_ID=$(find_ct_id_by_hostname || true)
    if [[ -z "$CT_ID" ]]; then
      die "Kein Container mit Hostname '${CT_HOSTNAME}' gefunden.
  Installieren: ${ONE_LINER}"
    fi
  fi
}

resolve_sshkey() {
  if [[ -z "$CT_SSHKEY" ]]; then return 0; fi
  local src="$CT_SSHKEY"
  if [[ "$src" == http://* || "$src" == https://* ]]; then
    info "Lade SSH-Public-Key herunter ..."
    if ! curl -fsSL --retry 3 "$src" -o "$TMP_DIR/sshkey.pub"; then
      die "SSH-Key-URL nicht ladbar: ${src}"
    fi
  elif [[ -f "$src" ]]; then
    if ! cp "$src" "$TMP_DIR/sshkey.pub"; then
      die "SSH-Key-Datei nicht lesbar: ${src}"
    fi
  else
    die "SSH-Key-Datei nicht gefunden: ${src}"
  fi
  if [[ ! -s "$TMP_DIR/sshkey.pub" ]]; then
    die "SSH-Key-Datei ist leer: ${src}"
  fi
  SSH_KEY_FILE="$TMP_DIR/sshkey.pub"
  ok "SSH-Public-Key wird in den Container installiert (ssh-key-Login als root)"
}

# ── Storage: Thin-Pools zuerst, aber nur mit Reserve; sonst dir/lvm ─────────
select_storage() {
  CURRENT_STAGE="Storage-Auswahl"
  local listing="" name="" type=""
  listing=$(pvesm status --content rootdir 2>/dev/null || true)
  if [[ -z "$listing" ]]; then
    die "pvesm status --content rootdir lieferte keine Storage-Liste. Läuft das Script auf einem Proxmox-Host?"
  fi

  if [[ -n "$CT_STORAGE" ]]; then
    if ! awk 'NR>1 {print $1}' <<< "$listing" | grep -qx "$CT_STORAGE"; then
      die "Storage '${CT_STORAGE}' existiert nicht oder unterstützt kein rootdir (pvesm status --content rootdir)."
    fi
    ok "Storage (explizit): ${CT_STORAGE}"
    return 0
  fi

  # pvesm status: Name Type Status Total Used Available %. PVE 9 druckt KiB
  # (Header enthält "KiB"), ältere Versionen Bytes – der Header verrät die Einheit.
  local -a rows=()
  mapfile -t rows < <(awk '
    NR==1 { kib = ($0 ~ /KiB/) ? 1 : 0; next }
    $3 != "active" { next }
    {
      total = $4
      avail = $(NF-1)
      div = kib ? 1048576 : 1073741824
      printf "%s %s %.2f %.2f\n", $1, $2, total / div, avail / div
    }' <<< "$listing")

  local thin_pick="" thin_avail="" other_pick="" other_avail=""
  local row total_gb avail_gb reserve_gb fits
  for row in "${rows[@]}"; do
    [[ -n "$row" ]] || continue
    read -r name type total_gb avail_gb <<< "$row"
    case "$type" in
      lvmthin|zfspool|btrfs)
        # Thin-Pool nur wählen, wenn nach der Disk mind. 25 % (min. 5 GB) frei bleiben.
        reserve_gb=$(awk -v t="$total_gb" 'BEGIN { r = t * 0.25; if (r < 5) r = 5; printf "%.2f", r }')
        fits=$(awk -v a="$avail_gb" -v d="$CT_ROOTFS" -v r="$reserve_gb" \
          'BEGIN { print (a - d >= r) ? "1" : "0" }')
        if [[ "$fits" == "1" && -z "$thin_pick" ]]; then
          thin_pick="$name"; thin_avail="$avail_gb"
        fi
        ;;
      dir|lvm)
        # Andere Storages brauchen mindestens die Disk-Größe frei.
        fits=$(awk -v a="$avail_gb" -v d="$CT_ROOTFS" 'BEGIN { print (a >= d) ? "1" : "0" }')
        if [[ "$fits" == "1" && -z "$other_pick" ]]; then
          other_pick="$name"; other_avail="$avail_gb"
        fi
        ;;
    esac
  done

  if [[ -n "$thin_pick" ]]; then
    CT_STORAGE="$thin_pick"
    info "Storage automatisch gewählt: ${CT_STORAGE} (Thin-Pool, ${thin_avail} GB frei, Reserve gewahrt)"
  elif [[ -n "$other_pick" ]]; then
    CT_STORAGE="$other_pick"
    info "Storage automatisch gewählt: ${CT_STORAGE} (${other_avail} GB frei)"
    info "Hinweis: Kein Thin-Pool mit genug Platz/Reserve (25 % bzw. 5 GB) – daher ${CT_STORAGE}."
  else
    die "Kein Storage hat genug freien Platz für ${CT_ROOTFS} GB (Thin-Pool zusätzlich mit 25 %/min. 5 GB Reserve).
  Aufräumen, kleineres --rootfs wählen oder --storage explizit setzen (dann selbst prüfen)."
  fi
}

# ── Template (arch-bewusst, Debian 13 bevorzugt, 12 als Fallback) ───────────
host_arch() {
  local m=""
  m=$(uname -m 2>/dev/null || echo x86_64)
  case "$m" in
    x86_64|amd64) echo "amd64" ;;
    aarch64|arm64) echo "arm64" ;;
    *) echo "$m" ;;
  esac
}

select_template() {
  CURRENT_STAGE="Template"
  local arch="" existing="" avail="" tpl="" ver="" pattern=""
  arch=$(host_arch)
  info "Host-Architektur: ${arch}"

  # Vorhandenes Debian-13/12-Template in 'local' bevorzugen (kein Download).
  for ver in 13 12; do
    existing=$(pveam list local 2>/dev/null | awk '{print $1}' \
      | grep -E "debian-${ver}[^ ]*standard[^ ]*_${arch}\.tar" | sort -V | tail -n1 || true)
    if [[ -n "$existing" ]]; then
      TEMPLATE_VOLID="$existing"
      ok "Template (vorhanden): ${TEMPLATE_VOLID}"
      return 0
    fi
  done

  info "Aktualisiere Template-Liste (pveam update)"
  pveam update >/dev/null 2>&1 || true
  avail=$(pveam available --section system 2>/dev/null || true)
  if [[ -z "$avail" ]]; then
    avail=$(pveam available 2>/dev/null || true)
  fi

  for ver in 13 12; do
    pattern="debian-${ver}[^ ]*standard[^ ]*_${arch}\\.tar"
    tpl=$(awk '{print $2}' <<< "$avail" | grep -E "$pattern" | sort -V | tail -n1 || true)
    if [[ -n "$tpl" ]]; then break; fi
  done
  if [[ -z "$tpl" ]]; then
    die "Kein Debian-13/12-Template für Architektur '${arch}' in pveam available gefunden.
  Prüfe: pveam available --section system | grep debian
  (Kein Fallback auf fremde Architektur – ein arm64-Template startet auf x86_64 nicht.)"
  fi

  info "Lade Template ${tpl} nach local ..."
  pveam download local "$tpl" >/dev/null 2>&1 || true
  TEMPLATE_VOLID=$(pveam list local 2>/dev/null | awk '{print $1}' | grep -F "$tpl" | head -n1 || true)
  if [[ -z "$TEMPLATE_VOLID" ]]; then
    die "Template ${tpl} wurde nach dem Download nicht in 'local' gefunden (pveam list local)."
  fi
  ok "Template geladen: ${TEMPLATE_VOLID}"
}

# ── Interaktive Abfragen ────────────────────────────────────────────────────
ask_text() {
  local prompt="$1" default="$2" __var="$3" answer=""
  if [[ -n "$default" ]]; then
    read -r -p "${prompt} [${default}]: " answer || answer=""
  else
    read -r -p "${prompt}: " answer || answer=""
  fi
  printf -v "$__var" '%s' "${answer:-$default}"
}

ask_positive_int() {
  local prompt="$1" default="$2" __var="$3" min="$4" max="$5" answer=""
  while true; do
    read -r -p "${prompt} [${default}]: " answer || answer=""
    answer="${answer:-$default}"
    if [[ "$answer" =~ ^[0-9]+$ ]] && (( answer >= min && answer <= max )); then
      printf -v "$__var" '%s' "$answer"
      return 0
    fi
    warn "Bitte eine Zahl zwischen ${min} und ${max} eingeben."
  done
}

ask_yes_no() {
  local prompt="$1" default="${2:-y}" answer=""
  while true; do
    read -r -p "${prompt} [j/N, Standard: ${default}]: " answer || answer=""
    answer="${answer:-$default}"
    case "${answer,,}" in
      j|ja|y|yes) return 0 ;;
      n|nein|no) return 1 ;;
      *) warn "Bitte j oder n eingeben." ;;
    esac
  done
}

prompt_install_options() {
  if (( NON_INTERACTIVE > 0 )) || [[ "$ASSUME_YES" == "true" ]] || [[ ! -t 0 ]]; then
    return 0
  fi
  header "⚙️  Einstellungen (Enter = Standardwert)"
  local input="" problem=""

  ask_text "Container-ID" "$CT_ID" input
  while true; do
    problem=$(ctid_problem "$input")
    if [[ -z "$problem" ]]; then CT_ID="$input"; break; fi
    warn "CT-ID '${input}': ${problem}"
    ask_text "Container-ID" "$CT_ID" input
  done

  ask_positive_int "CPU-Kerne" "$CT_CORES" CT_CORES 1 64
  ask_positive_int "RAM in MB" "$CT_MEMORY" CT_MEMORY 512 65536
  ask_positive_int "Disk in GB" "$CT_ROOTFS" CT_ROOTFS 4 512

  if ask_yes_no "Unprivileged Container (empfohlen)?" "j"; then
    CT_UNPRIV="1"
  else
    CT_UNPRIV="0"
    warn "Privileged Container: mehr Rechte im Host-Kernel. Nur wenn die App es zwingend braucht."
  fi

  ask_text "Statische IP in CIDR (leer = DHCP)" "${CT_IP:-}" CT_IP
  if [[ -n "$CT_IP" ]]; then
    ask_text "Gateway" "${CT_GATEWAY:-}" CT_GATEWAY
  fi

  ask_text "Root-Passwort für den Container (leer = generieren)" "" input
  if [[ -n "$input" ]]; then CT_PASSWORD="$input"; fi
  validate_args
}

# ── Container ───────────────────────────────────────────────────────────────
create_container() {
  CURRENT_STAGE="Container-Erstellung"
  local ip_opt="dhcp" net="" desc=""
  if [[ -n "$CT_IP" ]]; then
    ip_opt="$CT_IP"
    if [[ -n "$CT_GATEWAY" ]]; then ip_opt+=",gw=${CT_GATEWAY}"; fi
  fi
  net="name=eth0,bridge=${CT_BRIDGE},ip=${ip_opt}"
  desc="${APP_NAME} (${APP_SLUG}) – Vereinsverwaltung für e.V."

  local -a args=(
    "$CT_ID" "$TEMPLATE_VOLID"
    --hostname "$CT_HOSTNAME"
    --cores "$CT_CORES"
    --memory "$CT_MEMORY"
    --swap "$CT_SWAP"
    --rootfs "${CT_STORAGE}:${CT_ROOTFS}"
    --net0 "$net"
    --unprivileged "$CT_UNPRIV"
    --features "nesting=1,keyctl=1"
    --onboot 1
    --start 1
    --password "$CT_PASSWORD"
    --description "$desc"
  )
  if [[ -n "$SSH_KEY_FILE" ]]; then
    args+=(--ssh-public-keys "$SSH_KEY_FILE")
  fi

  info "Erstelle Container ${CT_ID}: ${CT_CORES} vCPU, ${CT_MEMORY} MB RAM, ${CT_ROOTFS} GB Disk auf ${CT_STORAGE}, unprivileged=${CT_UNPRIV}"
  if ! pct create "${args[@]}"; then
    die "pct create ${CT_ID} fehlgeschlagen."
  fi
  ok "Container ${CT_ID} erstellt und gestartet"
}

# ── In-Container-Setup-Script (idempotent) ─────────────────────────────────
# ACHTUNG: QUOTETER Heredoc ('INNEREOF') – nichts wird vom HOST-Script expandiert.
# Alle dynamischen Werte kommen als Umgebungsvariablen via `pct exec -- env …`.
write_inner_script() {
  cat > "$TMP_DIR/setup-inner.sh" <<'INNEREOF'
#!/usr/bin/env bash
# =============================================================================
# OpenVerein – In-Container-Setup (idempotent, safe für Update & Re-Run)
# Variablen via env: PORT, HOST_DNS, SOURCE_TARBALL_URL, PUBLIC_URL, SMTP_URL,
#                    MAIL_FROM, TZ_NAME, DEBUG_TRACE
# Daten in /var/lib/openverein und /opt/openverein/.env bleiben bei Update erhalten.
# =============================================================================
set -Eeuo pipefail
trap 'echo "✘ Setup-Fehler: exit $? in Zeile $LINENO: $BASH_COMMAND" >&2' ERR
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C.UTF-8
export LANG=C.UTF-8
[[ "${DEBUG_TRACE:-0}" == "1" ]] && set -x

err()  { echo "✘ $1" >&2; }
die()  { err "$1"; exit 1; }

: "${PORT:?PORT fehlt (env)}"
: "${HOST_DNS:?HOST_DNS fehlt (env)}"
: "${SOURCE_TARBALL_URL:?SOURCE_TARBALL_URL fehlt (env)}"
: "${PUBLIC_URL:?PUBLIC_URL fehlt (env)}"
: "${TZ_NAME:=Europe/Berlin}"
: "${SMTP_URL:=smtp://localhost:25}"
: "${MAIL_FROM:=OpenVerein <verein@example.org>}"
: "${NODE_MIN_MAJOR:=24}"
: "${PG_MAJOR:=18}"

APP_DIR="/opt/openverein"
APP_CODE="${APP_DIR}/app"
ENV_FILE="${APP_DIR}/.env"
DATA_DIR="/var/lib/openverein"
FILES_DIR="${DATA_DIR}/files"
APP_USER="openverein"
SERVICE_NAME="openverein"
DB_NAME="openverein"
DB_USER="openverein"

apt_get() {
  apt-get "$@" || apt-get -o APT::Sandbox::User=root "$@"
}

echo ">>> Pakete installieren (curl, ca-certificates, gnupg, openssl, tzdata, xz-utils) ..."
apt_get update -qq
apt_get install -y -qq --no-install-recommends curl ca-certificates gnupg openssl tzdata xz-utils >/dev/null

echo ">>> Zeitzone setzen (${TZ_NAME}) ..."
if command -v timedatectl >/dev/null 2>&1; then
  timedatectl set-timezone "${TZ_NAME}" >/dev/null 2>&1 || true
else
  ln -sf "/usr/share/zoneinfo/${TZ_NAME}" /etc/localtime 2>/dev/null || true
fi

node_major() {
  local v=""
  v=$(node -v 2>/dev/null || true)
  v="${v#v}"
  echo "${v%%.*}"
}

echo ">>> Node.js 24 prüfen/installieren ..."
NODE_MAJOR="$(node_major)"
if ! [[ "$NODE_MAJOR" =~ ^[0-9]+$ ]] || (( NODE_MAJOR < NODE_MIN_MAJOR )); then
  echo "    Installiere Node.js 24 (NodeSource) ..."
  if curl -fsSL --retry 3 "https://deb.nodesource.com/setup_24.x" -o /tmp/nodesource-setup.sh \
     && bash /tmp/nodesource-setup.sh >/dev/null 2>&1 \
     && apt_get install -y -qq nodejs >/dev/null 2>&1; then
    :
  else
    echo "    NodeSource fehlgeschlagen – Fallback auf nodejs.org-Binary (v24.24.0)."
    ARCH="$(dpkg --print-architecture)"
    case "$ARCH" in
      amd64) NARCH=x64 ;;
      arm64) NARCH=arm64 ;;
      *) die "Unbekannte Architektur: ${ARCH}" ;;
    esac
    NODE_VERSION="v24.24.0"
    mkdir -p /opt/node24
    curl -fsSL --retry 3 "https://nodejs.org/dist/${NODE_VERSION}/node-${NODE_VERSION}-linux-${NARCH}.tar.xz" -o /tmp/node.tar.xz
    tar -xJf /tmp/node.tar.xz -C /opt/node24 --strip-components=1
    ln -sf /opt/node24/bin/node /usr/local/bin/node
    ln -sf /opt/node24/bin/npm /usr/local/bin/npm
    ln -sf /opt/node24/bin/npx /usr/local/bin/npx
  fi
  rm -f /tmp/nodesource-setup.sh /tmp/node.tar.xz
fi
# Absoluter Pfad für systemd/pct exec (pct exec hat /usr/local/bin nicht im PATH).
if [[ ! -x /usr/bin/node ]]; then
  NODE_BIN="$(command -v node || true)"
  [[ -n "$NODE_BIN" ]] || die "node nicht gefunden."
  ln -sf "$NODE_BIN" /usr/bin/node
fi
if [[ ! -e /usr/bin/npm ]]; then
  NPM_BIN="$(command -v npm || true)"
  [[ -n "$NPM_BIN" ]] && ln -sf "$NPM_BIN" /usr/bin/npm
fi
NODE_MAJOR="$(node_major)"
if ! [[ "$NODE_MAJOR" =~ ^[0-9]+$ ]] || (( NODE_MAJOR < NODE_MIN_MAJOR )); then
  die "Node.js >= ${NODE_MIN_MAJOR} konnte nicht installiert werden (aktuell: $(node -v 2>/dev/null || echo unbekannt))."
fi
echo "    node: $(node -v 2>/dev/null || echo unbekannt)  npm: $(npm -v 2>/dev/null || echo unbekannt)"

echo ">>> PostgreSQL ${PG_MAJOR} (PGDG) prüfen/installieren ..."
PG_INSTALLED=""
if command -v psql >/dev/null 2>&1; then
  PG_INSTALLED=$(psql --version | awk '{print $3}' | cut -d. -f1 || true)
fi
if [[ "$PG_INSTALLED" != "$PG_MAJOR" ]]; then
  install -d /usr/share/postgresql-common/pgdg
  curl -fsSL --retry 3 https://www.postgresql.org/media/keys/ACCC4CF8.asc -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc
  CODENAME="$(. /etc/os-release 2>/dev/null && echo "${VERSION_CODENAME:-bookworm}")"
  echo "deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] https://apt.postgresql.org/pub/repos/apt ${CODENAME}-pgdg main" > /etc/apt/sources.list.d/pgdg.list
  apt_get update -qq
  # contrib-Module (z. B. unaccent) sind im PGDG-Server-Paket postgresql-18 enthalten.
  apt_get install -y -qq --no-install-recommends "postgresql-${PG_MAJOR}" >/dev/null
fi
systemctl enable postgresql >/dev/null 2>&1 || true
systemctl start postgresql
PG_READY=""
for _ in $(seq 1 30); do
  if pg_isready -q; then PG_READY=1; break; fi
  sleep 1
done
[[ -n "$PG_READY" ]] || die "PostgreSQL startet nicht (systemctl status postgresql)."
echo "    $(psql --version 2>/dev/null || echo 'PostgreSQL unbekannt')"

echo ">>> Datenbank und Rolle vorbereiten ..."
DB_PASS=""
if [[ -f "$ENV_FILE" ]]; then
  DB_PASS=$(sed -n 's|^DATABASE_URL=postgres://openverein:\([^@]*\)@.*|\1|p' "$ENV_FILE" | head -n1 || true)
  if [[ -z "$DB_PASS" ]]; then
    die "Datenbankpasswort nicht aus ${ENV_FILE} lesbar (DATABASE_URL) – bitte Datei prüfen."
  fi
else
  DB_PASS="$(openssl rand -hex 24)"
fi
ROLE_EXISTS=$(su - postgres -c "psql -tAc \"SELECT 1 FROM pg_roles WHERE rolname='${DB_USER}'\"" 2>/dev/null | tr -d '[:space:]' || true)
if [[ "$ROLE_EXISTS" == "1" ]]; then
  su - postgres -c "psql -q -c \"ALTER ROLE ${DB_USER} WITH LOGIN PASSWORD '${DB_PASS}'\"" >/dev/null
else
  su - postgres -c "psql -q -c \"CREATE ROLE ${DB_USER} LOGIN PASSWORD '${DB_PASS}'\"" >/dev/null
fi
DB_EXISTS=$(su - postgres -c "psql -tAc \"SELECT 1 FROM pg_database WHERE datname='${DB_NAME}'\"" 2>/dev/null | tr -d '[:space:]' || true)
if [[ "$DB_EXISTS" != "1" ]]; then
  su - postgres -c "createdb -E UTF8 -T template0 -O ${DB_USER} ${DB_NAME}" >/dev/null
fi
echo "    Datenbank ${DB_NAME} und Rolle ${DB_USER} bereit."

echo ">>> OpenVerein-Quellcode von GitHub laden ..."
curl -fSL --retry 3 "${SOURCE_TARBALL_URL}" -o /tmp/openverein.tar.gz
rm -rf /tmp/openverein-src && mkdir -p /tmp/openverein-src
tar -xzf /tmp/openverein.tar.gz -C /tmp/openverein-src --strip-components=1
for f in package.json package-lock.json vite.config.ts src/server/index.ts migrations scripts/anleitung.ts docs/anleitung; do
  [[ -e "/tmp/openverein-src/$f" ]] || die "Unerwartete Repo-Struktur: ${f} fehlt im Tarball."
done

echo ">>> Code nach ${APP_CODE} kopieren (Dienst kurz stoppen) ..."
systemctl stop "$SERVICE_NAME" >/dev/null 2>&1 || true
rm -rf "$APP_CODE"
mkdir -p "$APP_DIR"
cp -a /tmp/openverein-src/. "$APP_CODE/"
echo "    Quellcode kopiert (Daten in ${DATA_DIR} und ${ENV_FILE} bleiben erhalten)."

echo ">>> Abhängigkeiten installieren (npm ci) ..."
cd "$APP_CODE"
if ! npm ci --no-audit --no-fund --loglevel=error; then
  echo "    npm ci fehlgeschlagen – versuche npm install ..."
  npm install --no-audit --no-fund --loglevel=error
fi
echo ">>> Frontend bauen (npm run build) ..."
npm run build
if [[ ! -f "${APP_CODE}/dist/web/index.html" ]]; then
  die "Frontend-Build fehlgeschlagen: ${APP_CODE}/dist/web/index.html fehlt."
fi
echo ">>> Mobile-Fix-Stylesheet einbetten (iOS-Zoom-Schutz, Overflow-Schutz) ..."
# Upstream nutzt 15px-Inputs und setzt kein overflow-x:clip – Apple/Safari zoomt sonst beim
# Fokussieren automatisch hinein und die Seite lässt sich seitlich schieben. Nur im Build-Inject.
MOBILE_FIX='<style id="openverein-mobile-fix">html,body{overflow-x:clip;overscroll-behavior-x:none}.table-wrap,.subnav,.subnav-wrap,.sheet-tabs,.filters,.help-body pre,.help-body table{overscroll-behavior-x:contain}@media (max-width:767px),(pointer:coarse){input:not([type=checkbox]):not([type=radio]):not([type=hidden]),select,textarea{font-size:16px!important}}@media (pointer:coarse){button,a.btn,a[role="button"],[role="button"]{min-height:40px}a.btn{display:inline-flex;align-items:center;justify-content:center}}</style>'
if ! grep -q 'openverein-mobile-fix' "${APP_CODE}/dist/web/index.html"; then
  sed -i "s|</head>|${MOBILE_FIX}</head>|" "${APP_CODE}/dist/web/index.html"
fi
grep -q 'openverein-mobile-fix' "${APP_CODE}/dist/web/index.html" || die "Mobile-Fix-Stylesheet konnte nicht eingebettet werden."
echo ">>> Produktions-Abhängigkeiten behalten (npm prune --omit=dev) ..."
npm prune --omit=dev --no-audit --no-fund --loglevel=error >/dev/null 2>&1 || true
echo "    Build fertig: $(find "${APP_CODE}/dist/web" -type f 2>/dev/null | wc -l | tr -d ' ') Dateien in dist/web."

echo ">>> Dienstbenutzer, Datenverzeichnis, Konfiguration ..."
if ! id -u "$APP_USER" &>/dev/null; then
  useradd --system --home-dir "$DATA_DIR" --no-create-home --shell /usr/sbin/nologin "$APP_USER"
fi
mkdir -p "$DATA_DIR" "$FILES_DIR"
if [[ ! -f "$ENV_FILE" ]]; then
  DATA_KEY="$(openssl rand -base64 32)"
  umask 077
  cat > "$ENV_FILE" <<ENVEOF
# OpenVerein-Konfiguration – erzeugt vom Proxmox-Installer am $(date -u +%F)
# DATA_KEY NIEMALS verlieren (verschlüsselt Bankdaten/IBANs) und getrennt von Backups aufbewahren.
# Mail nach dem ersten Start hier eintragen und 'systemctl restart openverein' ausführen.
DATABASE_URL=postgres://${DB_USER}:${DB_PASS}@127.0.0.1:5432/${DB_NAME}
PORT=${PORT}
PUBLIC_URL=${PUBLIC_URL}
COOKIE_SECURE=false
TRUST_PROXY=
FILES_DIR=${FILES_DIR}
DATA_KEY=${DATA_KEY}
SMTP_URL=${SMTP_URL}
MAIL_FROM="${MAIL_FROM}"
NODE_ENV=production
TZ=${TZ_NAME}
RATE_LIMIT_PER_MINUTE=600
MAIL_PER_MINUTE_MAX=60
DEMO_MODE=false
MULTI_TENANT=false
ENVEOF
  umask 022
  echo "    Konfiguration neu geschrieben: ${ENV_FILE}"
else
  # Update/Re-Run: bestehende .env (DATA_KEY, DB-Passwort, eigene Einstellungen) bleibt erhalten.
  grep -q '^DATA_KEY=.' "$ENV_FILE" || die "Bestehende ${ENV_FILE} hat keinen DATA_KEY – bitte prüfen."
  echo "    Konfiguration bleibt erhalten: ${ENV_FILE}"
fi

APP_VERSION=$(sed -n 's/^[[:space:]]*"version":[[:space:]]*"\([^"]*\)".*/\1/p' "${APP_CODE}/package.json" | head -n1 || true)
echo "${APP_VERSION:-unbekannt}" > "${APP_DIR}/.version"

chown -R root:root "$APP_DIR"
chown "${APP_USER}:${APP_USER}" "$ENV_FILE"
chmod 600 "$ENV_FILE"
chown -R "${APP_USER}:${APP_USER}" "$DATA_DIR"
chmod 750 "$DATA_DIR"

echo ">>> systemd-Unit schreiben und Service starten ..."
cat > "/etc/systemd/system/${SERVICE_NAME}.service" <<UNITEOF
[Unit]
Description=OpenVerein – Vereinsverwaltung (Fastify + React)
Documentation=https://github.com/KI-Klub-Werder-e-V/openverein
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
User=${APP_USER}
Group=${APP_USER}
WorkingDirectory=${APP_CODE}
EnvironmentFile=${ENV_FILE}
Environment=NODE_ENV=production
ExecStart=/usr/bin/node src/server/index.ts
Restart=always
RestartSec=3
TimeoutStopSec=20

# Härtung (AF_NETLINK nötig, sonst schlagen Interface-/Netzabfragen fehl)
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=${DATA_DIR}
ProtectKernelTunables=true
ProtectControlGroups=true
RestrictSUIDSGID=true
LockPersonality=true
PrivateDevices=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK

[Install]
WantedBy=multi-user.target
UNITEOF

systemctl daemon-reload
systemctl enable "$SERVICE_NAME" >/dev/null 2>&1 || true
systemctl restart "$SERVICE_NAME"

echo ">>> Healthcheck im Container (Port ${PORT}, /api/v1/health; erste Migration kann dauern) ..."
HEALTH_OK=""
for _ in $(seq 1 180); do
  if curl -fsS -o /dev/null --max-time 3 "http://127.0.0.1:${PORT}/api/v1/health" 2>/dev/null; then
    HEALTH_OK=1
    break
  fi
  sleep 1
done
if [[ -z "$HEALTH_OK" ]]; then
  echo "--- journalctl -u ${SERVICE_NAME} (letzte 40 Zeilen) ---" >&2
  journalctl -u "$SERVICE_NAME" -n 40 --no-pager >&2 || true
  die "openverein antwortet nach Start nicht auf Port ${PORT}. Debug: pct exec <id> -- journalctl -u ${SERVICE_NAME} -e"
fi
echo ">>> Healthcheck OK (HTTP 200 auf /api/v1/health). Version ${APP_VERSION:-unbekannt}."

rm -rf /tmp/openverein-src /tmp/openverein.tar.gz /tmp/nodesource-setup.sh /tmp/node.tar.xz
echo ">>> Setup abgeschlossen."
INNEREOF
}

run_inner_setup() {
  CURRENT_STAGE="App-Installation"
  local ct_id="$1" host_dns="" public_url=""
  header "⚙️  Installiere OpenVerein im Container ${ct_id}"
  host_dns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null \
             | awk '{print $2}' | grep -v '^127\.' | head -n1 || true)
  if [[ -z "$host_dns" ]]; then host_dns="1.1.1.1"; fi
  if [[ -n "$CT_PUBLIC_URL" ]]; then
    public_url="${CT_PUBLIC_URL%/}"
  else
    public_url="http://${CT_IP_ADDR}:${APP_PORT}"
  fi
  write_inner_script
  pct push "$ct_id" "$TMP_DIR/setup-inner.sh" /root/setup-inner.sh
  # Variablen via env in den Container (kein Expansion-Heredoc → keine Escaping-Gruben).
  # set -o pipefail: ein Crash im Inner-Script darf nicht durch `tee` maskiert werden.
  pct exec "$ct_id" -- env PORT="$APP_PORT" HOST_DNS="$host_dns" \
      SOURCE_TARBALL_URL="$SOURCE_TARBALL_URL" PUBLIC_URL="$public_url" \
      SMTP_URL="$CT_SMTP_URL" MAIL_FROM="$CT_MAIL_FROM" TZ_NAME="$TZ_NAME" \
      NODE_MIN_MAJOR="$NODE_MIN_MAJOR" PG_MAJOR="$PG_MAJOR" DEBUG_TRACE="$DEBUG_TRACE" \
      bash -c 'set -o pipefail; bash /root/setup-inner.sh 2>&1 | tee /var/log/openverein-setup.log'
}

get_installed_version() {
  local v=""
  v=$(pct exec "$1" -- sh -c 'cat /opt/openverein/.version 2>/dev/null' 2>/dev/null \
      | tr -d '[:space:]' || true)
  if [[ -n "$v" ]]; then echo "$v"; fi
}

# ── Verifikation ───────────────────────────────────────────────────────────
verify_installation() {
  CURRENT_STAGE="Verifikation"
  local ct_id="$1" tries=0 code="" ct_ip="" host_code="" root_code="" diag=""

  header "✅ Verifikation"

  while true; do
    if pct exec "$ct_id" -- systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
      ok "Service ${SERVICE_NAME} läuft (Web/API auf Port ${APP_PORT})"
      break
    fi
    tries=$((tries + 1))
    if (( tries >= 120 )); then
      diag=$(pct exec "$ct_id" -- sh -c "journalctl -u ${SERVICE_NAME} -n 30 --no-pager 2>/dev/null || true" 2>/dev/null || true)
      die "Service ${SERVICE_NAME} läuft nicht.
${diag}
  Debug: pct exec ${ct_id} -- journalctl -u ${SERVICE_NAME} -e"
    fi
    sleep 1
  done

  if pct exec "$ct_id" -- test -f /opt/openverein/app/dist/web/index.html 2>/dev/null; then
    ok "Frontend-Build vorhanden (/opt/openverein/app/dist/web/index.html)"
  else
    die "Frontend-Build fehlt im Container – Build fehlgeschlagen.
  Debug: pct exec ${ct_id} -- tail -n 50 /var/log/openverein-setup.log"
  fi

  tries=0
  while true; do
    code=$(pct exec "$ct_id" -- curl -s -o /dev/null --max-time 3 -w '%{http_code}' \
           "http://127.0.0.1:${APP_PORT}${HEALTH_PATH}" 2>/dev/null || true)
    if [[ "$code" == "200" ]]; then
      ok "Web-UI/API antwortet im Container (HTTP 200 auf ${HEALTH_PATH})"
      break
    fi
    tries=$((tries + 1))
    if (( tries >= 120 )); then
      diag=$(pct exec "$ct_id" -- sh -c "
          echo '--- Listener auf Port ${APP_PORT} (ss -tlnp) ---'
          ss -tlnp 2>/dev/null | grep -E '[:.]${APP_PORT}' || echo '  (KEIN Listener auf Port ${APP_PORT})'
          echo '--- journalctl -u ${SERVICE_NAME} (letzte Zeilen) ---'
          journalctl -u ${SERVICE_NAME} --no-pager 2>/dev/null | tail -n 12 || true" 2>/dev/null || true)
      die "Web-UI/API antwortet nicht (letzter HTTP-Code: ${code:-unbekannt}) auf Port ${APP_PORT}.

${diag}
  Debug: pct exec ${ct_id} -- journalctl -u ${SERVICE_NAME} -e"
    fi
    sleep 1
  done

  ct_ip=$(get_ct_ip "$ct_id")
  if [[ -n "$ct_ip" ]]; then
    host_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
                "http://${ct_ip}:${APP_PORT}${HEALTH_PATH}" || true)
    if [[ "$host_code" == "200" ]]; then
      ok "Vom Host erreichbar: http://${ct_ip}:${APP_PORT} (Health HTTP 200)"
    else
      warn "Im Container OK, aber vom Proxmox-Host nicht erreichbar (HTTP ${host_code:-000} über http://${ct_ip}:${APP_PORT})."
      info "Prüfe CT-Firewall/Bridge: pct config ${ct_id} | grep -E 'net0|firewall'"
    fi
    root_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
                "http://${ct_ip}:${APP_PORT}/" || true)
    if [[ "$root_code" == "200" ]]; then
      ok "Web-UI liefert SPA aus (GET / = HTTP 200)"
    else
      warn "Web-UI / lieferte HTTP ${root_code:-000} (erwartet 200)."
    fi
  fi
}

# ── Zusammenfassung ────────────────────────────────────────────────────────
print_summary() {
  header "🤝  OpenVerein ist bereit!"

  local ct_ip="" installed_version="" storage_info=""
  ct_ip=$(get_ct_ip "$CT_ID")
  if [[ -z "$ct_ip" ]]; then ct_ip="<IP-ADRESSE>"; fi
  installed_version=$(get_installed_version "$CT_ID" || true)
  if [[ -z "$installed_version" ]]; then installed_version="unbekannt"; fi
  storage_info=$(pct config "$CT_ID" 2>/dev/null \
    | awk -F': ' '/^rootfs/ {split($2, a, ":"); print a[1]; exit}' || true)
  if [[ -z "$storage_info" ]]; then storage_info="$CT_STORAGE"; fi

  echo ""
  echo -e "  ${GN}${BOLD}════════════════════════════════════════════════════════════${CL}"
  echo -e "  ${GN}  🌐 Web-UI:      http://${ct_ip}:${APP_PORT}${CL}"
  echo -e "  ${GN}  🔌 Health:      http://${ct_ip}:${APP_PORT}${HEALTH_PATH}${CL}"
  echo -e "  ${GN}  📚 API-Doku:    http://${ct_ip}:${APP_PORT}/api/docs${CL}"
  echo -e "  ${GN}  🐚 Terminal:    pct enter ${CT_ID}${CL}"
  if [[ -n "$CT_PASSWORD" ]]; then
    echo -e "  ${GN}  🔑 Root-PW:     ${CT_PASSWORD}${CL}"
  fi
  echo -e "  ${GN}  📦 OpenVerein:  v${installed_version} (${UPSTREAM_REPO}, AGPL-3.0)${CL}"
  echo -e "  ${GN}  📊 Ressourcen:  ${CT_CORES} vCPU, ${CT_MEMORY} MB RAM, ${CT_ROOTFS} GB Disk (${storage_info})${CL}"
  echo -e "  ${GN}  📁 App:         ${INSTALL_DIR}/app${CL}"
  echo -e "  ${GN}  💾 Daten:       PostgreSQL + ${DATA_DIR}/files (bleiben bei --update)${CL}"
  echo -e "  ${GN}  ⚙️  Konfig:      ${INSTALL_DIR}/.env (600, enthält DATA_KEY)${CL}"
  echo -e "  ${GN}  🔧 Installer:   v${INSTALLER_VERSION}${CL}"
  echo -e "  ${GN}${BOLD}════════════════════════════════════════════════════════════${CL}"
  echo ""
  echo -e "  ${CY}Nächste Schritte:${CL}"
  echo "  1. http://${ct_ip}:${APP_PORT} im Browser öffnen"
  echo "  2. Einrichtungsseite: Verein anlegen + erstes Admin-Konto registrieren"
  echo "  3. Mailserver eintragen (SMTP_URL, MAIL_FROM) in /opt/openverein/.env, danach:"
  echo "     pct exec ${CT_ID} -- systemctl restart ${SERVICE_NAME}"
  echo "  4. DATA_KEY aus /opt/openverein/.env sichern (getrennt von Backups – ohne ihn"
  echo "     sind Bankdaten in Backups nicht lesbar!)"
  echo ""
  echo -e "  ${CY}Nützliche Befehle (exakt kopierbar):${CL}"
  echo "  Status:    ${ONE_LINER} --status"
  echo "  Update:    ${ONE_LINER} --update"
  echo "  Deinstall: ${ONE_LINER} --uninstall"
  echo "  Logs:      pct exec ${CT_ID} -- journalctl -u ${SERVICE_NAME} -f"
  echo "  Env:       pct exec ${CT_ID} -- cat /opt/openverein/.env"
}

# ── Install ────────────────────────────────────────────────────────────────
do_install() {
  header "🤝  Installiere OpenVerein (LXC)"
  info "Installer-Version: v${INSTALLER_VERSION}"
  require_root
  require_pct
  validate_args

  local existing=""
  existing=$(find_ct_id_by_hostname || true)
  if [[ -n "$existing" ]]; then
    if [[ "$FORCE_RECREATE" == "true" ]]; then
      warn "Container ${existing} (${CT_HOSTNAME}) existiert – --force: wird vor der Neuinstallation gelöscht."
      EXISTING_CT_ID="$existing"
      if [[ -z "$CT_ID" ]]; then CT_ID="$existing"; fi
    else
      die "Container ${existing} mit Hostname '${CT_HOSTNAME}' existiert bereits.
  Update:         ${ONE_LINER} --update
  Neu aufsetzen:  ${ONE_LINER} --force"
    fi
  fi

  if [[ -z "$CT_ID" ]]; then
    CT_ID=$(find_free_id)
    info "Nächste freie CT-ID: ${CT_ID}"
  fi

  prompt_install_options
  validate_ctid_for_install "$CT_ID"

  if [[ -z "$CT_PASSWORD" ]]; then
    CT_PASSWORD=$(openssl rand -base64 12 2>/dev/null | tr -d '/+=' | cut -c1-16 || true)
    if [[ -z "$CT_PASSWORD" ]]; then CT_PASSWORD="openverein-$(date +%s)"; fi
  fi
  resolve_sshkey

  if [[ -n "$EXISTING_CT_ID" && "$FORCE_RECREATE" == "true" ]]; then
    if id_in_use "$EXISTING_CT_ID"; then
      warn "Lösche vorhandenen Container ${EXISTING_CT_ID} (--force) ..."
      pct stop "$EXISTING_CT_ID" >/dev/null 2>&1 || true
      pct destroy "$EXISTING_CT_ID" --purge || die "Vorhandener Container ${EXISTING_CT_ID} konnte nicht gelöscht werden."
    fi
    if [[ "$CT_ID" != "$EXISTING_CT_ID" ]]; then
      validate_ctid_for_install "$CT_ID"
    fi
  fi

  select_storage
  select_template
  create_container
  wait_for_ct_ip "$CT_ID"
  verify_ct_dns "$CT_ID"
  run_inner_setup "$CT_ID"
  verify_installation "$CT_ID"
  print_summary
}

# ── Update ─────────────────────────────────────────────────────────────────
do_update() {
  CURRENT_STAGE="Update"
  header "🔄 Update OpenVerein"
  require_root
  require_pct
  validate_args
  resolve_ct_id_or_die
  ensure_ct_running "$CT_ID"
  if [[ -z "$CT_IP_ADDR" ]]; then
    CT_IP_ADDR=$(get_ct_ip "$CT_ID" || true)
  fi

  if [[ "$PORT_SET" != "true" ]]; then
    local detected=""
    detected=$(get_ct_port "$CT_ID")
    if [[ -n "$detected" ]]; then APP_PORT="$detected"; fi
  fi
  if ! [[ "$APP_PORT" =~ ^[0-9]+$ ]] || (( APP_PORT < 1024 || APP_PORT > 65535 )); then
    APP_PORT="3300"
  fi

  verify_ct_dns "$CT_ID"
  run_inner_setup "$CT_ID"
  verify_installation "$CT_ID"
  ok "Update abgeschlossen – Daten, Konfiguration (inkl. DATA_KEY) und Dateien blieben erhalten."
  print_summary
}

# ── Uninstall ──────────────────────────────────────────────────────────────
do_uninstall() {
  CURRENT_STAGE="Deinstallation"
  header "🗑️  Deinstalliere OpenVerein"
  require_root
  require_pct

  if [[ -n "$CT_ID" ]]; then
    if ! [[ "$CT_ID" =~ ^[0-9]+$ ]]; then
      die "CT-ID '${CT_ID}' ist nicht numerisch."
    fi
    if ! id_in_use "$CT_ID"; then
      warn "Container ${CT_ID} existiert nicht – nichts zu tun."
      return 0
    fi
  else
    CT_ID=$(find_ct_id_by_hostname || true)
    if [[ -z "$CT_ID" ]]; then
      warn "Kein Container mit Hostname '${CT_HOSTNAME}' gefunden – nichts zu tun."
      return 0
    fi
  fi

  warn "Container ${CT_ID} (${CT_HOSTNAME}) wird GESTOPPT und GELÖSCHT."
  warn "PostgreSQL-Daten, Dateien und Konfiguration (inkl. DATA_KEY) liegen im Container – sie gehen verloren."
  if [[ "$ASSUME_YES" != "true" ]]; then
    local answer=""
    if ! read -r -t 60 -p "Wirklich löschen? (ja/NEIN): " answer; then
      die "Keine Bestätigung erhalten (nicht-interaktiv?) – nichts gelöscht.
  Erzwingen: ${ONE_LINER} --uninstall --yes"
    fi
    if [[ "${answer,,}" != "ja" && "${answer,,}" != "j" ]]; then
      info "Abgebrochen – nichts gelöscht."
      return 0
    fi
  fi

  pct stop "$CT_ID" >/dev/null 2>&1 || true
  if ! pct destroy "$CT_ID" --purge; then
    die "Container ${CT_ID} konnte nicht gelöscht werden."
  fi
  ok "Container ${CT_ID} gelöscht."
}

# ── Status ─────────────────────────────────────────────────────────────────
do_status() {
  CURRENT_STAGE="Status"
  header "📊 Status OpenVerein"
  info "Installer-Version: v${INSTALLER_VERSION}"
  require_root
  require_pct

  local ct_id=""
  if [[ -n "$CT_ID" ]]; then
    if ! [[ "$CT_ID" =~ ^[0-9]+$ ]]; then
      die "CT-ID '${CT_ID}' ist nicht numerisch."
    fi
    if ! id_in_use "$CT_ID"; then
      warn "Container ${CT_ID} existiert nicht."
      return 0
    fi
    ct_id="$CT_ID"
  else
    ct_id=$(find_ct_id_by_hostname || true)
    if [[ -z "$ct_id" ]]; then
      warn "Kein Container mit Hostname '${CT_HOSTNAME}' gefunden."
      info "Installieren: ${ONE_LINER}"
      return 0
    fi
  fi
  CT_ID="$ct_id"

  local state=""
  state=$(pct status "$ct_id" 2>/dev/null | awk '{print $2}' || true)
  pct list 2>/dev/null | awk -v id="$ct_id" -v st="$state" -v hn="$CT_HOSTNAME" \
    '$1==id {print "Container:  " $1 " (" hn ") – " st}' || true

  if [[ "$state" != "running" ]]; then
    warn "Container ${ct_id} ist nicht gestartet (${state:-unbekannt}) – Service/Version/Web-UI ohne Start nicht prüfbar."
    info "Starten:    pct start ${ct_id}"
    return 0
  fi

  local port=""
  port=$(get_ct_port "$ct_id")
  if [[ -z "$port" ]]; then port="$APP_PORT"; fi

  if pct exec "$ct_id" -- systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
    ok "Service:    ${SERVICE_NAME} läuft (Port ${port})"
  else
    err "Service:    ${SERVICE_NAME} läuft NICHT"
    info "Logs:       pct exec ${ct_id} -- journalctl -u ${SERVICE_NAME} -e"
  fi

  local installed_version=""
  installed_version=$(get_installed_version "$ct_id" || true)
  if [[ -n "$installed_version" ]]; then
    info "Version:    OpenVerein v${installed_version}"
  else
    warn "Version:    nicht ermittelbar (App installiert?)"
  fi

  local ct_ip=""
  ct_ip=$(get_ct_ip "$ct_id")
  if [[ -n "$ct_ip" ]]; then
    local code=""
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${ct_ip}:${port}${HEALTH_PATH}" || true)
    if [[ "$code" == "200" ]]; then
      ok "Web-UI:     http://${ct_ip}:${port}  (Health HTTP ${code})"
    else
      warn "Web-UI:     http://${ct_ip}:${port}  (HTTP ${code:-000} – nicht erreichbar)"
    fi
  fi

  local data_info=""
  data_info=$(pct exec "$ct_id" -- sh -c 'du -sh /var/lib/openverein 2>/dev/null | awk "{print \$1}"' 2>/dev/null | tr -d '[:space:]' || true)
  if [[ -n "$data_info" ]]; then
    info "Dateien:    ${DATA_DIR} (${data_info})"
  fi
}

# ── Main ────────────────────────────────────────────────────────────────────
parse_args "$@"

if [[ "$UPDATE" == "true" && "$UNINSTALL" == "true" ]]; then
  die "--update und --uninstall können nicht kombiniert werden."
fi

if [[ "$STATUS_CHECK" == "true" ]]; then
  do_status
elif [[ "$UNINSTALL" == "true" ]]; then
  do_uninstall
elif [[ "$UPDATE" == "true" ]]; then
  do_update
else
  do_install
fi
