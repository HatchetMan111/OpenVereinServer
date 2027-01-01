#!/usr/bin/env bash
# =============================================================================
#  🧪 OpenVerein-Proxmox – Mock-Harness
#  Testet install/openverein.sh End-to-End gegen eine gemockte Proxmox-Umgebung:
#   - `unshare -rm` mappt den Harness-User auf root (EUID-Prüfung des Scripts)
#   - pct/qm/pveam/pvesm/pvesh/curl/sleep/uname als Mocks (Fakebin), echte
#     Binaries per Symlink (env -i, um Profil-Funktionen wie grep→ugrep zu meiden)
#   - Getestet: --help, Argument-Validierung, Install (Happy Path, Storage-Wahl
#     inkl. Thin-Reserve, arch-bewusste Template-Auswahl, In-Container-Setup-
#     env, Health-Verifikation, Summary), explizite Optionen, Idempotenz,
#     --force, --update (inkl. Port-Erhalt), --status, --uninstall, DNS-Fallback,
#     Fehlerkette, belegte IDs, Host-nicht-erreichbar-Warnung.
#  Usage: bash harness/run.sh [-v]   (Exit 0 = alle Cases grün)
# =============================================================================
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
INSTALLER="$REPO_ROOT/install/openverein.sh"
[[ -f "$INSTALLER" ]] || { echo "✘ Installer fehlt: $INSTALLER"; exit 1; }

WORK_DIR="$(mktemp -d /tmp/openverein-harness.XXXXXX)"
KEEP="${HARNESS_KEEP:-0}"
cleanup() {
  if [[ "$KEEP" == "1" ]]; then echo "(Behalten: $WORK_DIR)"; else rm -rf "$WORK_DIR"; fi
}
trap cleanup EXIT

STATE="$WORK_DIR/state"
HOSTBIN="$WORK_DIR/bin-host"
mkdir -p "$STATE" "$HOSTBIN"
export MOCK_STATE_DIR="$STATE"
export REPO_ROOT

PASS=0; FAIL=0; CUR=""; OUT=""; RC=0; CASE_DIR=""

pass() { PASS=$((PASS+1)); echo "  ✔ $CUR – $1"; return 0; }
fail() { FAIL=$((FAIL+1)); echo "  ✘ $CUR – $1"; [[ -n "${2:-}" ]] && echo "      ↳ $2"; return 0; }
t() { CUR="$1"; CASE_DIR=$(mktemp -d "$WORK_DIR/case.XXXXXX"); echo "→ $CUR"; }

# ── Echte Binaries in die Fakebin verlinken ─────────────────────────────────
realbin() { env -i /bin/sh -c "command -v $1" || { echo "✘ real binary fehlt: $1" >&2; exit 1; }; }
link_real() {
  local dest="$1"; shift
  local b
  for b in "$@"; do ln -sf "$(realbin "$b")" "$dest/$b"; done
}
link_real "$HOSTBIN" bash sh env awk sed grep cut head tail tr od mktemp tee openssl \
  seq cat mv cp rm mkdir chmod dirname basename sort uniq readlink date printf ls touch stat wc install \
  base64 find

# ── Mock-Binaries ───────────────────────────────────────────────────────────
cat > "$WORK_DIR/mock-sleep" <<'MOCK'
#!/usr/bin/env bash
exit 0
MOCK
chmod +x "$WORK_DIR/mock-sleep"
ln -sf "$WORK_DIR/mock-sleep" "$HOSTBIN/sleep"

cat > "$WORK_DIR/mock-uname" <<'MOCK'
#!/usr/bin/env bash
STATE="${MOCK_STATE_DIR:?}"
if [[ "${1:-}" == "-m" ]]; then
  cat "$STATE/arch" 2>/dev/null || echo "x86_64"
else
  echo "Linux"
fi
MOCK
chmod +x "$WORK_DIR/mock-uname"
ln -sf "$WORK_DIR/mock-uname" "$HOSTBIN/uname"

cat > "$WORK_DIR/mock-pct" <<'MOCK'
#!/usr/bin/env bash
set -u
STATE="${MOCK_STATE_DIR:?}"
mkdir -p "$STATE"
cmd="${1:-}"; shift || true
printf 'pct %s %s\n' "$cmd" "$*" >> "$STATE/calls.log"

