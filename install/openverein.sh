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
#    bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenVereinServer/main/install/openverein.sh)"
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " -- --id 123 --port 3300 --memory 2048 --ip 192.168.1.50/24 --gateway 192.168.1.1
#
#  Update / Status / Deinstall / Debug:
#    ... " -- --update   |   ... " -- --status   |   ... " -- --uninstall   |   ... " -- --debug
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) sind Absicht
set -Eeuo pipefail
export LC_ALL=C  # stabile Zahlen-/Sortierausgabe (awk, sort -V) unabhängig vom Host-Locale

# ── Defaults / Metadaten ────────────────────────────────────────────────────
INSTALLER_VERSION="1.1.1"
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
RAW_URL="https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_BRANCH}/install/openverein.sh"
SOURCE_TARBALL_URL="${SOURCE_TARBALL_URL:-https://codeload.github.com/KI-Klub-Werder-e-V/openverein/tar.gz/refs/heads/main}"
NODE_MIN_MAJOR=24
PG_MAJOR=18
TZ_NAME="${TZ_NAME:-Europe/Berlin}"
CT_SMTP_URL="${SMTP_URL:-smtp://localhost:25}"
CT_MAIL_FROM="${MAIL_FROM:-OpenVerein <verein@example.org>}"
CT_PUBLIC_URL="${PUBLIC_URL:-}"

# shellcheck disable=SC2016  # Absicht: Literal für Ausgabe/Hinweise
ONE_LINER="bash -c \"\$(wget --no-cache --no-cookies -qLO - ${RAW_URL})\""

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
TEE_PID=""
LOG_FILE="${LOG_FILE:-/tmp/${APP_SLUG}-install.log}"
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
setup_logging() {
  : > "$LOG_FILE" 2>/dev/null || true
  chmod 600 "$LOG_FILE" 2>/dev/null || true
  # FD 3 = echtes Terminal (für Geheimnisse, die NICHT in die Logdatei dürfen).
  exec 3>&1
  # Alle Ausgaben zusätzlich in /tmp/<app>-install.log (Fehlerkette zeigt die letzten Zeilen).
  # FIFO statt Prozess-Substitution: so kann cleanup() auf das vollständige Flush von tee warten.
  if mkfifo "$TMP_DIR/log.fifo" 2>/dev/null; then
    if command -v stdbuf >/dev/null 2>&1; then
      stdbuf -oL tee -a "$LOG_FILE" >&3 < "$TMP_DIR/log.fifo" &
    else
      tee -a "$LOG_FILE" >&3 < "$TMP_DIR/log.fifo" &
    fi
    TEE_PID=$!
    exec > "$TMP_DIR/log.fifo" 2>&1
  else
    # Fallback ohne FIFO: nur Logdatei (selten, z. B. wenn /tmp kein mkfifo erlaubt).
    exec >> "$LOG_FILE" 2>&1
  fi
}

cleanup() {
  if [[ -n "${TEE_PID:-}" ]]; then
    # Writer schließen, Original-Ausgabe wiederherstellen und tee zu Ende schreiben lassen.
    exec 1>&3 2>&3 3>&-
    wait "$TEE_PID" 2>/dev/null || true
    TEE_PID=""
  fi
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
        local st=""
        st=$(pct status "$CT_ID" 2>/dev/null || true)
        if [[ "$st" == *running* ]]; then
          pct exec "$CT_ID" -- systemctl status "$SERVICE_NAME" --no-pager -l 2>&1 || true
          pct exec "$CT_ID" -- journalctl -u "$SERVICE_NAME" -n 100 --no-pager 2>&1 || true
          pct exec "$CT_ID" -- tail -n 40 /var/log/openverein-setup.log 2>&1 || true
        fi
      fi
    fi
    if [[ -s "${LOG_FILE:-}" ]]; then
      printf '\n--- Letzte 40 Zeilen (%s) ---\n' "$LOG_FILE"
      tail -n 40 "$LOG_FILE" 2>&1 || true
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
  if [[ "${0:-}" == -* && "${0:-}" != "--" && "${0:-}" != "-" ]]; then
    set -- "$0" "$@"
  fi

  local -a norm=()
  local a
  for a in "$@"; do
    a="${a//$'\r'/}"
    a="${a#$'\xEF\xBB\xBF'}"
    # Copy-Paste-Überschuss (stray quotes, Klammern, leere Tokens) still ignorieren.
    case "$a" in
      ""|'"'|"'"|">"|"“"|"”"|"„"|'`') continue ;;
    esac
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
  if [[ -n "$CT_PASSWORD" && "$CT_PASSWORD" == *$'\n'* ]]; then
    die "Ungültiges Root-Passwort (darf keinen Zeilenumbruch enthalten)."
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
    local st=""
    st=$(pct status "$id" 2>/dev/null || true)
    if [[ "$st" == *running* ]]; then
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
    local names=""
    names=$(awk 'NR>1 {print $1}' <<< "$listing")
    if ! grep -qx "$CT_STORAGE" <<< "$names"; then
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