case "$cmd" in
  list)
    echo "VMID       Status     Lock         Name"
    echo "--------------------------------------------"
    cat "$STATE/list.txt" 2>/dev/null || true
    ;;
  status)
    id="${1:-}"
    if [[ -f "$STATE/$id.status" ]]; then
      printf 'status: %s\n' "$(cat "$STATE/$id.status")"
      exit 0
    fi
    if grep -q "^$id " "$STATE/list.txt" 2>/dev/null; then
      echo "status: running"
      exit 0
    fi
    exit 255
    ;;
  create)
    id="${1:-}"; shift || true
    hostname="openverein"; rootfs=""; cores=2; memory=2048; swap=1024
    unpriv=0; features=""; desc=""
    args=("$@")
    for ((i = 0; i < ${#args[@]}; i++)); do
      case "${args[$i]}" in
        --hostname) hostname="${args[$((i + 1))]:-}" ;;
        --rootfs)   rootfs="${args[$((i + 1))]:-}" ;;
        --cores)    cores="${args[$((i + 1))]:-}" ;;
        --memory)   memory="${args[$((i + 1))]:-}" ;;
        --swap)     swap="${args[$((i + 1))]:-}" ;;
        --unprivileged) unpriv="${args[$((i + 1))]:-}" ;;
        --features) features="${args[$((i + 1))]:-}" ;;
        --description) desc="${args[$((i + 1))]:-}" ;;
      esac
    done
    if [[ -f "$STATE/create_fail" ]]; then echo "mock: pct create absichtlich fehlgeschlagen" >&2; exit 1; fi
    echo "running" > "$STATE/$id.status"
    echo "10.120.5.$((id % 250 + 1))" > "$STATE/$id.ip"
    echo "$id running - $hostname" >> "$STATE/list.txt"
    printf '%s\n' "$rootfs" > "$STATE/$id.rootfs"
    # PVE-9-Verhalten nachbilden: --onboot aus `pct create` wird ignoriert (onboot: 0).
    {
      echo "hostname: $hostname"
      echo "cores: $cores"
      echo "memory: $memory"
      echo "swap: $swap"
      echo "rootfs: ${rootfs%%:*}:vm-${id}-disk-0,size=${rootfs##*:}G"
      echo "onboot: 0"
      echo "unprivileged: $unpriv"
      echo "features: $features"
      echo "description: $desc"
      echo "net0: name=eth0"
    } > "$STATE/$id.config"
    ;;
  set)
    id="${1:-}"; shift || true
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --onboot)
          if [[ -f "$STATE/onboot_ignore" ]]; then
            shift 2
            continue
          fi
          if [[ -f "$STATE/$id.config" ]]; then
            sed -i "s/^onboot:.*/onboot: ${2:-}/" "$STATE/$id.config"
          else
            printf '%s\n' "${2:-}" > "$STATE/$id.onboot"
          fi
          shift 2
          ;;
        *) shift ;;
      esac
    done
    ;;
  start)
    id="${1:-}"
    echo "running" > "$STATE/$id.status"
    sed -i "s/^\($id\) stopped /\1 running /" "$STATE/list.txt" 2>/dev/null || true
    ;;
  stop)
    id="${1:-}"
    echo "stopped" > "$STATE/$id.status"
    sed -i "s/^\($id\) running /\1 stopped /" "$STATE/list.txt" 2>/dev/null || true
    ;;
  destroy)
    id="${1:-}"
    if [[ -f "$STATE/destroy_fail" ]]; then exit 1; fi
    sed -i "/^$id /d" "$STATE/list.txt" 2>/dev/null || true
    rm -f "$STATE/$id.status" "$STATE/$id.ip" "$STATE/$id.service-active" \
          "$STATE/$id.env" "$STATE/$id.version" "$STATE/$id.rootfs" \
          "$STATE/$id.static" "$STATE/$id.inner-env" "$STATE/$id.config" \
          "$STATE/$id.rootpw" "$STATE/$id.onboot"
    ;;
  push)
    src="${2:-}"; dst="${3:-}"
    mkdir -p "$STATE/pushed"
    cp "$src" "$STATE/pushed/$(basename "$dst")"
    ;;
  config)
    id="${1:-}"
    if [[ -f "$STATE/$id.config" ]]; then
      cat "$STATE/$id.config"
    else
      echo "rootfs: $(cat "$STATE/$id.rootfs" 2>/dev/null || echo 'local-lvm:8')"
      [[ -f "$STATE/$id.onboot" ]] && echo "onboot: $(cat "$STATE/$id.onboot")"
    fi
    ;;
  exec)
    id="${1:-}"; shift || true
    if [[ "${1:-}" == "--" ]]; then shift; fi
    if [[ "${1:-}" == "env" ]]; then
      shift
      while [[ $# -gt 0 && "$1" == *=* ]]; do export "$1"; shift; done
    fi
    cmd2="${1:-}"; shift || true
    case "$cmd2" in
      hostname)
        if [[ -f "$STATE/no_hostname_ip" ]]; then exit 0; fi
        cat "$STATE/$id.ip" 2>/dev/null || echo "10.120.5.$((id % 250 + 1))"
        ;;
      getent)
        if [[ -f "$STATE/dns-broken" && ! -f "$STATE/dns-fixed" ]]; then exit 2; fi
        exit 0
        ;;
      bash)
        script="${2:-}"
        if [[ "$script" == *"setup-inner.sh"* ]]; then
          if [[ -f "$STATE/setup_fail" ]]; then echo "mock: setup-inner.sh fehlgeschlagen" >&2; exit 1; fi
          if [[ -f "$STATE/no_static" ]]; then rm -f "$STATE/$id.static"; else touch "$STATE/$id.static"; fi
          echo "0.2.0" > "$STATE/$id.version"
          {
            echo "PORT=${PORT:-}"
            echo "HOST_DNS=${HOST_DNS:-}"
            echo "SOURCE_TARBALL_URL=${SOURCE_TARBALL_URL:-}"
            echo "PUBLIC_URL=${PUBLIC_URL:-}"
            echo "PUBLIC_URL_EXPLICIT=${PUBLIC_URL_EXPLICIT:-}"
            echo "SMTP_URL=${SMTP_URL:-}"
            echo "MAIL_FROM=${MAIL_FROM:-}"
            echo "TZ_NAME=${TZ_NAME:-}"
            echo "NODE_MIN_MAJOR=${NODE_MIN_MAJOR:-}"
            echo "PG_MAJOR=${PG_MAJOR:-}"
            echo "DEBUG_TRACE=${DEBUG_TRACE:-}"
          } > "$STATE/$id.inner-env"
          {
            echo "PORT=${PORT:-3300}"
            echo "PUBLIC_URL=${PUBLIC_URL:-}"
            printf 'MAIL_FROM="%s"\n' "${MAIL_FROM:-}"
          } > "$STATE/$id.env"
          touch "$STATE/$id.service-active"
          echo "mock: setup-inner.sh ausgeführt (Port ${PORT:-?}, TZ ${TZ_NAME:-?}, Quelle ${SOURCE_TARBALL_URL:-?})"
          exit 0
        fi
        if [[ "$script" == *"dhclient-enter-hooks"* ]]; then exit 0; fi
        exit 0
        ;;
      sh)
        script="${2:-}"
        if [[ "$script" == *"nameserver"* && "$script" == *"resolv.conf"* ]]; then
          touch "$STATE/dns-fixed"
          exit 0
        fi
        if [[ "$script" == *".env"* ]]; then
          cat "$STATE/$id.env" 2>/dev/null || true
          exit 0
        fi
        if [[ "$script" == *".version"* ]]; then
          cat "$STATE/$id.version" 2>/dev/null || true
          exit 0
        fi
        if [[ "$script" == *"du -sh"* ]]; then
          echo "512K"
          exit 0
        fi
        if [[ "$script" == *"journalctl"* || "$script" == *"ss -tlnp"* ]]; then
          echo "mock: keine Listener/Logs"
          exit 0
        fi
        echo "mock sh"
        ;;
      chpasswd)
        pw="$(cat 2>/dev/null || true)"
        printf '%s\n' "${pw#root:}" > "$STATE/$id.rootpw"
        exit 0
        ;;
      systemctl)
        sub="${1:-}"
        if [[ "$sub" == "is-active" ]]; then
          quiet=0
          for a in "$@"; do [[ "$a" == "--quiet" ]] && quiet=1; done
          if [[ -f "$STATE/$id.service-active" ]]; then
            [[ "$quiet" == "0" ]] && echo "active"
            exit 0
          fi
          [[ "$quiet" == "0" ]] && echo "inactive"
          exit 3
        fi
        echo "mock systemctl $*"
        ;;
      test)
        if [[ "$*" == *"frontend/dist/index.html"* || "$*" == *"dist/web/index.html"* ]]; then
          if [[ -f "$STATE/no_static" || ! -f "$STATE/$id.static" ]]; then exit 1; fi
          exit 0
        fi
        exit 0
        ;;
      curl)
        if [[ "$*" == *"%{http_code} %{content_type}"* ]]; then
          if [[ -f "$STATE/health_fail" ]]; then
            echo "000 "
          elif [[ "$*" == *"/assets/"* ]]; then
            echo "200 text/javascript; charset=utf-8"
          elif [[ "${*: -1}" =~ ^http://127\.0\.0\.1:[0-9]+/$ ]]; then
            echo "200 text/html; charset=utf-8"
          else
            echo "200 application/octet-stream"
          fi
          exit 0
        fi
        if [[ "$*" == *"%{http_code}"* ]]; then
          if [[ -f "$STATE/health_fail" ]]; then echo "000"; else echo "200"; fi
          exit 0
        fi
        if [[ "${*: -1}" =~ ^http://127\.0\.0\.1:[0-9]+/$ ]]; then
          echo '<!doctype html><html><head><title>OpenVerein</title></head><body><div id="root"></div><script type="module" src="/assets/index-test.js"></script></body></html>'
        fi
        exit 0
        ;;
      journalctl)
        echo "mock journalctl: keine Einträge"
        ;;
      *)
        echo "mock pct exec($id): $cmd2 $*"
        ;;
    esac
    ;;
  *)
    echo "mock pct: $cmd $*"
    ;;
esac
exit 0
MOCK
chmod +x "$WORK_DIR/mock-pct"
ln -sf "$WORK_DIR/mock-pct" "$HOSTBIN/pct"

cat > "$WORK_DIR/mock-qm" <<'MOCK'
#!/usr/bin/env bash
set -u
STATE="${MOCK_STATE_DIR:?}"
cmd="${1:-}"; shift || true
printf 'qm %s %s\n' "$cmd" "$*" >> "$STATE/calls.log"
case "$cmd" in
  status)
    id="${1:-}"
    if grep -q "^$id " "$STATE/qm-list.txt" 2>/dev/null; then echo "status: stopped"; exit 0; fi
    exit 255
    ;;
  list)
    echo "      VMID NAME                 STATUS     MEM(MB)    BOOTDISK(GB) PID"
    cat "$STATE/qm-list.txt" 2>/dev/null || true
    ;;