ask_password() { # <prompt> <zielvariable> – verdeckte Eingabe mit Wiederholung, leer = generieren
  local prompt="$1" __var="$2" p1="" p2=""
  while true; do
    read -rsp "${prompt} (leer = automatisch generieren): " p1 || p1=""
    printf '\n'
    if [[ -z "$p1" ]]; then printf -v "$__var" '%s' ""; return 0; fi
    if (( ${#p1} < 8 )); then
      warn "Mindestens 8 Zeichen (oder leer für automatisch)."
      continue
    fi
    read -rsp "Passwort wiederholen: " p2 || p2=""
    printf '\n'
    if [[ "$p1" == "$p2" ]]; then printf -v "$__var" '%s' "$p1"; return 0; fi
    warn "Passwörter stimmen nicht überein – bitte erneut."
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

  ask_password "Root-Passwort für den Container" input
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
  # pct-Metadaten strikt ASCII (Umlaute/En-Dash werden in PVE 9 zu Ersatzzeichen).
  desc="${APP_SLUG} - OpenVerein Vereinsverwaltung"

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
    --description "$desc"
  )
  if [[ -n "$SSH_KEY_FILE" ]]; then
    args+=(--ssh-public-keys "$SSH_KEY_FILE")
  fi

  info "Erstelle Container ${CT_ID}: ${CT_CORES} vCPU, ${CT_MEMORY} MB RAM, ${CT_ROOTFS} GB Disk auf ${CT_STORAGE}, unprivileged=${CT_UNPRIV}"
  if ! pct create "${args[@]}"; then
    die "pct create ${CT_ID} fehlgeschlagen."
  fi
  # PVE 9 übernimmt --onboot nicht zuverlässig → explizit setzen und verifizieren.
  pct set "$CT_ID" --onboot 1 >/dev/null 2>&1 || true
  local onboot_val=""
  onboot_val=$(pct config "$CT_ID" 2>/dev/null | awk -F': ' '/^onboot:/ {print $2; exit}' || true)
  if [[ "$onboot_val" != "1" ]]; then
    die "Container ${CT_ID} erstellt, aber onboot ist '${onboot_val:-unbekannt}' (pct config ${CT_ID})."
  fi
  ok "Container ${CT_ID} erstellt und gestartet (onboot=1 verifiziert)"
}

set_ct_password() {
  CURRENT_STAGE="Root-Passwort setzen"
  [[ -n "$CT_PASSWORD" ]] || return 0
  # Passwort per stdin an chpasswd – nicht über die Prozessargumente (ps).
  if ! printf 'root:%s\n' "$CT_PASSWORD" | pct exec "$CT_ID" -- chpasswd >/dev/null 2>&1; then
    die "Root-Passwort konnte im Container ${CT_ID} nicht gesetzt werden."
  fi
  ok "Root-Passwort für Container ${CT_ID} gesetzt."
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
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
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
: "${PUBLIC_URL_EXPLICIT:=0}"

APP_DIR="/opt/openverein"
APP_CODE="${APP_DIR}/app"
ENV_FILE="${APP_DIR}/.env"
DATA_DIR="/var/lib/openverein"
FILES_DIR="${DATA_DIR}/files"
APP_USER="openverein"
SERVICE_NAME="openverein"
DB_NAME="openverein"
DB_USER="openverein"

# Eingebettete PWA-Icons (abgeleitet vom Upstream-Favicon, AGPL-3.0) – kein CDN/Download nötig.
ICON_192_B64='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'
ICON_512_B64='iVBORw0KGgoAAAANSUhEUgAAAgAAAAIACAYAAAD0eNT6AAAUZUlEQVR42u3dX4hk12Hn8d/9U1Xd1X+mu8eSNbvrfXWM/SKssf4kO0gKUZxEya6kEBLrQYshQWQFXhSCCQnxa0iCZRzWYPQQbEHytIZYYrI2YSYJ2JoRlk2EAkZ51x9b0z39v6du3Xv3oXs29mrGWLaEqtufz0vTr6c493zPufdWFWtnH+0DAPxMKQ0BAAgAAEAAAAACAAAQAACAAAAABAAAIAAAAAEAAAgAAEAAAAACAAAQAACAAAAABAAAIAAAAAEAAAgAABAAAIAAAAAEAAAgAAAAAQAACAAAQAAAAAIAABAAAIAAAAAEAAAgAAAAAQAACAAAQAAAAAIAABAAACAAAAABAAAIAABAAAAAAgAAEAAAgAAAAAQAACAAAAABAAAIAABAAAAAAgAAEAAAgAAAAAQAACAAAEAAAAACAAAQAACAAAAABAAAIAAAAAEAAAgAAEAAAAACAAAQAACAAAAABAAAIAAAAAEAAAgAAEAAAIAAAAAEAAAgAAAAAQAACAAAQAAAAAIAABAAAIAAAAAEAAAgAAAAAQAACAAAQAAAAAIAABAAAIAAAAABYAgAQAAAAAIAABAAAIAAAAAEAAAgAAAAAQAACAAAQAAAAAIAABAAAIAAAAAEAAAgAAAAAQAACAAAQAAAgAAAAAQAACAAAAABAAAIAABAAAAAAgAAEAAAgAAAAAQAACAAAAABAAAIAABAAAAAAgAAEAAAgAAAAAEAAAgAAEAAAAACAAAQAACAAAAABAAAIAAAAAEAAAgAAEAAAAACAAAQAACAAAAABAAAIAAAAAEAAAIAABAAAIAAAAAEAAAgAAAAAQAACAAAQAAAAAIAABAAAIAAAAAEAAAgAAAAAQAACAAAQAAAAAIAAAQAACAAAAABAAAIAABAAAAAAgAAEAAAgAAAAAQAACAAAAABAAAIAABAAAAAAgAAEAAAgAAAAAQAAPzMqw3B8VMYAmDG9IZAAPDuqZIURZ9rfZH0MgCYhR1Jn74vUhd96qJP2xdiQADwTimTtEm2ujKTvsh/HDQpFTcwQ5uTjbbMeltnuexSF30K1ygBwE8R1kd/9/oi80WfBxZ281/Ge3lwcTdzZZeuL9wOAN5TXZL5sssL+3P5572FnN9dyOtNnT7JXNmldVo5u2vM2tlHRdoM7/p3uzL/dWk7f3bLm1mu2qyUXa525eEtgMJHB7z3G5WuLzJfdqmTXO3K/NPeOP/zjVuz1ZVZKPq0hkkA8OMv/k1fpEvy9JnX82uLO5n0RSZ9kbYvUln4gRmLgDZJ3xcZFn2GRZ/trswTb9yar24v5dZ6msZJwMxxC2BGJ1KX5K/PvJbfWNrJ96d1iqJPmaS2+AMzqEqSo93+bldmXHb56zOv57G+yN/vLmStajMVATO32WTG7HRlnj7zen5jaSdvTOtUR4s/wHHYxFRFn4O+yLQv8sx/eC3nxntZbyunlwKAH/Vh7Hdl/tvSdn5tcSffb6sMTBjgmJ4ITI5eD/zDtfWseHBZAHDzam6PHqT5s1vezMREAY65uuiz3lb5+OJuHjt1NVecAggAbvBBFH32+iJ3z+9nuewy6QsfDnAiImCrK3PP+CBLXgsUANz4BOBaX+TceC8rVWuSACfm2nbQF7l77iC3Hb0N4OomAPjBxb8r858GTR5c3M3VrnRMBpyY69u0K7NatXl4aTvbrm8CgBtPlDkTAzhh+hy+GTAqel8PLAC42STxjVmA6xsC4GetkJOMFTJwgq9vCAD+v8kxKPpstFUuH8xlvujTeQgQOCHqos9mV+bSwdzhbQAdIAD4d9XRqzL/vDefgVMA4ARtcOqiz2tNnef35zMu+nTeAxAA/Lu2L7Jcdjm/s5iNtsqw7EQAcOxN+yJrZZe/313I+rTOwLVNAPDWSh4UfV6f1vmnvXFGbgMAJ2T3//22ysW9sdNNAcDNFEcT5lNv3Jqttspc2XlqFji2mr7IbfU0/2tjJee3l3zJmQDgZrokc2WX7a7K/3jj1hRJBomf0ASO3c7/2tHi/7+3lvKFjdWcPvoWQAQAN9H2RRbKNs9uL+WxV89kWPRZqdpM+iKd4QFmfOFv+iJ9kv88aPLV7cX899fO+PrfGVWsnX3ULZkZNCj6XGmrnJvfzx+evpKPL+5mq61yrS/S9ElvOgEztPDXRZ9B0Wel7PL9tsoXNlbzhY2VNH2RYdHbwAgA3o7rP6W5UrV5bHkr94z3c/f8flbKLvXRwzQyAHivF/8qydWuzGvNIP9nb5yLu+Oc317K6XqaIrH4CwB+ElXRp+2LrLdVlssu76+neWRpJ8PCqzTAe69LkXHR5fLBfL65N5/1rswwyamqdc9fAPBOnQa0fZFJX2SnK//f7t+HB7yni8jRdWiu6DNXdofH/Z5ZOh7riiE4Hq6/CTAs+txSTw0IMFsnAUeLvreWBADvkt4EA+Ad4DVAABAAAIAAAAAEAAAgAAAAAQAACAAAQAAAAAIAABAAAIAAAAAEAAAgAAAAAQAACAAAQAAAAAIAABAAACAAAAABAAAIAABAAAAAAgAAEAAAgAAAAAQAACAAAAABAAAIAABAAAAAAgAAEAAAgAAAAAQAACAAAEAAAAACAAAQAACAAAAABAAAcLzUhuD4KYrCIAAzpe97gyAAeLdUZZmiKHJt0qRPIgOAmVj806euqgzqKtO2EwMCgHdKWRaZtl12d/ZyrZnmA7edTlEWiTkGzMQ1qszG5k7WN7azvDxOXVUpiyKdEBAA/GSuH/XvHUwynhvm4+duz7mzH84jD5zN3GiYruvjbgDwXuq6PqPhMC+89EouXvrXfPXit/La9zbS9X3mR8O0XWeQZnWNWTv7qESb0V1/2/XZ3T3Iww/cmb/89GNZOzXO/PxCDg52bf6B2VhEksPFfm6UoihzdWs3//jCy/n9zzydzZ39LIxHaVsRIAD4MRf/Ms10mq7t86U/fyK/fv8dmTbTNNNp2rZLVXl5A5itDOj6w3v/w0Gd0WCQ9a29PP6nX8xXvn4573/fqTTT1jAJAH7kB3J032zatPmbz34qD953Zza3NlOWhaf/gZnX90nXdZkbDdL1RT7xB0/luQsvZm11KVMRMFubTUMwe3Z3D/LMXzyRB+/7WDaubqSqSos/cEw2MUlVlTmYNOm6Nn/72Sdz710fyfrVnVRVZYAEADf8MMoy+weTPPzLd+bB+85mc2srg4HnNIHjpyrLNM00g7rKHz/+UFaXF9J1nc2MAOCt1VykbdvMzw3z1B89lmbamCjAsVbXVba2d3Lvnbfnk795f65c2fIMkwDgrbv/Inv7k/zCR38ui+NxmmaashQAwDE/CajKTJqDnLvjQ1laHnsjQABwoxOAa5Mm937sw1lcWDBJgBNzbZtOm/z8Rz+YM7espGmmTjcFAD+0+F9r8oEzp/PQL53N/sGuYzLgxFzfmmaaxfFifutX7sn27oHrmwDgRhNlfjQ0EMCJ0veHtwLmhgO/EyAAuNkkmbbekwVO4PUtrm8CgJsu/nVVZjw/UsjAibu+FSkynh8d/oMA4Prk6DMYVFnf3Mnz3/m3DAeHP/QDcBLUdZm9/b188zuvZDQa2uQIAH5QVZXZ3NrNhUsvpygrEwQ4MRucuq7yxpvr+caL3814zgZHAPBD2rbL8tI4z138Vvb2djMc1iIAOPam0zbzc4t59sK3c+XqdgaubQKAt1byYFDn1e9t5MKll1PXg3R+Rxs45te1qqpydWsz//D8SxkMLP4CgBsqisPnYx7/zNPZ2d3LaDT0hUDAsdU00ywvncpfPXM+z37tclaWfcmZAOCGuq7P3NwgWzv7+d0/+WL6vkhdV35CEzheO/8kk0mTtdXVPHfxUj7/5fM5fetqmunU4AgAbqZtuyyMR/nK1y/nE08+lbqus7K8kEkzTdd1cXgGzOzC3/dppm3S9VlbPZ1nL7yQ33nyc5lM2xTFURkwM4q1s4/6SGbQoK7y5sZ27r/rI/n07z2UX7z79nTtQQ4mTSZN611aYEZWkevfY1JlUJeZm1vM9s5mPvel8/n8l89nMm0zHNSeaRIAvB11XWX96k5WTy3kk4/cn3N3fCh33f7BrJ1aTFLJaWBmKuDg2l5efWM9f3fh27l46aU8+7XLOX3raooknQ2LAODtq6oybdtlfWM7S0vj3Pa+lfz2r96T0WjgXVrgPdf3fUbDYS79yyv5xovfzZXN7QzqOitL48PbAQgAfjqDusq0bTNp2uzs7rsDAMzK5j/p+4xGw8yPhhkeverXOvKfebUhOB6ul/RwUOeWtVOHkw5gVk4Cuj5d1/nBHwHAuzbJ+t4EA+Cn5jVAABAAAIAAAAAEAAAgAAAAAQAACAAAQAAAAAIAABAAAIAAAAAEAAAgAAAAAQAACAAAQAAAAAIAABAAACAAAAABAAAIAABAAAAAAgAAEAAAgAAAAAQAACAAAAABAAAIAABAAAAAAgAAEAAAgAAAAAQAACAAAEAAAAACAAAQAACAAAAABAAAcLzUhuD4KYrCIAAzpe97gyAAeLdUZZmiKHJt0qRPIgOAmVj806euqgzqKtO2EwMCgHdKWRaZtl12d/ZyrZnmA7edTlEWiTkGzMQ1qszG5k7WN7azvDxOXVUpiyKdEBAA/GSuH/XvHUwynhvm4+duz7mzH84jD5zN3GiYruvjbgDwXuq6PqPhMC+89EouXvrXfPXit/La9zbS9X3mR8O0XWeQZnWNWTv7qESb0V1/2/XZ3T3Iww/cmb/89GNZOzXO/PxCDg52bf6B2VhEksPFfm6UoihzdWs3//jCy/n9zzydzZ39LIxHaVsRIAD4MRf/Ms10mq7t86U/fyK/fv8dmTbTNNNp2rZLVXl5A5itDOj6w3v/w0Gd0WCQ9a29PP6nX8xXvn4573/fqTTT1jAJAH7kB3J032zatPmbz34qD953Zza3NlOWhaf/gZnX90nXdZkbDdL1RT7xB0/luQsvZm11KVMRMFubTUMwe3Z3D/LMXzyRB+/7WDaubqSqSos/cEw2MUlVlTmYNOm6Nn/72Sdz710fyfrVnVRVZYAEADf8MMoy+weTPPzLd+bB+85mc2srg4HnNIHjpyrLNM00g7rKHz/+UFaXF9J1nc2MAOCt1VykbdvMzw3z1B89lmbamCjAsVbXVba2d3Lvnbfnk795f65c2fIMkwDgrbv/Inv7k/zCR38ui+NxmmaashQAwDE/CajKTJqDnLvjQ1laHnsjQABwoxOAa5Mm937sw1lcWDBJgBNzbZtOm/z8Rz+YM7espGmmTjcFAD+0+F9r8oEzp/PQL53N/sGuYzLgxFzfmmaaxfFifutX7sn27oHrmwDgRhNlfjQ0EMCJ0veHtwLmhgO/EyAAuNkkmbbekwVO4PUtrm8CgJsu/nVVZjw/UsjAibu+FSkynh8d/oMA4Prk6DMYVFnf3Mnz3/m3DAeHP/QDcBLUdZm9/b188zuvZDQa2uQIAH5QVZXZ3NrNhUsvpygrEwQ4MRucuq7yxpvr+caL3814zgZHAPBD2rbL8tI4z138Vvb2djMc1iIAOPam0zbzc4t59sK3c+XqdgaubQKAt1byYFDn1e9t5MKll1PXg3R+Rxs45te1qqpydWsz//D8SxkMLP4CgBsqisPnYx7/zNPZ2d3LaDT0hUDAsdU00ywvncpfPXM+z37tclaWfcmZAOCGuq7P3NwgWzv7+d0/+WL6vkhdV35CEzheO/8kk0mTtdXVPHfxUj7/5fM5fetqmunU4AgAbqZtuyyMR/nK1y/nE08+lbqus7K8kEkzTdd1cXgGzOzC3/dppm3S9VlbPZ1nL7yQ33nyc5lM2xTFURkwM4q1s4/6SGbQoK7y5sZ27r/rI/n07z2UX7z79nTtQQ4mTSZN611aYEZWkevfY1JlUJeZm1vM9s5mPvel8/n8l89nMm0zHNSeaRIAvB11XWX96k5WTy3kk4/cn3N3fCh33f7BrJ1aTFLJaWBmKuDg2l5efWM9f3fh27l46aU8+7XLOX3raooknQ2LAODtq6oybdtlfWM7S0vj3Pa+lfz2r96T0WjgXVrgPdf3fUbDYS79yyv5xovfzZXN7QzqOitL48PbAQgAfjqDusq0bTNp2uzs7rsDAMzK5j/p+4xGw8yPhhkeverXOvKfebUhOB6ul/RwUOeWtVOHkw5gVk4Cuj5d1/nBHwHAuzbJ+t4EA+Cn5jVAABAAAIAAAAAEAAAgAAAAAQAACAAAQAAAAAIAABAAAIAAAAAEAAAgAAAAAQAACAAAQAAAAAIAABAAACAAAAABAAAIAABAAAAAAgAAEAAAgAAAAAQAACAAAAABAAAIAABAAAAAAgAAEAAAgAAAAAQAACAAAEAAAAACAAAQAACAAAAABAAAIAAAAAEAAAgAAEAAAAACAAAQAACAAAAABAAAIAAAAAEAAAgAAEAAAIAAAAAEAAAgAAAAAQAACAAAQAAAAAIAABAAAIAAAAAEAAAgAAAAAQAACAAAQAAAAAIAABAAAIAAAAABAAAIAABAAAAAAgAAEAAAgAAAAAQAACAAAAABAAAIAABAAAAAAgAAEAAAgAAAAAQAACAAAAABAAAIAAAQAACAAAAABAAAIAAAAAEAAAgAAEAAAAACAAAQAACAAAAABAAAIAAAAAEAAAgAAEAAAAACAAAQAAAgAAAAAQAACAAAQAAAAAIAABAAAIAAAAAEAAAgAAAAAQAACAAAQAAAAAIAABAAAIAAAAAEAAAgAABAAAAAAgAAEAAAgAAAAAQAACAAAAABAAAIAABAAAAAAgAAEAAAgAAAAAQAACAAAAABAAAIAABAAACAAAAABAAAIAAAAAEAAAgAAEAAAAACAAAQAACAAAAABAAAIAAAAAEAAAgAAEAAAAACAAAQAACAAAAAAQAACAAAQAAAAAIAABAAAIAAAAAEAAAgAAAAAQAACAAAQAAAAAIAABAAAIAAAAAEAAAgAAAAAQAA/F/gewk3QXV+JwAAAABJRU5ErkJggg=='
ICON_MASK_512_B64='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'
ICON_APPLE_180_B64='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'

apt_get() {
  local try
  for try in 1 2 3 4 5; do
    if apt-get -o DPkg::Lock::Timeout=60 "$@" || apt-get -o APT::Sandbox::User=root -o DPkg::Lock::Timeout=60 "$@"; then
      return 0
    fi
    echo "    apt-get fehlgeschlagen (Versuch ${try}/5) – warte 10 s (Lock oder Netz) ..."
    sleep 10
  done
  return 1
}

apt_verify() {
  local missing="" pkg
  for pkg in "$@"; do
    dpkg -s "$pkg" >/dev/null 2>&1 || missing="${missing}${pkg} "
  done
  [[ -z "$missing" ]] || die "Pakete fehlen nach der Installation: ${missing}"
}

inject_enhancements() {
  local web_dir="$1" build_id="$2"
  local icons_dir="${web_dir}/icons" head_file="/tmp/ov-head-extra.$$" shell_list=""

  mkdir -p "$icons_dir"
  printf '%s' "$ICON_192_B64" | base64 -d > "${icons_dir}/icon-192.png"
  printf '%s' "$ICON_512_B64" | base64 -d > "${icons_dir}/icon-512.png"
  printf '%s' "$ICON_MASK_512_B64" | base64 -d > "${icons_dir}/icon-maskable-512.png"
  printf '%s' "$ICON_APPLE_180_B64" | base64 -d > "${icons_dir}/apple-touch-icon-180.png"

  cat > "${web_dir}/manifest.webmanifest" <<'MANIFESTEOF'
{
  "name": "OpenVerein – Vereinsverwaltung",
  "short_name": "OpenVerein",
  "description": "Open-Source-Vereinsverwaltung für eingetragene Vereine (e.V.)",
  "lang": "de",
  "start_url": "/",
  "scope": "/",
  "display": "standalone",
  "background_color": "#f3f4f1",
  "theme_color": "#12355b",
  "icons": [
    { "src": "/icons/icon-192.png", "sizes": "192x192", "type": "image/png", "purpose": "any" },
    { "src": "/icons/icon-512.png", "sizes": "512x512", "type": "image/png", "purpose": "any" },
    { "src": "/icons/icon-maskable-512.png", "sizes": "512x512", "type": "image/png", "purpose": "maskable" }
  ]
}
MANIFESTEOF

  # App-Shell-Precache: nur statische Dateien, nie API-Antworten (Online-only-App).
  shell_list=$(cd "$web_dir" && find . -type f ! -name 'sw.js' ! -name '*.tmp' | sed 's|^\./|/|' | grep -v ' ' | sort | awk '{ gsub(/"/, "\\\""); printf "  \"%s\",\n", $0 }')
  cat > "${web_dir}/sw.js" <<SWEOF
// OpenVerein App-Shell (online-only): cached die Oberflaeche, nie API-Antworten.
const CACHE = 'openverein-shell-${build_id}';
const SHELL = [
${shell_list}];
self.addEventListener('install', function (event) {
  event.waitUntil(caches.open(CACHE).then(function (cache) { return cache.addAll(SHELL); }).then(function () { return self.skipWaiting(); }));
});
self.addEventListener('activate', function (event) {
  event.waitUntil(caches.keys().then(function (keys) {
    return Promise.all(keys.filter(function (k) { return k !== CACHE && k.indexOf('openverein-shell-') === 0; }).map(function (k) { return caches.delete(k); }));
  }).then(function () { return self.clients.claim(); }));
});
self.addEventListener('fetch', function (event) {
  const req = event.request;
  if (req.method !== 'GET') return;
  const url = new URL(req.url);
  if (url.origin !== self.location.origin) return;
  if (url.pathname === '/api' || url.pathname.indexOf('/api/') === 0) return;
  if (url.pathname.indexOf('/mcp') === 0 || url.pathname.indexOf('/oauth') === 0) return;
  if (req.mode === 'navigate') {
    event.respondWith(fetch(req).catch(function () { return caches.match('/index.html'); }));
    return;
  }
  if (url.pathname === '/sw.js' || url.pathname === '/manifest.webmanifest') {
    event.respondWith(fetch(req).catch(function () { return caches.match(url.pathname); }));
    return;
  }
  event.respondWith(caches.match(url.pathname).then(function (hit) { return hit || fetch(req); }));
});
SWEOF

  # Meta-Tags, Mobile-Fix-CSS, Offline-Banner + SW-Registrierung in index.html (idempotent).
  cat > "$head_file" <<'HEADEOF'
<meta name="description" content="OpenVerein - Open-Source-Vereinsverwaltung fuer eingetragene Vereine (e.V.)">
<link rel="manifest" href="/manifest.webmanifest">
<link rel="apple-touch-icon" href="/icons/apple-touch-icon-180.png">
<meta name="apple-mobile-web-app-capable" content="yes">
<meta name="apple-mobile-web-app-status-bar-style" content="default">
<meta name="apple-mobile-web-app-title" content="OpenVerein">
<meta name="mobile-web-app-capable" content="yes">
<style id="openverein-mobile-fix">html,body{overflow-x:clip;overscroll-behavior-x:none}.table-wrap,.subnav,.subnav-wrap,.sheet-tabs,.filters,.help-body pre,.help-body table{overscroll-behavior-x:contain}@media (max-width:767px),(pointer:coarse){input:not([type=checkbox]):not([type=radio]):not([type=hidden]),select,textarea{font-size:16px!important}}@media (pointer:coarse){button,a.btn,a[role="button"],[role="button"]{min-height:40px}a.btn{display:inline-flex;align-items:center;justify-content:center}}#ov-offline-banner{position:fixed;left:0;right:0;bottom:0;z-index:9999;padding:10px 16px calc(10px + env(safe-area-inset-bottom));background:#8a4b08;color:#fff;font:600 14px/1.4 system-ui,sans-serif;display:flex;gap:12px;align-items:center;justify-content:center;flex-wrap:wrap;text-align:center}#ov-offline-banner button{font:inherit;min-height:40px;padding:0 14px;border:1px solid #fff;border-radius:4px;background:transparent;color:#fff;cursor:pointer}#ov-offline-banner button:focus-visible{outline:2px solid #fff;outline-offset:2px}</style>
<script id="openverein-enhance">
(function () {
  function banner() {
    if (document.getElementById("ov-offline-banner")) return;
    var d = document.createElement("div");
    d.id = "ov-offline-banner";
    d.setAttribute("role", "status");
    d.innerHTML = "<span>Keine Verbindung zum Server. OpenVerein braucht die Verbindung – Änderungen sind erst online wieder möglich.</span>";
    var b = document.createElement("button");
    b.type = "button";
    b.textContent = "Erneut versuchen";
    b.onclick = function () { location.reload(); };
    d.appendChild(b);
    document.body.appendChild(d);
  }
  function hide() { var d = document.getElementById("ov-offline-banner"); if (d) d.remove(); }
  function sync() { if (navigator.onLine === false) banner(); else hide(); }
  window.addEventListener("offline", banner);
  window.addEventListener("online", hide);
  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", sync); else sync();
  // Termine auf schmalen Touch-Geraeten standardmaessig als lesbare Liste (Monatsbalken sind nur 4 px hoch).
  try {
    if (window.matchMedia && window.matchMedia("(max-width: 760px)").matches && location.pathname.replace(/\/+$/, "") === "/termine" && !new URLSearchParams(location.search).has("ansicht") && window.history && history.replaceState) {
      history.replaceState(history.state, "", "/termine?ansicht=liste");
    }
  } catch (e) {}
  function preferTermineList() {
    try {
      if (!window.matchMedia || !window.matchMedia("(max-width: 760px)").matches) return;
      if (location.pathname.replace(/\/+$/, "") !== "/termine") return;
      if (new URLSearchParams(location.search).has("ansicht")) return;
      var btns = document.querySelectorAll(".segmented button");
      for (var i = 0; i < btns.length; i++) {
        if ((btns[i].textContent || "").trim() === "Liste") {
          if (btns[i].getAttribute("aria-pressed") !== "true") btns[i].click();
          return;
        }
      }
    } catch (e) {}
  }
  window.setInterval(preferTermineList, 500);
  if ("serviceWorker" in navigator) {
    window.addEventListener("load", function () { navigator.serviceWorker.register("/sw.js").catch(function () {}); });
  }
})();
</script>
HEADEOF
  if ! grep -q 'openverein-mobile-fix' "${web_dir}/index.html"; then
    # </head> kann in Vite-Builds am Zeilenende ODER mitten in einer minifizierten Zeile stehen.
    awk -v extrafile="$head_file" '
      BEGIN { while ((getline line < extrafile) > 0) extra = extra line "\n" }
      {
        if (!done && (pos = index($0, "</head>")) > 0) {
          printf "%s%s%s\n", substr($0, 1, pos - 1), extra, substr($0, pos)
          done = 1
        } else print
      }
      END { if (!done) exit 1 }
    ' "${web_dir}/index.html" > "${web_dir}/index.html.tmp" && mv "${web_dir}/index.html.tmp" "${web_dir}/index.html" || die "index.html hat kein </head> – Injektion fehlgeschlagen."
  fi
  rm -f "$head_file"
  grep -q 'openverein-mobile-fix' "${web_dir}/index.html" || die "Mobile-Fix/PWA konnte nicht in index.html eingebettet werden."
  grep -q 'manifest.webmanifest' "${web_dir}/index.html" || die "Manifest-Link fehlt in index.html."
  for f in manifest.webmanifest sw.js icons/icon-192.png icons/icon-512.png icons/icon-maskable-512.png icons/apple-touch-icon-180.png; do
    [[ -s "${web_dir}/${f}" ]] || die "PWA-Datei fehlt nach Injektion: ${f}"
  done
}

echo ">>> Pakete installieren (curl, ca-certificates, gnupg, openssl, tzdata, xz-utils) ..."
apt_get update -qq
apt_get install -y -qq --no-install-recommends curl ca-certificates gnupg openssl tzdata xz-utils >/dev/null
apt_verify curl ca-certificates gnupg openssl tzdata xz-utils
apt-get check >/dev/null 2>&1 || die "apt/dpkg-Zustand ist defekt (apt-get check)."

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
  apt_verify "postgresql-${PG_MAJOR}"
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

NEW_CODE="${APP_DIR}/app.new"
OLD_CODE="${APP_DIR}/app.old"
echo ">>> Build in ${NEW_CODE} vorbereiten (laufender Dienst bleibt bis zum Swap erreichbar) ..."
rm -rf "$NEW_CODE"
mkdir -p "$NEW_CODE"
cp -a /tmp/openverein-src/. "$NEW_CODE/"
APP_VERSION=$(sed -n 's/^[[:space:]]*"version":[[:space:]]*"\([^"]*\)".*/\1/p' "${NEW_CODE}/package.json" | head -n1 || true)
echo "    Quellcode kopiert (Version ${APP_VERSION:-unbekannt}; Daten in ${DATA_DIR} und ${ENV_FILE} bleiben erhalten)."

echo ">>> Abhängigkeiten installieren (npm ci) ..."
cd "$NEW_CODE"
if ! npm ci --no-audit --no-fund --loglevel=error; then
  echo "    npm ci fehlgeschlagen – versuche npm install ..."
  npm install --no-audit --no-fund --loglevel=error
fi
echo ">>> Frontend bauen (npm run build) ..."
npm run build
if [[ ! -f "${NEW_CODE}/dist/web/index.html" ]]; then
  die "Frontend-Build fehlgeschlagen: ${NEW_CODE}/dist/web/index.html fehlt (alter Stand bleibt aktiv)."
fi
echo ">>> Mobile-Fix, PWA-Assets (Manifest, Icons, Service Worker) und Offline-Banner einbetten ..."
BUILD_ID="$(date -u +%Y%m%d%H%M%S)-${APP_VERSION:-0.0.0}"
inject_enhancements "${NEW_CODE}/dist/web" "$BUILD_ID"
echo ">>> Produktions-Abhängigkeiten behalten (npm prune --omit=dev) ..."
npm prune --omit=dev --no-audit --no-fund --loglevel=error >/dev/null 2>&1 || true
echo "    Build fertig: $(find "${NEW_CODE}/dist/web" -type f 2>/dev/null | wc -l | tr -d ' ') Dateien in dist/web."

echo ">>> Dienstbenutzer, Datenverzeichnis, Konfiguration ..."
if ! id -u "$APP_USER" &>/dev/null; then
  useradd --system --home-dir "$DATA_DIR" --no-create-home --shell /usr/sbin/nologin "$APP_USER"
fi
mkdir -p "$DATA_DIR" "$FILES_DIR"
if [[ ! -f "$ENV_FILE" ]]; then
  DATA_KEY="$(openssl rand -base64 32)"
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
  chmod 600 "$ENV_FILE"
  echo "    Konfiguration neu geschrieben: ${ENV_FILE}"
else
  # Update/Re-Run: bestehende .env (DATA_KEY, DB-Passwort, eigene Einstellungen) bleibt erhalten.
  grep -q '^DATA_KEY=.' "$ENV_FILE" || die "Bestehende ${ENV_FILE} hat keinen DATA_KEY – bitte prüfen."
  OLD_PUBLIC_URL=$(sed -n 's/^PUBLIC_URL=//p' "$ENV_FILE" | head -n1 || true)
  if [[ "$OLD_PUBLIC_URL" != "$PUBLIC_URL" ]]; then
    # Automatisch aus der CT-IP erzeugte PUBLIC_URL bei IP-Wechsel nachziehen; eigene Domain nur auf --public-url.
    if [[ "$PUBLIC_URL_EXPLICIT" == "1" ]] || [[ "$OLD_PUBLIC_URL" =~ ^http://[0-9]{1,3}(\.[0-9]{1,3}){3}:[0-9]+$ ]]; then
      PUBLIC_URL="$PUBLIC_URL" awk '
        BEGIN { done=0; url=ENVIRON["PUBLIC_URL"] }
        /^PUBLIC_URL=/ { print "PUBLIC_URL=" url; done=1; next }
        { print }
        END { if (!done) print "PUBLIC_URL=" url }
      ' "$ENV_FILE" > "${ENV_FILE}.tmp"
      mv "${ENV_FILE}.tmp" "$ENV_FILE"
      echo "    PUBLIC_URL aktualisiert: ${PUBLIC_URL}"
    fi
  fi
  echo "    Konfiguration bleibt erhalten: ${ENV_FILE}"
fi

echo ">>> Dienst kurz stoppen und neuen Stand aktivieren ..."
systemctl stop "$SERVICE_NAME" >/dev/null 2>&1 || true
rm -rf "$OLD_CODE"
if [[ -d "$APP_CODE" ]]; then mv "$APP_CODE" "$OLD_CODE"; fi
mv "$NEW_CODE" "$APP_CODE"
ROLLBACK_ARMED=""
if [[ -f "${OLD_CODE}/dist/web/index.html" ]]; then ROLLBACK_ARMED="1"; fi

chown -R root:root "$APP_CODE"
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
  if [[ "${ROLLBACK_ARMED:-}" == "1" && -d "$OLD_CODE" ]]; then
    echo ">>> Healthcheck fehlgeschlagen – vorheriger Stand wird wiederhergestellt ..." >&2
    rm -rf "$APP_CODE"
    mv "$OLD_CODE" "$APP_CODE"
    systemctl restart "$SERVICE_NAME" >/dev/null 2>&1 || true
    die "openverein antwortet nach Update nicht auf Port ${PORT}. Vorheriger Stand wurde wiederhergestellt."
  fi
  die "openverein antwortet nach Start nicht auf Port ${PORT}. Debug: pct exec <id> -- journalctl -u ${SERVICE_NAME} -e"
fi
rm -rf "$OLD_CODE"
echo "${APP_VERSION:-unbekannt}" > "${APP_DIR}/.version"
chown root:root "${APP_DIR}/.version"
echo ">>> Healthcheck OK (HTTP 200 auf /api/v1/health). Version ${APP_VERSION:-unbekannt}."

rm -rf /tmp/openverein-src /tmp/openverein.tar.gz /tmp/nodesource-setup.sh /tmp/node.tar.xz
echo ">>> Setup abgeschlossen."
INNEREOF
}

run_inner_setup() {
  CURRENT_STAGE="App-Installation"
  local ct_id="$1" host_dns="" public_url="" explicit="0"
  header "⚙️  Installiere OpenVerein im Container ${ct_id}"
  host_dns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null \
             | awk '{print $2}' | grep -v '^127\.' | head -n1 || true)
  if [[ -z "$host_dns" ]]; then host_dns="1.1.1.1"; fi
  if [[ -n "$CT_PUBLIC_URL" ]]; then
    public_url="${CT_PUBLIC_URL%/}"
    explicit="1"
  else
    public_url="http://${CT_IP_ADDR}:${APP_PORT}"
  fi
  write_inner_script
  pct push "$ct_id" "$TMP_DIR/setup-inner.sh" /root/setup-inner.sh
  # Variablen via env in den Container (kein Expansion-Heredoc → keine Escaping-Gruben).
  # set -o pipefail: ein Crash im Inner-Script darf nicht durch `tee` maskiert werden.
  # stdin </dev/null: pct exec ohne TTY darf nie auf Eingaben warten.
  pct exec "$ct_id" -- env PORT="$APP_PORT" HOST_DNS="$host_dns" \
      SOURCE_TARBALL_URL="$SOURCE_TARBALL_URL" PUBLIC_URL="$public_url" \
      PUBLIC_URL_EXPLICIT="$explicit" SMTP_URL="$CT_SMTP_URL" MAIL_FROM="$CT_MAIL_FROM" \
      TZ_NAME="$TZ_NAME" NODE_MIN_MAJOR="$NODE_MIN_MAJOR" PG_MAJOR="$PG_MAJOR" \
      DEBUG_TRACE="$DEBUG_TRACE" \
      bash -c 'set -o pipefail; bash /root/setup-inner.sh 2>&1 | tee /var/log/openverein-setup.log' < /dev/null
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
  local ct_id="$1" tries=0 code="" ct_ip="" host_code="" diag=""
  local html="" asset="" asset_info="" asset_code="" asset_ct="" pwa_path="" root_info="" root_code="" root_ct=""

  header "✅ Verifikation"

  while true; do
    if pct exec "$ct_id" -- systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
      ok "Service ${SERVICE_NAME} läuft (Web/API auf Port ${APP_PORT})"
      break
    fi
    tries=$((tries + 1))
    if (( tries >= 120 )); then
      diag=$(pct exec "$ct_id" -- sh -c "journalctl -u ${SERVICE_NAME} -n 100 --no-pager 2>/dev/null || true" 2>/dev/null || true)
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
          journalctl -u ${SERVICE_NAME} --no-pager 2>/dev/null | tail -n 20 || true" 2>/dev/null || true)
      die "Web-UI/API antwortet nicht (letzter HTTP-Code: ${code:-unbekannt}) auf Port ${APP_PORT}.

${diag}
  Debug: pct exec ${ct_id} -- journalctl -u ${SERVICE_NAME} -e"
    fi
    sleep 1
  done

  # SPA-HTML, JS-Asset und PWA-Bausteine im Container strikt prüfen (Content-Type + 200).
  html=$(pct exec "$ct_id" -- curl -fsS --max-time 5 "http://127.0.0.1:${APP_PORT}/" 2>/dev/null || true)
  if [[ "$html" != *'id="root"'* ]]; then
    die "SPA-HTML unvollständig (kein <div id=\"root\">) – Static-Auslieferung prüfen."
  fi
  asset=$(sed -n 's/.*src="\(\/assets\/[^"]*\.js\)".*/\1/p' <<< "$html" | head -n1 || true)
  if [[ -z "$asset" ]]; then
    die "Kein JS-Asset in index.html gefunden – Build unvollständig."
  fi
  asset_info=$(pct exec "$ct_id" -- curl -s -o /dev/null -w '%{http_code} %{content_type}' --max-time 5 \
      "http://127.0.0.1:${APP_PORT}${asset}" 2>/dev/null || true)
  asset_code="${asset_info%% *}"
  asset_ct="${asset_info#* }"
  if [[ "$asset_code" == "200" && "$asset_ct" == *javascript* ]]; then
    ok "SPA + JS-Asset im Container ok (${asset}, HTTP 200, ${asset_ct})"
  else
    die "JS-Asset ${asset} nicht korrekt ausgeliefert (HTTP ${asset_code:-000}, Content-Type ${asset_ct:-?})."
  fi
  for pwa_path in /manifest.webmanifest /sw.js /icons/icon-192.png /icons/icon-512.png /icons/icon-maskable-512.png /icons/apple-touch-icon-180.png; do
    if ! pct exec "$ct_id" -- curl -fsS -o /dev/null --max-time 5 "http://127.0.0.1:${APP_PORT}${pwa_path}" 2>/dev/null; then
      die "PWA-Datei ${pwa_path} wird im Container nicht ausgeliefert (HTTP-Fehler)."
    fi
  done
  ok "PWA-Bausteine erreichbar (manifest.webmanifest, sw.js, 4 Icons)"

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
    root_info=$(curl -s -o /dev/null -w '%{http_code} %{content_type}' --max-time 5 \
                "http://${ct_ip}:${APP_PORT}/" || true)
    root_code="${root_info%% *}"
    root_ct="${root_info#* }"
    if [[ "$root_code" == "200" && "$root_ct" == text/html* ]]; then
      ok "Web-UI liefert SPA aus (GET / = HTTP 200, ${root_ct})"
    else
      warn "Web-UI / lieferte HTTP ${root_code:-000} (Content-Type ${root_ct:-?}; erwartet 200 text/html)."
    fi
    if curl -fsS -o /dev/null --max-time 5 "http://${ct_ip}:${APP_PORT}/manifest.webmanifest"; then
      ok "PWA-Manifest vom Host erreichbar (/manifest.webmanifest)"
    else
      warn "PWA-Manifest vom Host nicht erreichbar (/manifest.webmanifest)."
    fi
  fi
}

# ── Zusammenfassung ────────────────────────────────────────────────────────
print_summary() {
  header "🤝  OpenVerein ist bereit!"

  local ct_ip="" installed_version="" storage_info="" cfg=""
  local cfg_cores="" cfg_mem="" cfg_swap="" rootfs_val="" cfg_disk=""
  local real_cores="" real_mem="" real_swap="" real_disk=""
  ct_ip=$(get_ct_ip "$CT_ID")
  if [[ -z "$ct_ip" ]]; then ct_ip="<IP-ADRESSE>"; fi
  installed_version=$(get_installed_version "$CT_ID" || true)
  if [[ -z "$installed_version" ]]; then installed_version="unbekannt"; fi
  # Echte Werte aus pct config lesen (nicht nur die Eingabevariablen).
  cfg=$(pct config "$CT_ID" 2>/dev/null || true)
  cfg_cores=$(awk -F': ' '/^cores:/ {print $2; exit}' <<< "$cfg" || true)
  cfg_mem=$(awk -F': ' '/^memory:/ {print $2; exit}' <<< "$cfg" || true)
  cfg_swap=$(awk -F': ' '/^swap:/ {print $2; exit}' <<< "$cfg" || true)
  rootfs_val=$(awk -F': ' '/^rootfs:/ {print $2; exit}' <<< "$cfg" || true)
  storage_info="${rootfs_val%%:*}"
  if [[ -z "$storage_info" || "$storage_info" == "$rootfs_val" ]]; then storage_info="$CT_STORAGE"; fi
  if [[ "$rootfs_val" =~ size=([0-9]+[GM]) ]]; then cfg_disk="${BASH_REMATCH[1]}"; fi
  real_cores="${cfg_cores:-$CT_CORES}"
  real_mem="${cfg_mem:-$CT_MEMORY}"
  real_swap="${cfg_swap:-$CT_SWAP}"
  real_disk="${cfg_disk:-${CT_ROOTFS}G}"

  echo ""
  echo -e "  ${GN}${BOLD}════════════════════════════════════════════════════════════${CL}"
  echo -e "  ${GN}  🌐 Web-UI:      http://${ct_ip}:${APP_PORT}${CL}"
  echo -e "  ${GN}  🔌 Health:      http://${ct_ip}:${APP_PORT}${HEALTH_PATH}${CL}"
  echo -e "  ${GN}  📚 API-Doku:    http://${ct_ip}:${APP_PORT}/api/docs${CL}"
  echo -e "  ${GN}  🐚 Terminal:    pct enter ${CT_ID}${CL}"
  if [[ -n "$CT_PASSWORD" ]]; then
    # Passwort einmal auf dem echten Terminal (FD 3) ausgeben – nicht in die Logdatei (tee).
    if { true >&3; } 2>/dev/null; then
      printf '  %s  🔑 Root-PW:     %s%s\n' "$GN" "$CT_PASSWORD" "$CL" >&3
    else
      printf '  %s  🔑 Root-PW:     %s%s\n' "$GN" "$CT_PASSWORD" "$CL"
    fi
  fi
  echo -e "  ${GN}  📦 OpenVerein:  v${installed_version} (${UPSTREAM_REPO}, AGPL-3.0)${CL}"
  echo -e "  ${GN}  📊 Ressourcen:  ${real_cores} vCPU, ${real_mem} MB RAM, ${real_swap} MB Swap, ${real_disk} Disk (${storage_info})${CL}"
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
  echo "  5. PWA: Manifest + Icons gehen im LAN; Service Worker/Offline/Install-Prompt nur über HTTPS"
  echo "     (README: Produktiv nutzen – Schritt für Schritt)."
  echo ""
  echo -e "  ${CY}Nützliche Befehle (exakt kopierbar):${CL}"
  echo "  Status:    ${ONE_LINER} -- --status"
  echo "  Update:    ${ONE_LINER} -- --update"
  echo "  Deinstall: ${ONE_LINER} -- --uninstall"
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
      if (( NON_INTERACTIVE == 0 )) && [[ "$ASSUME_YES" != "true" ]] && [[ -t 0 ]]; then
        if ask_yes_no "Container ${existing} (${CT_HOSTNAME}) existiert bereits – Update von ${APP_NAME} durchführen?" "j"; then
          CT_ID="$existing"
          do_update
          return 0
        fi
      fi
      die "Container ${existing} mit Hostname '${CT_HOSTNAME}' existiert bereits.
  Update:         ${ONE_LINER} -- --update
  Neu aufsetzen:  ${ONE_LINER} -- --force"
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
  set_ct_password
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
  Erzwingen: ${ONE_LINER} -- --uninstall --yes"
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
setup_logging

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