esac
exit 0
MOCK
chmod +x "$WORK_DIR/mock-qm"
ln -sf "$WORK_DIR/mock-qm" "$HOSTBIN/qm"

cat > "$WORK_DIR/mock-pveam" <<'MOCK'
#!/usr/bin/env bash
set -u
STATE="${MOCK_STATE_DIR:?}"
printf 'pveam %s\n' "$*" >> "$STATE/calls.log"
case "${1:-}" in
  list)
    cat "$STATE/templates.list" 2>/dev/null || true
    ;;
  available)
    if [[ -f "$STATE/templates.avail" ]]; then
      while IFS= read -r tpl; do
        [[ -n "$tpl" ]] && printf 'system  %s\n' "$tpl"
      done < "$STATE/templates.avail"
    fi
    ;;
  update)
    exit 0
    ;;
  download)
    tpl="${3:-}"
    if [[ -n "$tpl" ]]; then
      grep -qF "$tpl" "$STATE/templates.list" 2>/dev/null || echo "local:vztmpl/$tpl" >> "$STATE/templates.list"
    fi
    ;;
esac
exit 0
MOCK
chmod +x "$WORK_DIR/mock-pveam"
ln -sf "$WORK_DIR/mock-pveam" "$HOSTBIN/pveam"

cat > "$WORK_DIR/mock-pvesm" <<'MOCK'
#!/usr/bin/env bash
set -u
STATE="${MOCK_STATE_DIR:?}"
printf 'pvesm %s\n' "$*" >> "$STATE/calls.log"
if [[ "${1:-}" == "status" ]]; then
  cat "$STATE/storage.status" 2>/dev/null || true
fi
exit 0
MOCK
chmod +x "$WORK_DIR/mock-pvesm"
ln -sf "$WORK_DIR/mock-pvesm" "$HOSTBIN/pvesm"

cat > "$WORK_DIR/mock-pvesh" <<'MOCK'
#!/usr/bin/env bash
set -u
STATE="${MOCK_STATE_DIR:?}"
printf 'pvesh %s\n' "$*" >> "$STATE/calls.log"
if [[ "$*" == *"nextid"* ]]; then
  id="$(cat "$STATE/nextid" 2>/dev/null || echo 125)"
  printf '"%s"\n' "$id"
fi
exit 0
MOCK
chmod +x "$WORK_DIR/mock-pvesh"
ln -sf "$WORK_DIR/mock-pvesh" "$HOSTBIN/pvesh"

cat > "$WORK_DIR/mock-curl" <<'MOCK'
#!/usr/bin/env bash
set -u
STATE="${MOCK_STATE_DIR:?}"
printf 'curl %s\n' "$*" >> "$STATE/calls.log"
if [[ "$*" == *"%{http_code} %{content_type}"* ]]; then
  if [[ -f "$STATE/host_curl_fail" || -f "$STATE/health_fail" ]]; then
    echo "000 text/plain"
  elif [[ "$*" == *"/api/v1/health"* ]]; then
    echo "200 application/json"
  else
    echo "200 text/html; charset=utf-8"
  fi
  exit 0
fi
if [[ "$*" == *"%{http_code}"* ]]; then
  if [[ -f "$STATE/host_curl_fail" || -f "$STATE/health_fail" ]]; then echo "000"; else echo "200"; fi
  exit 0
fi
if [[ "$*" == *"manifest.webmanifest"* && ( -f "$STATE/host_curl_fail" || -f "$STATE/health_fail" ) ]]; then
  exit 22
fi
out=""; prev=""
for a in "$@"; do
  if [[ "$prev" == "-o" ]]; then out="$a"; fi
  prev="$a"
done
if [[ -n "$out" && "$out" != "/dev/null" ]]; then
  echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAItestkey test@example" > "$out"
fi
exit 0
MOCK
chmod +x "$WORK_DIR/mock-curl"
ln -sf "$WORK_DIR/mock-curl" "$HOSTBIN/curl"

# Root simulieren (unshare -rm), PATH mit den Mocks voranstellen.
export PATH="$HOSTBIN:$PATH"
if [[ "$(id -u)" -ne 0 ]] && command -v unshare >/dev/null 2>&1 && unshare -rm true 2>/dev/null; then
  RUN_PREFIX=(unshare -rm bash "$INSTALLER")
else
  RUN_PREFIX=(bash "$INSTALLER")
fi

# ── Zustand & Assertions ────────────────────────────────────────────────────
default_storage_status() {
  cat > "$STATE/storage.status" <<'EOF'
Name             Type     Status           Total (KiB)      Used (KiB) Available (KiB)        %
local            dir      active        71126168        44282552        23184864   62.26%
local-lvm        lvmthin  active       165195776       152607857        12587918   92.38%
EOF
}

reset_state() {
  rm -rf "$STATE"
  mkdir -p "$STATE"
  : > "$STATE/install.log"
  : > "$STATE/list.txt"
  : > "$STATE/qm-list.txt"
  : > "$STATE/calls.log"
  : > "$STATE/templates.list"
  printf 'debian-12-standard_12.12-1_amd64.tar.zst\ndebian-13-standard_13.2-1_amd64.tar.zst\n' > "$STATE/templates.avail"
  default_storage_status
  echo "x86_64" > "$STATE/arch"
  echo "125" > "$STATE/nextid"
}

run() {
  OUT="$CASE_DIR/out-$RANDOM.log"
  set +e
  LOG_FILE="$STATE/install.log" "${RUN_PREFIX[@]}" "$@" >"$OUT" 2>&1 </dev/null
  RC=$?
  set -e
}

assert_exit() {
  if [[ "$RC" == "$1" ]]; then pass "exit=$RC"; else fail "exit=$RC (erwartet $1)"; fi
}
assert_nonzero() {
  if [[ "$RC" != "0" ]]; then pass "exit=$RC (≠0)"; else fail "exit=0 (Fehler erwartet)"; fi
}
assert_out() {
  if /bin/grep -qF -- "$1" "$OUT" 2>/dev/null; then pass "Ausgabe enthält: $1"; else fail "Ausgabe enthält NICHT: $1"; fi
}
assert_oregex() {
  if /bin/grep -qE -- "$1" "$OUT" 2>/dev/null; then pass "Ausgabe matcht: $1"; else fail "Ausgabe matcht NICHT: $1"; fi
}
assert_no_out() {
  if /bin/grep -qF -- "$1" "$OUT" 2>/dev/null; then fail "Ausgabe enthält (sollte nicht): $1"; else pass "Ausgabe enthält nicht: $1"; fi
}
assert_calls() {
  local want="$1" needle="$2" got=0
  got=$(/bin/grep -cF -- "$needle" "$STATE/calls.log" 2>/dev/null || true)
  if (( got >= want )); then pass "Calls ≥${want}: ${needle} (ist ${got})"; else fail "Calls <${want}: ${needle} (ist ${got})"; fi
}
assert_no_calls() {
  local needle="$1" got=0
  got=$(/bin/grep -cF -- "$needle" "$STATE/calls.log" 2>/dev/null || true)
  if (( got == 0 )); then pass "keine Calls: ${needle}"; else fail "Calls vorhanden (sollte 0): ${needle} (ist ${got})"; fi
}
assert_file() {
  if [[ -f "$1" ]]; then pass "Datei: ${1#"$WORK_DIR"/}"; else fail "Datei fehlt: ${1#"$WORK_DIR"/}"; fi
}
assert_fcontains() {
  if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then pass "$(basename "$1") enthält: $2"; else fail "$(basename "$1") enthält NICHT: $2"; fi
}
assert_fno() {
  if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then fail "$(basename "$1") enthält (sollte nicht): $2"; else pass "$(basename "$1") enthält nicht: $2"; fi
}

# ══════════════════════════ A. Hilfe & Validierung ══════════════════════════
t "A1 --help"
reset_state
run --help
assert_exit 0
assert_out "OpenVerein – Proxmox-VE-Installer"
assert_out "--update"
assert_out "--non-interactive"
assert_out "--status"
assert_out "--uninstall"
assert_out "--smtp-url"
assert_out "--mail-from"
assert_out "--public-url"

t "A2 ungültiger Port"
reset_state
run --non-interactive --port 80
assert_nonzero
assert_out "Ungültiger Port"

t "A3 CT-ID nicht numerisch"
reset_state
run --non-interactive --id abc
assert_nonzero
assert_out "muss numerisch"

t "A4 ungültige statische IP"
reset_state
run --non-interactive --ip 192.168.1.500
assert_nonzero
assert_out "Ungültige statische IP"

t "A5 Gateway ohne IP"
reset_state
run --non-interactive --gateway 192.168.1.1
assert_nonzero
assert_out "erfordert eine statische IP"

t "A6 unbekannte Option"
reset_state
run --quatsch
assert_nonzero
assert_out "Unbekannte Option"

t "A7 Disk zu klein"
reset_state
run --non-interactive --rootfs 3
assert_nonzero
assert_out "Disk muss mindestens 4 GB"

t "A8 ungültiger Hostname"
reset_state
run --non-interactive --hostname "Open_Verein!"
assert_nonzero
assert_out "Ungültiger Hostname"

t "A9 ungültige Zeitzone"
reset_state
run --non-interactive --tz "Europe/Berlin;rm"
assert_nonzero
assert_out "Ungültige Zeitzone"

t "A10 ungültige SMTP-URL"
reset_state
run --non-interactive --smtp-url "ftp://mail.example.org"
assert_nonzero
assert_out "Ungültige SMTP-URL"

t "A11 ungültiger --mail-from"
reset_state
run --non-interactive --mail-from 'Bad "Quote" <x@y>'
assert_nonzero
assert_out "Ungültiger --mail-from-Wert"

t "A12 ungültige --public-url"
reset_state
run --non-interactive --public-url "verein.example.org"
assert_nonzero
assert_out "Ungültige --public-url"

t "A13 --update + --uninstall kombiniert"
reset_state
run --update --uninstall
assert_nonzero
assert_out "können nicht kombiniert werden"

# ══════════════════════════ B. Ohne Container ═══════════════════════════════
t "B1 --status ohne Container"
reset_state
run --status
assert_exit 0
assert_out "Kein Container mit Hostname"

t "B2 --uninstall ohne Container"
reset_state
run --uninstall --yes
assert_exit 0
assert_out "nichts zu tun"

t "B3 --update ohne Container"
reset_state
run --update --yes
assert_nonzero
assert_out "Kein Container mit Hostname"

# ══════════════════════════ C. Frischer Install (Happy Path) ════════════════
t "C1 frischer Install: Storage-Reserve, Template, Container, Inner-Env, Verifikation"
reset_state
run --non-interactive
assert_exit 0
assert_out "Storage automatisch gewählt: local"
assert_out "Hinweis: Kein Thin-Pool mit genug Platz/Reserve"
assert_calls 1 "pveam download local debian-13-standard_13.2-1_amd64.tar.zst"
assert_calls 1 "pct create 125 local:vztmpl/debian-13-standard_13.2-1_amd64.tar.zst"
assert_calls 1 "--hostname openverein"
assert_calls 1 "--cores 2"
assert_calls 1 "--memory 2048"
assert_calls 1 "--swap 1024"
assert_calls 1 "--rootfs local:8"
assert_calls 1 "--net0 name=eth0,bridge=vmbr0,ip=dhcp"
assert_calls 1 "--unprivileged 1"
assert_calls 1 "--features nesting=1,keyctl=1"
assert_calls 1 "--onboot 1"
assert_calls 1 "--start 1"
assert_no_calls "--password"
assert_calls 1 "pct set 125 --onboot 1"
assert_calls 1 "pct exec 125 -- chpasswd"
assert_file "$STATE/125.rootpw"
assert_fcontains "$STATE/125.config" "description: openverein - OpenVerein Vereinsverwaltung"
assert_fcontains "$STATE/125.config" "onboot: 1"
assert_fcontains "$STATE/125.inner-env" "PUBLIC_URL_EXPLICIT=0"
assert_no_calls "--ssh-public-keys"
assert_calls 1 "pct push 125"
assert_file "$STATE/pushed/setup-inner.sh"
assert_file "$STATE/125.inner-env"
assert_fcontains "$STATE/125.inner-env" "PORT=3300"
assert_fcontains "$STATE/125.inner-env" "PUBLIC_URL=http://10.120.5.126:3300"
assert_fcontains "$STATE/125.inner-env" "SMTP_URL=smtp://localhost:25"
assert_fcontains "$STATE/125.inner-env" "MAIL_FROM=OpenVerein <verein@example.org>"
assert_fcontains "$STATE/125.inner-env" "SOURCE_TARBALL_URL=https://codeload.github.com/KI-Klub-Werder-e-V/openverein/tar.gz/refs/heads/main"
assert_fcontains "$STATE/125.inner-env" "TZ_NAME=Europe/Berlin"
assert_fcontains "$STATE/125.inner-env" "NODE_MIN_MAJOR=24"
assert_fcontains "$STATE/125.inner-env" "PG_MAJOR=18"
assert_out "Container 125 erstellt und gestartet (onboot=1 verifiziert)"
assert_out "Root-Passwort für Container 125 gesetzt"
assert_out "Container-IP: 10.120.5.126"
assert_out "DNS im Container funktioniert"
assert_out "Service openverein läuft"
assert_out "Frontend-Build vorhanden"
assert_out "HTTP 200 auf /api/v1/health"
assert_out "SPA + JS-Asset im Container ok"
assert_out "PWA-Bausteine erreichbar"
assert_out "Vom Host erreichbar: http://10.120.5.126:3300"
assert_out "Web-UI liefert SPA aus"
assert_out "PWA-Manifest vom Host erreichbar"
assert_out "2 vCPU, 2048 MB RAM, 1024 MB Swap, 8G Disk (local)"
assert_out "OpenVerein ist bereit!"
assert_out "http://10.120.5.126:3300"
assert_out "Nächste Schritte"
assert_out "DATA_KEY"
assert_out "-- --status"
assert_out "-- --update"
assert_out "-- --uninstall"
# Statische Checks: In-Container-Setup enthält die kritischen Schritte
INNER="$STATE/pushed/setup-inner.sh"
assert_fcontains "$INNER" "NODE_MIN_MAJOR:=24"
assert_fcontains "$INNER" "PG_MAJOR:=18"
assert_fcontains "$INNER" "setup_24.x"
assert_fcontains "$INNER" "nodejs.org/dist"
assert_fcontains "$INNER" "PGDG"
assert_fcontains "$INNER" 'postgresql-${PG_MAJOR}'
assert_fcontains "$INNER" "createdb -E UTF8 -T template0 -O"
assert_fcontains "$INNER" "ALTER ROLE"
assert_fcontains "$INNER" "npm ci --no-audit --no-fund"
assert_fcontains "$INNER" "npm run build"
assert_fcontains "$INNER" "npm prune --omit=dev"
assert_fcontains "$INNER" 'PORT=${PORT}'
assert_fcontains "$INNER" "DATA_KEY="
assert_fcontains "$INNER" "openssl rand -base64 32"
assert_fcontains "$INNER" "FILES_DIR="
assert_fcontains "$INNER" "api/v1/health"
assert_fcontains "$INNER" "ExecStart=/usr/bin/node src/server/index.ts"
assert_fcontains "$INNER" "AF_NETLINK"
assert_fcontains "$INNER" "Restart=always"
assert_fcontains "$INNER" "openverein-mobile-fix"
assert_fcontains "$INNER" "overflow-x:clip"
assert_fcontains "$INNER" "Konfiguration bleibt erhalten"
# Neue Härtungen: PATH, apt-Lock/Verify, atomarer Build + Rollback, PWA-Injektion
assert_fcontains "$INNER" 'export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"'
assert_fcontains "$INNER" "DPkg::Lock::Timeout=60"
assert_fcontains "$INNER" "apt_verify()"
assert_fcontains "$INNER" "manifest.webmanifest"
assert_fcontains "$INNER" "openverein-shell-"
assert_fcontains "$INNER" 'icons/icon-192.png'
assert_fcontains "$INNER" 'icons/icon-512.png'
assert_fcontains "$INNER" 'icons/icon-maskable-512.png'
assert_fcontains "$INNER" 'icons/apple-touch-icon-180.png'
assert_fcontains "$INNER" "openverein-enhance"
assert_fcontains "$INNER" "navigator.onLine"
assert_fcontains "$INNER" 'ansicht=liste'
assert_fcontains "$INNER" "preferTermineList"
assert_fcontains "$INNER" "PUBLIC_URL_EXPLICIT"
assert_fcontains "$INNER" "app.new"
assert_fcontains "$INNER" "app.old"
assert_fcontains "$INNER" "Vorheriger Stand wurde wiederhergestellt"
assert_fcontains "$INNER" "ROLLBACK_ARMED"
assert_fcontains "$INNER" "build_id"
# Hinweis: Heredoc ist single-quoted, daher keine Umlaut-/ASCII-Falle im Inner beachten

# ══════════════════════════ D. Explizite Optionen ═══════════════════════════
t "D1 alle Optionen explizit"
reset_state
echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAItestkey test@example" > "$WORK_DIR/key.pub"
run --non-interactive --id 300 --hostname verein --cores 4 --memory 4096 --swap 2048 \
    --rootfs 12 --storage local --bridge vmbr1 --ip 192.168.10.50/24 --gateway 192.168.10.1 \
    --port 3400 --public-url https://verein.example.org/ --smtp-url smtps://smtp.example.org:465 \
    --mail-from 'TSV Muster <vorstand@example.org>' --tz Europe/Vienna \
    --sshkey "$WORK_DIR/key.pub" --password secretpw
assert_exit 0
assert_calls 1 "pct create 300"
assert_calls 1 "--hostname verein"
assert_calls 1 "--cores 4"
assert_calls 1 "--memory 4096"
assert_calls 1 "--swap 2048"
assert_calls 1 "--rootfs local:12"
assert_calls 1 "--net0 name=eth0,bridge=vmbr1,ip=192.168.10.50/24,gw=192.168.10.1"
assert_calls 1 "--ssh-public-keys"
assert_no_calls "--password secretpw"
assert_calls 1 "pct exec 300 -- chpasswd"
assert_out "Storage (explizit): local"
assert_out "Root-PW:     secretpw"
assert_out "4 vCPU, 4096 MB RAM, 2048 MB Swap, 12G Disk (local)"
if [[ -f "$STATE/install.log" ]] && ! /bin/grep -qF "secretpw" "$STATE/install.log"; then pass "Root-PW steht NICHT in der Installer-Logdatei"; else fail "Root-PW wurde in die Logdatei geschrieben"; fi
if [[ "$(stat -c '%a' "$STATE/install.log" 2>/dev/null)" == "600" ]]; then pass "Logdatei Modus 600"; else fail "Logdatei Modus nicht 600 ($(stat -c '%a' "$STATE/install.log" 2>/dev/null))"; fi
assert_fcontains "$STATE/300.config" "cores: 4"
assert_fcontains "$STATE/300.config" "memory: 4096"
assert_fcontains "$STATE/300.config" "swap: 2048"
assert_fcontains "$STATE/300.config" "size=12G"
assert_fcontains "$STATE/300.inner-env" "PUBLIC_URL_EXPLICIT=1"
assert_fcontains "$STATE/300.inner-env" "PORT=3400"
assert_fcontains "$STATE/300.inner-env" "PUBLIC_URL=https://verein.example.org"
assert_fcontains "$STATE/300.inner-env" "SMTP_URL=smtps://smtp.example.org:465"
assert_fcontains "$STATE/300.inner-env" "MAIL_FROM=TSV Muster <vorstand@example.org>"
assert_fcontains "$STATE/300.inner-env" "TZ_NAME=Europe/Vienna"
assert_out "http://192.168.10.50:3400"
if [[ "$(cat "$STATE/300.rootpw" 2>/dev/null)" == "secretpw" ]]; then pass "Root-PW per stdin gesetzt (chpasswd)"; else fail "Root-PW nicht per chpasswd angekommen"; fi

t "D2 --sshkey per URL"
reset_state
run --non-interactive --id 301 --sshkey https://example.org/keys/admin.pub
assert_exit 0
assert_calls 1 "--ssh-public-keys"
assert_calls 1 "curl -fsSL --retry 3 https://example.org/keys/admin.pub"

# ══════════════════════════ E. Storage-Auswahl ══════════════════════════════
t "E1 Thin-Pool mit genug Platz/Reserve wird bevorzugt"
reset_state
cat > "$STATE/storage.status" <<'EOF'
Name             Type     Status           Total (KiB)      Used (KiB) Available (KiB)        %
local            dir      active        71126168        44282552        23184864   62.26%
local-lvm        lvmthin  active       165195776        20971520       144224256   12.68%
EOF
run --non-interactive
assert_exit 0
assert_out "Storage automatisch gewählt: local-lvm (Thin-Pool"
assert_calls 1 "--rootfs local-lvm:8"

t "E2 Thin-Pool knapp unter Reserve → dir"
reset_state
cat > "$STATE/storage.status" <<'EOF'
Name             Type     Status           Total (KiB)      Used (KiB) Available (KiB)        %
local            dir      active        71126168        44282552        23184864   62.26%
local-lvm        lvmthin  active       165195776       152607857        12587918   92.38%
EOF
run --non-interactive
assert_exit 0
assert_out "Storage automatisch gewählt: local"
assert_calls 1 "--rootfs local:8"

t "E3 kein Storage mit genug Platz → Abbruch vor pct create"
reset_state
cat > "$STATE/storage.status" <<'EOF'
Name             Type     Status           Total (KiB)      Used (KiB) Available (KiB)        %
local            dir      active        71126168        66926168         4194304    94.10%
local-lvm        lvmthin  active       165195776       144224256        20971520   87.30%
EOF
run --non-interactive
assert_nonzero
assert_out "Kein Storage hat genug freien Platz"
assert_no_calls "pct create"

t "E4 expliziter Storage existiert nicht → Abbruch"
reset_state
run --non-interactive --storage gibtsnicht
assert_nonzero
assert_out "existiert nicht oder unterstützt kein rootdir"
assert_no_calls "pct create"

# ══════════════════════════ F. Idempotenz & belegte IDs ═════════════════════
t "F1 vorhandener CT gleichen Hostnamens bricht ab"
reset_state
echo "running" > "$STATE/125.status"
echo "10.120.5.126" > "$STATE/125.ip"
echo "125 running - openverein" > "$STATE/list.txt"
run --non-interactive
assert_nonzero
assert_out "existiert bereits"
assert_out "-- --update"
assert_out "-- --force"
assert_no_calls "pct destroy"
assert_no_calls "pct create"

t "F2 --force löscht vorhandenen CT und legt neu an"
reset_state
echo "running" > "$STATE/125.status"
echo "10.120.5.126" > "$STATE/125.ip"
echo "125 running - openverein" > "$STATE/list.txt"
run --yes --force --non-interactive
assert_exit 0
assert_calls 1 "pct destroy 125 --purge"
assert_calls 1 "pct create 125"

t "F3 belegte CT-ID (anderer CT) bricht ab"
reset_state
echo "running" > "$STATE/203.status"
echo "203 running - irgendwas" > "$STATE/list.txt"
run --non-interactive --id 203
assert_nonzero
assert_out "Ungültige CT-ID '203'"
assert_out "bereits belegt"
assert_no_calls "pct create"

t "F4 belegte ID durch VM (qm) bricht ab"
reset_state
echo "130  testvm  stopped  1024  8" > "$STATE/qm-list.txt"
run --non-interactive --id 130
assert_nonzero
assert_out "bereits belegt"
assert_no_calls "pct create"

# ══════════════════════════ G. Template / Architektur ══════════════════════
t "G1 arm64-Host bekommt arm64-Template"
reset_state
echo "aarch64" > "$STATE/arch"
printf 'debian-13-standard_13.2-1_amd64.tar.zst\ndebian-13-standard_13.2-1_arm64.tar.zst\n' > "$STATE/templates.avail"
run --non-interactive
assert_exit 0
assert_calls 1 "pveam download local debian-13-standard_13.2-1_arm64.tar.zst"
assert_calls 1 "pct create 125 local:vztmpl/debian-13-standard_13.2-1_arm64.tar.zst"

t "G2 vorhandenes fremd-arch Template wird ignoriert"
reset_state
echo "local:vztmpl/debian-13-standard_13.2-1_arm64.tar.zst" > "$STATE/templates.list"
run --non-interactive
assert_exit 0
assert_calls 1 "pveam download local debian-13-standard_13.2-1_amd64.tar.zst"
assert_calls 1 "pct create 125 local:vztmpl/debian-13-standard_13.2-1_amd64.tar.zst"

t "G3 nur falsches Template verfügbar → klarer Abbruch"
reset_state
echo "debian-13-standard_13.2-1_arm64.tar.zst" > "$STATE/templates.avail"
run --non-interactive
assert_nonzero
assert_out "Kein Debian-13/12-Template für Architektur 'amd64'"
assert_no_calls "pct create"

# ══════════════════════════ H. DNS-Fallback ═════════════════════════════════
t "H1 DNS gestört → Fallback-Nameserver + dhclient-Hook"
reset_state
touch "$STATE/dns-broken"
run --non-interactive
assert_exit 0
assert_out "DNS-Fallback aktiv"
assert_calls 1 "nameserver"
assert_calls 1 "dhclient-enter-hooks"
assert_fcontains "$STATE/125.inner-env" "HOST_DNS="

# ══════════════════════════ I. Fehlerkette ══════════════════════════════════
t "I1 Setup-Fehler → vollständige Fehlerkette"
reset_state
touch "$STATE/setup_fail"
run --non-interactive
assert_nonzero
assert_out "FEHLER"
assert_out "Exit-Code"
assert_out "App-Installation"
assert_out "setup-inner.sh fehlgeschlagen"
assert_out "Container-Diagnose"
assert_out "Letzte 40 Zeilen"

t "I2 Health-Check fehlgeschlagen → Diagnose + Abbruch"
reset_state
touch "$STATE/health_fail"
run --non-interactive
assert_nonzero
assert_out "Web-UI/API antwortet nicht"
assert_out "letzter HTTP-Code: 000"
assert_out "journalctl -u openverein"

t "I3 Host nicht erreichbar → Warnung, Install bleibt Exit 0"
reset_state
touch "$STATE/host_curl_fail"
run --non-interactive
assert_exit 0
assert_out "aber vom Proxmox-Host nicht erreichbar"
assert_out "HTTP 000"

t "I4 pct create schlägt fehl → Abbruch mit Kontext"
reset_state
touch "$STATE/create_fail"
run --non-interactive
assert_nonzero
assert_out "pct create 125 fehlgeschlagen"
assert_out "Phase     : Container-Erstellung"

# ══════════════════════════ K. Update / Status / Uninstall ═════════════════
seed_running_ct() {
  local id="${1:-125}" port="${2:-3456}"
  echo "running" > "$STATE/$id.status"
  echo "10.120.5.$((id % 250 + 1))" > "$STATE/$id.ip"
  echo "$id running - openverein" > "$STATE/list.txt"
  echo "local:8" > "$STATE/$id.rootfs"
  {
    echo "hostname: openverein"
    echo "cores: 2"
    echo "memory: 2048"
    echo "swap: 1024"
    echo "rootfs: local:vm-${id}-disk-0,size=8G"
    echo "onboot: 1"
  } > "$STATE/$id.config"
  touch "$STATE/$id.service-active" "$STATE/$id.static"
  echo "0.2.0" > "$STATE/$id.version"
  printf 'PORT=%s\nPUBLIC_URL=http://10.120.5.%s:%s\n' "$port" "$((id % 250 + 1))" "$port" > "$STATE/$id.env"
}

t "K1 --update findet CT per Hostname, behält Port, baut neu"
reset_state
seed_running_ct 125 3456
run --update --yes
assert_exit 0
assert_calls 1 "pct push 125"
assert_no_calls "pct create"
assert_out "Update abgeschlossen"
assert_out "Daten, Konfiguration (inkl. DATA_KEY) und Dateien blieben erhalten"
assert_fcontains "$STATE/125.inner-env" "PORT=3456"
assert_fcontains "$STATE/125.inner-env" "PUBLIC_URL=http://10.120.5.126:3456"
assert_fcontains "$STATE/125.inner-env" "PUBLIC_URL_EXPLICIT=0"
assert_out "http://10.120.5.126:3456"

t "K2 --update --port überschreibt erkannten Port"
reset_state
seed_running_ct 125 3456
run --update --yes --port 9000
assert_exit 0
assert_fcontains "$STATE/125.inner-env" "PORT=9000"
assert_out "http://10.120.5.126:9000"

t "K3 --update mit --id"
reset_state
seed_running_ct 125 3456
run --update --id 125 --yes
assert_exit 0
assert_calls 1 "pct push 125"

t "K4 --update startet gestoppten CT"
reset_state
seed_running_ct 125 3456
echo "stopped" > "$STATE/125.status"
echo "125 stopped - openverein" > "$STATE/list.txt"
run --update --yes
assert_exit 0
assert_calls 1 "pct start 125"
assert_out "läuft nicht (Status: status: stopped"

t "K5 --status (laufend)"
reset_state
seed_running_ct 125 3456
run --status
assert_exit 0
assert_out "Service:    openverein läuft (Port 3456)"
assert_out "Version:    OpenVerein v0.2.0"
assert_out "http://10.120.5.126:3456"
assert_out "Health HTTP 200"
assert_out "Dateien:    /var/lib/openverein (512K)"

t "K6 --status (gestoppt)"
reset_state
seed_running_ct 125 3456
echo "stopped" > "$STATE/125.status"
run --status
assert_exit 0
assert_out "ist nicht gestartet (stopped)"
assert_out "Starten:    pct start 125"

t "K7 --uninstall ohne Bestätigung bricht ab"
reset_state
seed_running_ct 125 3456
run --uninstall
assert_nonzero
assert_out "Keine Bestätigung erhalten"
assert_no_calls "pct destroy"

t "K8 --uninstall --yes löscht Container"
reset_state
seed_running_ct 125 3456
run --uninstall --yes
assert_exit 0
assert_calls 1 "pct stop 125"
assert_calls 1 "pct destroy 125 --purge"
assert_out "Container 125 gelöscht"

t "K9 --uninstall unbekannte ID → nichts zu tun"
reset_state
run --uninstall --yes --id 999
assert_exit 0
assert_out "existiert nicht – nichts zu tun"
assert_no_calls "pct destroy"

t "K10 --debug aktiviert Bash-Trace und reicht DEBUG_TRACE durch"
reset_state
run --non-interactive --debug
assert_exit 0
assert_oregex "^\+ " "$OUT"
assert_fcontains "$STATE/125.inner-env" "DEBUG_TRACE=1"

t "N1 --opt=Wert-Form und Copy-Paste-Quoten werden toleriert"
reset_state
run --non-interactive --port=3401 --rootfs=8 '>' '"' "'" '„' '“' '”' '`'
assert_exit 0
assert_calls 1 "pct create 125"
assert_calls 1 "--onboot 1"
assert_fcontains "$STATE/125.inner-env" "PORT=3401"
assert_no_calls "--password"

t "N2 --update mit expliziter --public-url setzt PUBLIC_URL_EXPLICIT=1"
reset_state
seed_running_ct 125 3456
run --update --yes --public-url https://verein.example.org
assert_exit 0
assert_fcontains "$STATE/125.inner-env" "PUBLIC_URL=https://verein.example.org"
assert_fcontains "$STATE/125.inner-env" "PUBLIC_URL_EXPLICIT=1"

t "N3 Copy-Paste mit Zeilenumbruch im Passwort wird abgelehnt"
reset_state
run --non-interactive --password $'abc\ndef1234'
assert_nonzero
assert_out "darf keinen Zeilenumbruch"

t "N4 Installer-Description ist strikt ASCII"
reset_state
run --non-interactive
assert_exit 0
if /bin/grep -qP '[^\x00-\x7F]' "$STATE/125.config" 2>/dev/null; then fail "Nicht-ASCII in pct-Config"; else pass "pct-Config (inkl. description) ist ASCII"; fi

t "N5a Copy-Paste-One-Liner: Optionen hinter dem schließenden Anführungszeichen (\$0)"
reset_state
OUT="$CASE_DIR/out-$RANDOM.log"
set +e
if [[ "${RUN_PREFIX[0]}" == "unshare" ]]; then
  LOG_FILE="$STATE/install.log" unshare -rm bash -c "$(cat "$INSTALLER")" --status >"$OUT" 2>&1 </dev/null
else
  LOG_FILE="$STATE/install.log" bash -c "$(cat "$INSTALLER")" --status >"$OUT" 2>&1 </dev/null
fi
RC=$?
set -e
assert_exit 0
assert_out "Kein Container mit Hostname"

t "N5b onboot lässt sich nicht setzen → klarer Abbruch"
reset_state
touch "$STATE/onboot_ignore"
run --non-interactive
assert_nonzero
assert_out "onboot ist '0'"

t "N5 Eingebettetes Inner-Script: bash -n (und shellcheck, falls vorhanden)"
TMP_INNER="$CASE_DIR/setup-inner.extracted.sh"
/bin/awk 'BEGIN{p=0} /<<.INNEREOF.$/{p=1;next} p && /^INNEREOF$/{exit} p{print}' "$INSTALLER" > "$TMP_INNER"
if [[ -s "$TMP_INNER" ]] && bash -n "$TMP_INNER" 2>"$CASE_DIR/inner-syntax.err"; then
  pass "Inner-Script bash -n OK ($(wc -l < "$TMP_INNER" | tr -d ' ') Zeilen)"
else
  fail "Inner-Script bash -n fehlgeschlagen" "$(cat "$CASE_DIR/inner-syntax.err" 2>/dev/null | head -3)"
fi
if command -v shellcheck >/dev/null 2>&1; then
  if shellcheck -S warning "$TMP_INNER" 2>"$CASE_DIR/inner-sc.err"; then
    pass "Inner-Script shellcheck sauber"
  else
    fail "Inner-Script shellcheck Warnungen" "$(head -5 "$CASE_DIR/inner-sc.err")"
  fi
fi

t "N6 PWA-Injektion: Manifest, Icons, SW und HTML-Einbettung (single- & multiline)"
INJ="$CASE_DIR/inject-part.sh"
/bin/awk '/^ICON_192_B64=/{p=1} /^echo ">>> Pakete installieren/{exit} p{print}' "$TMP_INNER" > "$INJ"
for mode in single multiline; do
  WEB="$CASE_DIR/web-$mode"
  mkdir -p "$WEB/assets"
  if [[ "$mode" == "single" ]]; then
    printf '<!doctype html><html><head><meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover" /><title>x</title><script type="module" src="/assets/a.js"></script></head><body><div id="root"></div></body></html>\n' > "$WEB/index.html"
  else
    printf '<!doctype html>\n<html>\n  <head>\n    <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover" />\n    <title>x</title>\n  </head>\n  <body><div id="root"></div></body>\n</html>\n' > "$WEB/index.html"
  fi
  echo 'console.log(1)' > "$WEB/assets/a.js"
  if PATH="$HOSTBIN:$PATH" bash -c 'set -Eeuo pipefail; source "$1"; inject_enhancements "$2" 20260101-0.2.0; inject_enhancements "$2" 20260101-0.2.0' _ "$INJ" "$WEB" >/dev/null 2>"$CASE_DIR/inj-$mode.err"; then
    pass "Injektion ($mode) ohne Fehler"
  else
    fail "Injektion ($mode) fehlgeschlagen" "$(head -3 "$CASE_DIR/inj-$mode.err")"
  fi
  if python3 - "$WEB" <<'PY' 2>/dev/null
import sys, pathlib, json, struct
w = pathlib.Path(sys.argv[1]); h = (w / "index.html").read_text()
assert h.lstrip().startswith("<!doctype")
i = h.find('<style id="openverein-mobile-fix"'); j = h.find("</head>")
assert 0 <= i < j, "style nicht vor </head>"
assert h.count("openverein-mobile-fix") == 1 and h.count("openverein-enhance") == 1, "nicht idempotent"
for needle in ['rel="manifest"', 'apple-touch-icon', 'viewport', 'manifest.webmanifest', 'ansicht=liste', 'preferTermineList', 'openverein-enhance']:
    assert needle in h, f"fehlt in HTML: {needle}"
import re as _re
mjs = _re.search(r'<script id="openverein-enhance">(.*?)</script>', h, _re.S)
assert mjs, "enhance-Script fehlt"
(w / "enhance-check.js").write_text(mjs.group(1))
m = json.loads((w / "manifest.webmanifest").read_text())
assert m["display"] == "standalone" and m["name"] and m["short_name"] and m["theme_color"] == "#12355b"
assert len(m["icons"]) == 3 and any(ic.get("purpose") == "maskable" for ic in m["icons"])
for ic in m["icons"] + [{"src": "/icons/apple-touch-icon-180.png", "sizes": "180x180"}]:
    p = w / ic["src"].lstrip("/")
    data = p.read_bytes()
    assert data[:8] == b"\x89PNG\r\n\x1a\n"
    wd, ht = struct.unpack(">II", data[16:24])
    assert f"{wd}x{ht}" == ic["sizes"], (ic["src"], wd, ht)
sw = (w / "sw.js").read_text()
assert "openverein-shell-20260101-0.2.0" in sw and "/index.html" in sw and "/assets/a.js" in sw
assert "req.method !== 'GET'" in sw and "'/api/'" in sw
if "manifest" in h and h.count('rel="manifest"') != 1: raise AssertionError("Manifest-Link doppelt")
PY
  then pass "PWA-Dateien/HTML ($mode) valide & idempotent"; else fail "PWA-Dateien/HTML ($mode) ungültig"; fi
done
if command -v node >/dev/null 2>&1; then
  if node --check "$CASE_DIR/web-multiline/sw.js" 2>"$CASE_DIR/sw-node.err"; then pass "sw.js Syntax (node --check)"; else fail "sw.js Syntaxfehler" "$(head -3 "$CASE_DIR/sw-node.err")"; fi
  if node --check "$CASE_DIR/web-multiline/enhance-check.js" 2>"$CASE_DIR/enh-node.err"; then pass "enhance-Inline-Script Syntax (node --check)"; else fail "enhance-Script Syntaxfehler" "$(head -3 "$CASE_DIR/enh-node.err")"; fi
fi

# ══════════════════════════ O. Kombinationen / Randfälle ════════════════════
t "O1 --update mit --port 80 ungültig"
reset_state
seed_running_ct 125 3456
run --update --yes --port 80
assert_nonzero
assert_out "Ungültiger Port"

t "O2 --ip ohne CIDR ungültig"
reset_state
run --non-interactive --ip 192.168.1.50
assert_nonzero
assert_out "Ungültige statische IP"

t "O3 leere/ungültige RAM-Angabe"
reset_state
run --non-interactive --memory 0
assert_nonzero
assert_out "Ungültiger Wert für RAM"

t "O4 unbekanntes Argument"
reset_state
run foo
assert_nonzero
assert_out "Unerwartetes Argument"

# ── Ergebnis ────────────────────────────────────────────────────────────────
echo ""
echo "════════════════════════════════════════════════"
echo "  PASS: $PASS   FAIL: $FAIL   (Cases: $(ls -1d "$WORK_DIR"/case.* 2>/dev/null | wc -l | tr -d ' '))"
echo "════════════════════════════════════════════════"
if (( FAIL > 0 )); then
  echo "✘ Harness FAILED"
  exit 1
fi
echo "✔ Harness PASS"
