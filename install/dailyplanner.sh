#!/usr/bin/env bash
# =============================================================================
#  🗓️  Daily Planner – Proxmox VE One-Liner Installer (Community-Scripts-Stil)
#  Repo:   https://github.com/HatchetMan111/DailyPlannerServer
#  App:    https://github.com/bemorin/planner (MIT, v1.40.x)
#
#  Erstellt einen unprivilegierten LXC-Container (Debian 13, Fallback 12) und
#  installiert darin „Daily Planner“ – einen ruhigen, local-first Tages-,
#  Wochen- und Jahresplaner (Vanilla-JS-PWA, kein Framework, keine Account-
#  Pflicht, Daten bleiben im Browser-localStorage). Upstream liefert einen
#  eigenen Node-Server (scripts/serve.mjs) mit, der die Produktionsdateien aus
#  dist/ inklusive CSP/Sicherheits-Headern und Redirects ausliefert.
#
#  Architektur im Container: Node.js 22 (NodeSource), Git-Clone des Upstreams
#  nach /opt/daily-planner, Build mit `node scripts/build.mjs` (keine npm-
#  Abhängigkeiten!), systemd-Service `daily-planner`:
#      /usr/bin/node /opt/daily-planner/scripts/serve.mjs --dist --lan --port 8080
#  Kein Docker, kein nginx, kein Datenbank-Dienst. Die optionale Owner-API
#  (Cloudflare Pages Functions + D1) und Personal Sync (Google Drive/Dropbox)
#  sind nicht Teil dieses Self-Hostings – der Planer läuft komplett ohne sie.
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DailyPlannerServer/main/install/dailyplanner.sh)"
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen oder mit --):
#    ... " --id 150 --port 8080 --memory 512
#
#  Update / Status / Deinstall / Debug:
#    ... " --update   |  ... " --status  |  ... " --uninstall --yes  |  ... " --debug
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) sind Absicht
set -Eeuo pipefail

# ── Identität & Defaults ────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.0"
APP_DISPLAY="Daily Planner"
CT_HOSTNAME="${CT_HOSTNAME:-daily-planner}"
APP_DIR="/opt/daily-planner"
APP_USER="daily-planner"
SERVICE_NAME="daily-planner"
HEALTH_PATH="/"
UPSTREAM_OWNER="bemorin"
UPSTREAM_REPO="planner"
UPSTREAM_URL="https://github.com/${UPSTREAM_OWNER}/${UPSTREAM_REPO}.git"
UPSTREAM_REF="${VERSION:-main}"
REPO_OWNER="HatchetMan111"
REPO_NAME="DailyPlannerServer"
RAW_URL="https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/main/install/dailyplanner.sh"
# shellcheck disable=SC2016  # Absicht: Literal für Ausgaben/README
ONE_LINER="bash -c \"\$(wget -qLO - ${RAW_URL})\""

DEFAULT_PORT=8080
DEFAULT_CORES=1
DEFAULT_RAM=512            # MB – Node-Server + statische Dateien
DEFAULT_SWAP=512
DEFAULT_DISK=4             # GB – Debian + Node 22 + Repo/Dist (~150 MB belegt)
DEFAULT_BRIDGE="vmbr0"
DEFAULT_TZ="Europe/Berlin"

# ── Zustand (per Umgebungsvariable überschreibbar) ──────────────────────────
CT_ID="${CT_ID:-${CTID:-}}"

PORT_EXPLICIT=0
if [[ -n "${PORT:-}" || -n "${HOST_PORT:-}" ]]; then PORT_EXPLICIT=1; fi
PORT="${PORT:-${HOST_PORT:-$DEFAULT_PORT}}"
CORES="${CORES:-${CPU:-$DEFAULT_CORES}}"
RAM="${RAM:-${MEMORY:-$DEFAULT_RAM}}"
SWAP="${SWAP:-$DEFAULT_SWAP}"
DISK="${DISK:-${ROOTFS:-$DEFAULT_DISK}}"
STORAGE="${STORAGE:-}"
BRIDGE="${BRIDGE:-$DEFAULT_BRIDGE}"
UNPRIV="${UNPRIV:-${UNPRIVILEGED:-1}}"
STATIC_IP="${STATIC_IP:-}"
GATEWAY="${GATEWAY:-}"
CT_PASSWORD="${CT_PASSWORD:-}"
TZ_NAME="${TZ:-$DEFAULT_TZ}"
TEMPLATE_VOLID=""
CT_IP=""

MODE="install"
NON_INTERACTIVE=0
YES=0
DEBUG=0
CURRENT_STAGE="Initialisierung"
LOG_FILE="${DAILYPLANNER_LOG_FILE:-/tmp/dailyplanner-installer-$(date +%Y%m%d-%H%M%S).log}"

# ── Ausgabe ─────────────────────────────────────────────────────────────────
if [[ -t 1 ]]; then
  GN=$'\033[1;32m'; YW=$'\033[1;33m'; RD=$'\033[1;31m'; BL=$'\033[1;36m'; CL=$'\033[0m'
else
  GN=""; YW=""; RD=""; BL=""; CL=""
fi
msg_info() { printf '%s[INFO]%s %s\n' "$BL" "$CL" "$*"; }
msg_ok()   { printf '%s[ OK ]%s %s\n' "$GN" "$CL" "$*"; }
msg_warn() { printf '%s[WARN]%s %s\n' "$YW" "$CL" "$*" >&2; }
msg_err()  { printf '%s[FAIL]%s %s\n' "$RD" "$CL" "$*" >&2; }

# Komplettes Log mitschneiden (sofern beschreibbar).
if mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null && : >>"$LOG_FILE" 2>/dev/null; then
  exec > >(tee -a "$LOG_FILE") 2>&1
fi

# ── Fehlerkette: Exit-Code, Zeile, Befehl, Phase, CTID + Container-Diagnose ──
on_error() {
  local rc=$1 line=$2 cmd=$3
  {
    printf '\n==================== FEHLER ====================\n'
    printf 'Exit-Code : %s\n' "$rc"
    printf 'Zeile     : %s\n' "$line"
    printf 'Befehl    : %s\n' "$cmd"
    printf 'Phase     : %s\n' "$CURRENT_STAGE"
    printf 'CTID      : %s\n' "${CT_ID:-<noch nicht gesetzt>}"
    printf 'Log       : %s\n' "$LOG_FILE"
    printf '================================================\n'
  } >&2
  if [[ -n "${CT_ID:-}" ]] && ct_exists "$CT_ID" && ct_running "$CT_ID"; then
    msg_err "--- systemctl status ${SERVICE_NAME} ---"
    pct exec "$CT_ID" -- systemctl status "$SERVICE_NAME" --no-pager -l 2>&1 | tail -n 20 >&2 || true
    msg_err "--- journalctl -u ${SERVICE_NAME} (letzte 40 Zeilen) ---"
    pct exec "$CT_ID" -- journalctl -u "$SERVICE_NAME" -n 40 --no-pager 2>&1 >&2 || true
    msg_err "Container ${CT_ID} bleibt zur Inspektion bestehen: pct enter ${CT_ID}"
  fi
  printf 'Für den vollständigen bash-Trace denselben Befehl mit --debug starten.\n' >&2
}
trap 'rc=$?; trap - ERR; on_error "$rc" "$LINENO" "$BASH_COMMAND"; exit "$rc"' ERR

usage() {
  cat <<EOF
${APP_DISPLAY}-Installer für Proxmox VE (Installer v${INSTALLER_VERSION})

  bash $0 [Optionen]

Optionen:
  --update                Vorhandene Installation aktualisieren (git pull + Build + Restart)
  --status                Status der Installation anzeigen
  --uninstall [--yes]     Container stoppen und löschen (Daten im Browser bleiben unberührt)
  --non-interactive       Keine Rückfragen; Defaults / Umgebungsvariablen verwenden
  --debug                 Bash-Trace (set -x) für die Fehlersuche
  -h, --help              Diese Hilfe

Installations-Optionen:
  --id <CTID>             Container-ID (Default: pvesh get /cluster/nextid)
  --hostname <name>       Container-Hostname (Default: ${CT_HOSTNAME})
  --ip <CIDR>             Statische IP, z. B. 10.120.1.50/24 (Default: DHCP)
  --gateway <IP>          Gateway für statische IP
  --port <n>              Web-Port (Default: ${DEFAULT_PORT}, Bereich 1024–65535)
  --cores <n>             vCPU-Kerne (Default: ${DEFAULT_CORES})
  --memory <MB>           RAM in MB (Default: ${DEFAULT_RAM})
  --swap <MB>             Swap in MB (Default: ${DEFAULT_SWAP})
  --disk <GB>             Root-Disk in GB (Default: ${DEFAULT_DISK})
  --storage <name>        Ziel-Storage (Default: automatisch, Thin-Pool mit Reserve zuerst)
  --bridge <name>         Netzwerk-Bridge (Default: ${DEFAULT_BRIDGE})
  --password <pw>         Root-Passwort im Container (Default: generiert)
  --version <ref>         Upstream-Branch/-Tag von ${UPSTREAM_OWNER}/${UPSTREAM_REPO} (Default: main)

Umgebungsvariablen: CTID CPU CORES RAM MEMORY SWAP DISK ROOTFS STORAGE BRIDGE
                    STATIC_IP GATEWAY CT_PASSWORD PORT HOST_PORT TZ UNPRIV

Beispiele:
  ${ONE_LINER} -- --non-interactive --id 150
  ${ONE_LINER} -- --update --id 150
  ${ONE_LINER} -- --uninstall --id 150 --yes
EOF
}

# ── Argumente ───────────────────────────────────────────────────────────────
# Aufruf `bash -c "$(wget ...)" --update` liefert die Option als $0 (ohne `--`).
if [[ "${0:-}" == --* && "${0:-}" != "--" ]]; then
  set -- "$0" "$@"
fi

need_value() { # <option>
  (( $# >= 2 )) || { msg_err "Option $1 braucht einen Wert."; usage >&2; exit 1; }
}

while (($#)); do
  case "$1" in
    --update)          MODE="update" ;;
    --status)          MODE="status" ;;
    --uninstall)       MODE="uninstall" ;;
    --yes|-y)          YES=1 ;;
    --non-interactive) NON_INTERACTIVE=1 ;;
    --debug|-x)        DEBUG=1 ;;
    --id|--ctid)       need_value "$@"; CT_ID="$2"; shift ;;
    --hostname)        need_value "$@"; CT_HOSTNAME="$2"; shift ;;
    --ip|--static-ip)  need_value "$@"; STATIC_IP="$2"; shift ;;
    --gateway|--gw)    need_value "$@"; GATEWAY="$2"; shift ;;
    --port)            need_value "$@"; PORT="$2"; PORT_EXPLICIT=1; shift ;;
    --cores|--cpu)     need_value "$@"; CORES="$2"; shift ;;
    --memory|--ram)    need_value "$@"; RAM="$2"; shift ;;
    --swap)            need_value "$@"; SWAP="$2"; shift ;;
    --disk|--rootfs)   need_value "$@"; DISK="$2"; shift ;;
    --storage)         need_value "$@"; STORAGE="$2"; shift ;;
    --bridge)          need_value "$@"; BRIDGE="$2"; shift ;;
    --password)        need_value "$@"; CT_PASSWORD="$2"; shift ;;
    --version)         need_value "$@"; UPSTREAM_REF="$2"; shift ;;
    -h|--help)         usage; exit 0 ;;
    *)                 msg_err "Unbekannte Option: $1"; usage >&2; exit 1 ;;
  esac
  shift
done

if (( DEBUG )); then set -x; fi

# ── Grundfunktionen ─────────────────────────────────────────────────────────
require_root() {
  [[ ${EUID:-$(id -u)} -eq 0 ]] || {
    msg_err "Bitte als root ausführen (Proxmox-Shell oder sudo -i)."
    exit 1
  }
  command -v pct >/dev/null 2>&1 || {
    msg_err "pct nicht gefunden – läuft das auf einem Proxmox-VE-Host?"
    exit 1
  }
}

ct_exists()  { pct status "$1" &>/dev/null; }
ct_running() { [[ "$(pct status "$1" 2>/dev/null || true)" == *running* ]]; }

ct_hostname() {
  pct config "$1" 2>/dev/null | awk -F': ' '/^hostname:/{print $2; exit}' || true
}

find_ct_by_hostname() {
  local id name
  while read -r id _; do
    [[ -n "$id" ]] || continue
    name=$(ct_hostname "$id")
    if [[ "$name" == "$CT_HOSTNAME" ]]; then
      printf '%s\n' "$id"
      return 0
    fi
  done < <(pct list 2>/dev/null | awk 'NR>1 {print $1}')
  return 1
}

next_free_id() {
  local id
  id=$(pvesh get /cluster/nextid 2>/dev/null | tr -d '"\r\n ' || true)
  [[ "$id" =~ ^[0-9]+$ ]] || id=100
  if (( 10#$id < 100 )); then id=100; fi
  while pct status "$id" &>/dev/null || qm status "$id" &>/dev/null; do
    id=$((id + 1))
  done
  printf '%s\n' "$id"
}

get_ct_ip() { # <ctid> – wartet bis zu 60 s auf eine IPv4-Adresse
  local id=$1 i ip
  for (( i = 1; i <= 60; i++ )); do
    ip=$(pct exec "$id" -- ip -4 -o addr show dev eth0 2>/dev/null \
      | awk '{print $4}' | cut -d/ -f1 | head -n1 || true)
    if [[ -n "$ip" ]]; then printf '%s\n' "$ip"; return 0; fi
    sleep 1
  done
  return 1
}

wait_for_container() {
  CURRENT_STAGE="Container-Start"
  local i
  for (( i = 1; i <= 60; i++ )); do
    if ct_running "$CT_ID"; then break; fi
    sleep 1
  done
  if ! ct_running "$CT_ID"; then
    msg_err "Container ${CT_ID} läuft nach 60 s nicht."
    pct status "$CT_ID" || true
    exit 1
  fi

  CT_IP=$(get_ct_ip "$CT_ID" || true)
  [[ -n "$CT_IP" ]] || {
    msg_err "Container ${CT_ID} hat keine IPv4-Adresse erhalten."
    pct exec "$CT_ID" -- ip addr || true
    exit 1
  }
  msg_ok "Container-IP: ${CT_IP}"
}

# Führt ein Skript (von stdin) im Container aus; Argumente werden als $1…$n
# übergeben – vermeidet Quoting-Fallen in langen In-Container-Skripten.
ct_run() {
  local script
  script=$(cat)
  pct exec "$CT_ID" -- bash -c "$script" -- "$@"
}

ask() { # <prompt> <default> <zielvariable>
  local prompt=$1 default=$2 __var=$3 answer=""
  if (( NON_INTERACTIVE )); then
    printf -v "$__var" '%s' "$default"
    return
  fi
  if [[ -n "$default" ]]; then
    read -erp "${prompt} [${default}]: " answer || true
  else
    read -erp "${prompt}: " answer || true
  fi
  printf -v "$__var" '%s' "${answer:-$default}"
}

ask_yes_no() { # <prompt> <default: y|n>
  local prompt=$1 default=${2:-n} answer=""
  if (( NON_INTERACTIVE )); then
    [[ "$default" == "y" ]]
    return
  fi
  read -r -p "${prompt} [j/N]: " answer || true
  answer=${answer:-$default}
  [[ "$answer" =~ ^[jJyY]$ ]]
}

# ── Validierung ─────────────────────────────────────────────────────────────
validate_ctid_format() {
  local id="${1:-}"
  if ! [[ "$id" =~ ^[0-9]+$ ]] || (( 10#$id < 100 || 10#$id > 999999999 )); then
    msg_err "Ungültige Container-ID: '${id}' (numerisch, Bereich 100–999999999)."
    return 1
  fi
  return 0
}

validate_ctid_free() {
  local id="${1:-}"
  validate_ctid_format "$id" || return 1
  if pct status "$id" &>/dev/null || qm status "$id" &>/dev/null; then
    msg_err "Container-ID ${id} ist bereits belegt (CT oder VM)."
    return 1
  fi
  return 0
}

validate_inputs() {
  if [[ -n "$CT_ID" ]]; then validate_ctid_format "$CT_ID" || exit 1; fi

  if ! [[ "$PORT" =~ ^[0-9]+$ ]] || (( 10#$PORT < 1024 || 10#$PORT > 65535 )); then
    msg_err "Ungültiger Port: '${PORT}' (erlaubt 1024–65535 – Node läuft als Nicht-root)."
    exit 1
  fi
  if ! [[ "$CORES" =~ ^[0-9]+$ ]] || (( 10#$CORES < 1 || 10#$CORES > 64 )); then
    msg_err "Ungültige CPU-Anzahl: '${CORES}' (1–64)."
    exit 1
  fi
  if ! [[ "$RAM" =~ ^[0-9]+$ ]] || (( 10#$RAM < 256 || 10#$RAM > 131072 )); then
    msg_err "Ungültige RAM-Größe: '${RAM}' MB (256–131072)."
    exit 1
  fi
  if ! [[ "$SWAP" =~ ^[0-9]+$ ]] || (( 10#$SWAP > 65536 )); then
    msg_err "Ungültige Swap-Größe: '${SWAP}' MB (0–65536)."
    exit 1
  fi
  if ! [[ "$DISK" =~ ^[0-9]+$ ]] || (( 10#$DISK < 2 || 10#$DISK > 1024 )); then
    msg_err "Ungültige Disk-Größe: '${DISK}' GB (2–1024)."
    exit 1
  fi
  if ! [[ "$CT_HOSTNAME" =~ ^[a-z][a-z0-9-]{0,62}$ ]]; then
    msg_err "Ungültiger Hostname: '${CT_HOSTNAME}' (klein, a–z/0–9/-, max. 63 Zeichen)."
    exit 1
  fi
  if ! [[ "$UPSTREAM_REF" =~ ^[A-Za-z0-9._/-]+$ ]]; then
    msg_err "Ungültige Upstream-Version: '${UPSTREAM_REF}' (Branch/Tag, z. B. main oder v1.40.2)."
    exit 1
  fi
  if ! [[ "$BRIDGE" =~ ^[A-Za-z0-9._-]+$ ]]; then
    msg_err "Ungültige Bridge: '${BRIDGE}'."
    exit 1
  fi
  if [[ -n "$STORAGE" ]] && ! [[ "$STORAGE" =~ ^[A-Za-z0-9._-]+$ ]]; then
    msg_err "Ungültiger Storage-Name: '${STORAGE}'."
    exit 1
  fi
  if [[ -n "$STATIC_IP" ]]; then
    if ! [[ "$STATIC_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]]; then
      msg_err "Ungültige statische IP: '${STATIC_IP}' (CIDR erwartet, z. B. 10.120.1.50/24)."
      exit 1
    fi
    if [[ -n "$GATEWAY" ]] && ! [[ "$GATEWAY" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      msg_err "Ungültiges Gateway: '${GATEWAY}'."
      exit 1
    fi
  elif [[ -n "$GATEWAY" ]]; then
    msg_warn "Gateway '${GATEWAY}' ohne --ip angegeben – wird ignoriert (DHCP)."
  fi
  if ! [[ "$UNPRIV" == "0" || "$UNPRIV" == "1" ]]; then
    msg_err "UNPRIV muss 0 oder 1 sein (Default 1 = unprivileged)."
    exit 1
  fi
  if ! [[ "$TZ_NAME" =~ ^[A-Za-z0-9_+/-]+$ ]]; then
    msg_err "Ungültige Zeitzone: '${TZ_NAME}'."
    exit 1
  fi
}

# ── Storage: Thin-Pools zuerst, aber nur mit Reserve ────────────────────────
select_storage() {
  CURRENT_STAGE="Storage-Auswahl"
  if [[ -n "$STORAGE" ]]; then
    if ! pvesm status --content rootdir 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$STORAGE"; then
      msg_err "Storage '${STORAGE}' existiert nicht oder unterstützt kein rootdir."
      pvesm status --content rootdir || true
      exit 1
    fi
    msg_warn "Storage '${STORAGE}' explizit vorgegeben – Platz/Reserve selbst geprüft?"
    return
  fi

  # pvesm status: Name Type Status Total Used Available % – PVE 9 in KiB (Header
  # enthält „KiB"), ältere Versionen in Bytes; der Header verrät die Einheit.
  local -a rows=()
  mapfile -t rows < <(pvesm status --content rootdir 2>/dev/null | LC_ALL=C awk '
    NR==1 { kib = ($0 ~ /KiB/) ? 1 : 0; next }
    $3 != "active" { next }
    {
      total = $4
      avail = $(NF-1)
      div = kib ? 1048576 : 1073741824
      printf "%s %s %.1f %.1f\n", $1, $2, total / div, avail / div
    }')

  local thin_pick="" thin_pick_avail="" other_pick="" other_pick_avail=""
  local row name type total_gb avail_gb reserve_gb fits
  for row in "${rows[@]}"; do
    read -r name type total_gb avail_gb <<< "$row"
    case "$type" in
      lvmthin|zfspool|btrfs)
        # Thin-Pool nur wählen, wenn nach der Disk mind. 25 % (min. 5 GB) frei bleiben.
        reserve_gb=$(LC_ALL=C awk -v t="$total_gb" 'BEGIN { r = t + 0; r = r * 0.25; if (r < 5) r = 5; printf "%.1f", r }')
        fits=$(LC_ALL=C awk -v a="$avail_gb" -v d="$DISK" -v r="$reserve_gb" \
          'BEGIN { a += 0; d += 0; r += 0; print (a - d >= r) ? "1" : "0" }')
        if (( fits )) && [[ -z "$thin_pick" ]]; then
          thin_pick="$name"; thin_pick_avail="$avail_gb"
        fi
        ;;
      dir|lvm)
        fits=$(LC_ALL=C awk -v a="$avail_gb" -v d="$DISK" 'BEGIN { a += 0; d += 0; print (a >= d) ? "1" : "0" }')
        if (( fits )) && [[ -z "$other_pick" ]]; then
          other_pick="$name"; other_pick_avail="$avail_gb"
        fi
        ;;
    esac
  done

  if [[ -n "$thin_pick" ]]; then
    STORAGE="$thin_pick"
    msg_info "Storage automatisch gewählt: ${STORAGE} (Thin-Pool, ${thin_pick_avail} GB frei)"
  elif [[ -n "$other_pick" ]]; then
    STORAGE="$other_pick"
    msg_info "Storage automatisch gewählt: ${STORAGE} (${other_pick_avail} GB frei)"
    msg_info "Hinweis: Thin-Pool hatte nicht genug Platz/Reserve – daher ${STORAGE}."
  else
    msg_err "Kein Storage hat genug freien Platz für ${DISK} GB (Thin-Pool zusätzlich mit 25 %/min. 5 GB Reserve)."
    pvesm status --content rootdir || true
    msg_info "pvesm status prüfen, aufräumen, kleineres --disk wählen oder STORAGE explizit setzen."
    exit 1
  fi
}

# ── Template ────────────────────────────────────────────────────────────────
select_template() {
  CURRENT_STAGE="Template"
  msg_info "Aktualisiere Template-Liste (pveam update)"
  pveam update >/dev/null 2>&1 || msg_warn "pveam update fehlgeschlagen – nutze vorhandene Template-Liste."

  local ver tpl="" avail
  avail=$(pveam available --section system 2>/dev/null || true)
  for ver in 13 12; do
    tpl=$(printf '%s\n' "$avail" | awk -v p="^debian-${ver}-standard_.*_amd64\\.tar\\.zst$" '$2 ~ p {print $2}' | sort -V | tail -n1)
    [[ -n "$tpl" ]] && break
  done
  [[ -n "$tpl" ]] || {
    msg_err "Kein Debian-Template (13 oder 12, amd64) verfügbar (pveam available --section system)."
    exit 1
  }

  local -a tmpl_storages=()
  mapfile -t tmpl_storages < <(pvesm status --content vztmpl 2>/dev/null | awk 'NR>1 && $3=="active" {print $1}')
  (( ${#tmpl_storages[@]} > 0 )) || {
    msg_err "Kein Storage mit Content 'vztmpl' gefunden – Container-Template kann nicht geladen werden."
    exit 1
  }

  # Vorhandenes Template in irgendeinem vztmpl-Storage suchen (nichts doppelt laden).
  local st volid
  for st in "${tmpl_storages[@]}"; do
    volid=$(pveam list "$st" 2>/dev/null | awk '{print $1}' | grep -F "/$tpl" | head -n1 || true)
    if [[ -n "$volid" ]]; then
      TEMPLATE_VOLID="$volid"
      msg_ok "Template vorhanden: ${TEMPLATE_VOLID}"
      return
    fi
  done

  # Download-Storage: bevorzugt 'local', sonst der erste aktive vztmpl-Storage.
  local dl_storage=""
  for st in "${tmpl_storages[@]}"; do
    if [[ "$st" == "local" ]]; then dl_storage="$st"; fi
  done
  [[ -n "$dl_storage" ]] || dl_storage="${tmpl_storages[0]}"

  msg_info "Lade Template ${tpl} nach ${dl_storage}"
  pveam download "$dl_storage" "$tpl" >/dev/null 2>&1 || true

  volid=$(pveam list "$dl_storage" 2>/dev/null | awk '{print $1}' | grep -F "/$tpl" | head -n1 || true)
  [[ -n "$volid" ]] || {
    msg_err "Template ${tpl} wurde nicht in ${dl_storage} gefunden (pveam download fehlgeschlagen?)."
    exit 1
  }
  TEMPLATE_VOLID="$volid"
  msg_ok "Template: ${TEMPLATE_VOLID}"
}

# ── Container ───────────────────────────────────────────────────────────────
create_container() {
  CURRENT_STAGE="Container-Erstellung"
  local net="name=eth0,bridge=${BRIDGE}"
  if [[ -n "$STATIC_IP" ]]; then
    net+=",ip=${STATIC_IP}"
    if [[ -n "$GATEWAY" ]]; then net+=",gw=${GATEWAY}"; fi
  else
    net+=",ip=dhcp"
  fi

  local -a args=(
    "$CT_ID" "$TEMPLATE_VOLID"
    --hostname "$CT_HOSTNAME"
    --cores "$CORES"
    --memory "$RAM"
    --swap "$SWAP"
    --rootfs "${STORAGE}:${DISK}"
    --net0 "$net"
    --unprivileged "$UNPRIV"
    --features "nesting=1,keyctl=1"
    --onboot 1
    --start 1
    --tags "daily-planner;planner"
    --description "${APP_DISPLAY} – ${UPSTREAM_URL}"
  )
  if [[ -n "$CT_PASSWORD" ]]; then args+=(--password "$CT_PASSWORD"); fi

  msg_info "Erstelle Container ${CT_ID} (${CT_HOSTNAME}): ${CORES} vCPU, ${RAM} MB RAM, ${DISK} GB Disk, ${STORAGE}${STATIC_IP:+, IP ${STATIC_IP}}"
  pct create "${args[@]}"
  msg_ok "Container ${CT_ID} erstellt und gestartet"
}

# ── App-Installation ────────────────────────────────────────────────────────
install_app() {
  CURRENT_STAGE="Basis-Pakete + Node.js 22"
  msg_info "Installiere Basis-Pakete und Node.js 22 im Container"
  ct_run <<'SCRIPT'
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq ca-certificates curl gnupg git
if ! command -v node >/dev/null 2>&1 || [[ "$(node -v | sed 's/^v//; s/\..*//')" -lt 22 ]]; then
  curl -fsSL https://deb.nodesource.com/setup_22.x -o /tmp/nodesource_setup.sh
  bash /tmp/nodesource_setup.sh >/dev/null
  apt-get install -y -qq nodejs
fi
if ! command -v node >/dev/null 2>&1; then
  echo "Node.js konnte nicht installiert werden." >&2
  exit 1
fi
node -v
SCRIPT
  msg_ok "Node.js $(pct exec "$CT_ID" -- node -v 2>/dev/null || echo '?')"

  CURRENT_STAGE="App-Installation (Clone + Build)"
  msg_info "Hole ${UPSTREAM_OWNER}/${UPSTREAM_REPO} (${UPSTREAM_REF}) und baue dist/"
  ct_run "$APP_DIR" "$UPSTREAM_URL" "$UPSTREAM_REF" "$APP_USER" <<'SCRIPT'
set -Eeuo pipefail
APP_DIR="$1"; REPO_URL="$2"; REF="$3"; APP_USER="$4"
if ! id -u "$APP_USER" >/dev/null 2>&1; then
  useradd --system --home-dir "$APP_DIR" --shell /usr/sbin/nologin "$APP_USER"
fi
if [[ -d "$APP_DIR/.git" ]]; then
  cd "$APP_DIR"
  git fetch --depth 1 origin "$REF"
  git reset --hard FETCH_HEAD
else
  mkdir -p "$(dirname "$APP_DIR")"
  git clone --depth 1 --branch "$REF" "$REPO_URL" "$APP_DIR"
  cd "$APP_DIR"
fi
chown -R "${APP_USER}:${APP_USER}" "$APP_DIR"
runuser -u "$APP_USER" -- bash -c "cd '$APP_DIR' && node scripts/build.mjs"
for css in "$APP_DIR/dist/styles.css" "$APP_DIR/dist/welcome/landing.css" "$APP_DIR/dist/contact/contact.css" "$APP_DIR/dist/legal/legal.css"; do
  [[ -f "$css" ]] || continue
  cat >> "$css" <<'CSS'

/* DailyPlanner-Proxmox: mobile touch hardening (installer-managed) */
html, body { overflow-x: clip; overscroll-behavior-x: none; }
.rp { overflow-x: clip; }
@media (pointer: coarse), (max-width: 768px) {
  input, select, textarea { font-size: 16px !important; }
}
CSS
done
chown -R "${APP_USER}:${APP_USER}" "$APP_DIR"
SCRIPT
  msg_ok "App installiert und gebaut (${APP_DIR}/dist)"
}

setup_service() {
  CURRENT_STAGE="systemd-Service"
  msg_info "Schreibe systemd-Unit ${SERVICE_NAME}.service"
  cat <<UNIT | pct exec "$CT_ID" -- tee "/etc/systemd/system/${SERVICE_NAME}.service" >/dev/null
[Unit]
Description=${APP_DISPLAY} (${UPSTREAM_OWNER}/${UPSTREAM_REPO})
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${APP_USER}
Group=${APP_USER}
WorkingDirectory=${APP_DIR}
ExecStart=/usr/bin/node ${APP_DIR}/scripts/serve.mjs --dist --lan --port ${PORT}
Restart=always
RestartSec=3
Environment=NODE_ENV=production
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=${APP_DIR}

[Install]
WantedBy=multi-user.target
UNIT

  pct exec "$CT_ID" -- systemctl daemon-reload
  pct exec "$CT_ID" -- systemctl enable "$SERVICE_NAME" >/dev/null 2>&1 || pct exec "$CT_ID" -- systemctl enable "$SERVICE_NAME"
  pct exec "$CT_ID" -- systemctl restart "$SERVICE_NAME"
  pct exec "$CT_ID" -- timedatectl set-timezone "$TZ_NAME" >/dev/null 2>&1 || true
  msg_ok "Service aktiviert (Autostart) und gestartet"
}

# ── Verifikation ────────────────────────────────────────────────────────────
verify() {
  CURRENT_STAGE="Verifikation"
  local ok=1 i http=000 body
  body="/tmp/dp-health-$$.html"

  if pct exec "$CT_ID" -- systemctl is-active --quiet "$SERVICE_NAME"; then
    msg_ok "Service ${SERVICE_NAME} ist aktiv"
  else
    msg_err "Service ${SERVICE_NAME} ist NICHT aktiv"
    ok=0
  fi

  for (( i = 1; i <= 10; i++ )); do
    http=$(curl -sS -o "$body" -w '%{http_code}' --max-time 5 \
      "http://${CT_IP}:${PORT}${HEALTH_PATH}" 2>/dev/null || true)
    [[ "$http" == "200" ]] && break
    sleep 1
  done
  if [[ "$http" == "200" ]] && grep -q 'Daily Planner' "$body" 2>/dev/null; then
    msg_ok "Web-UI antwortet: http://${CT_IP}:${PORT}${HEALTH_PATH} → HTTP 200 (Daily Planner)"
  else
    msg_err "Web-UI antwortet nicht korrekt: HTTP ${http:-000} auf http://${CT_IP}:${PORT}${HEALTH_PATH}"
    ok=0
  fi
  rm -f "$body"

  if (( ! ok )); then
    msg_err "---- Diagnose ----"
    pct exec "$CT_ID" -- systemctl status "$SERVICE_NAME" --no-pager -l 2>&1 | tail -n 25 >&2 || true
    pct exec "$CT_ID" -- journalctl -u "$SERVICE_NAME" -n 60 --no-pager 2>&1 >&2 || true
    exit 1
  fi
}

# ── Zusammenfassung ─────────────────────────────────────────────────────────
summary() {
  local sha ver onboot rootfs
  sha=$(pct exec "$CT_ID" -- runuser -u "$APP_USER" -- git -C "$APP_DIR" rev-parse --short HEAD 2>/dev/null | tr -d '\r' || true)
  ver=$(pct exec "$CT_ID" -- awk -F'"' '/"version"/{print $4; exit}' "$APP_DIR/package.json" 2>/dev/null | tr -d '\r' || true)
  onboot=$(pct config "$CT_ID" 2>/dev/null | awk -F': ' '/^onboot:/{print $2; exit}' || true)
  rootfs=$(pct config "$CT_ID" 2>/dev/null | awk -F': ' '/^rootfs:/{print $2; exit}' || true)

  printf '\n'
  msg_ok "${APP_DISPLAY} wurde erfolgreich installiert."
  printf '  URL       : %shttp://%s:%s/%s\n' "$GN" "$CT_IP" "$PORT" "$CL"
  printf '  CTID      : %s (%s)\n' "$CT_ID" "$CT_HOSTNAME"
  printf '  Upstream  : %s @ %s%s%s\n' "${UPSTREAM_OWNER}/${UPSTREAM_REPO}" "$UPSTREAM_REF" "${sha:+ ($sha}" "${sha:+)}"
  printf '  Version   : %s\n' "${ver:-unbekannt}"
  printf '  Ressourcen: %s vCPU, %s MB RAM, %s MB Swap, %s GB Disk\n' "$CORES" "$RAM" "$SWAP" "$DISK"
  printf '  Storage   : %s\n' "${rootfs:-${STORAGE:-unbekannt}}"
  printf '  onboot    : %s\n' "${onboot:-?}"
  if [[ -n "$CT_PASSWORD" ]]; then
    printf '  Root-PW   : %s (Klartext – nach dem ersten Login ändern!)\n' "$CT_PASSWORD"
  fi
  printf '  Update    : %s -- --update --id %s\n' "$ONE_LINER" "$CT_ID"
  printf '  Status    : %s -- --status --id %s\n' "$ONE_LINER" "$CT_ID"
  printf '  Konsole   : pct enter %s\n' "$CT_ID"
  printf '  Hinweis   : Deine Pläne liegen im Browser (localStorage). PWA/Offline-Install\n'
  printf '              braucht HTTPS (Reverse Proxy); über http://IP:%s läuft alles andere.\n' "$PORT"
}

# ── Update / Status / Uninstall ─────────────────────────────────────────────
detect_port() {
  local p=""
  p=$(pct exec "$CT_ID" -- sed -n 's/.*--port \([0-9][0-9]*\).*/\1/p' \
        "/etc/systemd/system/${SERVICE_NAME}.service" 2>/dev/null | head -n1 | tr -d '\r' || true)
  if [[ "$p" =~ ^[0-9]+$ ]]; then printf '%s\n' "$p"; else printf '%s\n' "$PORT"; fi
}

resolve_existing_ct() {
  if [[ -z "$CT_ID" ]]; then
    CT_ID=$(find_ct_by_hostname || true)
  fi
  if [[ -z "$CT_ID" ]]; then
    msg_err "Keine ${APP_DISPLAY}-Installation gefunden (Hostname '${CT_HOSTNAME}'). Mit --id <CTID> angeben."
    exit 1
  fi
  validate_ctid_format "$CT_ID" || exit 1
  if ! ct_exists "$CT_ID"; then
    msg_err "Container ${CT_ID} existiert nicht."
    exit 1
  fi
}

update_script() {
  CURRENT_STAGE="Update"
  resolve_existing_ct
  if ! ct_running "$CT_ID"; then
    msg_info "Starte Container ${CT_ID}"
    pct start "$CT_ID"
  fi
  wait_for_container
  CURRENT_STAGE="Update"
  if (( ! PORT_EXPLICIT )); then
    PORT=$(detect_port)
  fi

  msg_info "Aktualisiere ${APP_DISPLAY} aus ${UPSTREAM_URL} (${UPSTREAM_REF})"
  ct_run "$APP_DIR" "$UPSTREAM_REF" "$APP_USER" "$SERVICE_NAME" <<'SCRIPT'
set -Eeuo pipefail
APP_DIR="$1"; REF="$2"; APP_USER="$3"; SVC="$4"
if [[ ! -d "$APP_DIR/.git" ]]; then
  echo "Keine Daily-Planner-Installation unter ${APP_DIR} gefunden." >&2
  exit 1
fi
runuser -u "$APP_USER" -- git -C "$APP_DIR" fetch --depth 1 origin "$REF"
runuser -u "$APP_USER" -- git -C "$APP_DIR" reset --hard FETCH_HEAD
chown -R "${APP_USER}:${APP_USER}" "$APP_DIR"
runuser -u "$APP_USER" -- bash -c "cd '$APP_DIR' && node scripts/build.mjs"
for css in "$APP_DIR/dist/styles.css" "$APP_DIR/dist/welcome/landing.css" "$APP_DIR/dist/contact/contact.css" "$APP_DIR/dist/legal/legal.css"; do
  [[ -f "$css" ]] || continue
  cat >> "$css" <<'CSS'

/* DailyPlanner-Proxmox: mobile touch hardening (installer-managed) */
html, body { overflow-x: clip; overscroll-behavior-x: none; }
.rp { overflow-x: clip; }
@media (pointer: coarse), (max-width: 768px) {
  input, select, textarea { font-size: 16px !important; }
}
CSS
done
chown -R "${APP_USER}:${APP_USER}" "$APP_DIR"
systemctl restart "$SVC"
SCRIPT

  verify
  msg_ok "Update abgeschlossen."
}

status_script() {
  CURRENT_STAGE="Status"
  resolve_existing_ct

  local running=0 state onboot rootfs svc="-" http="-" ip="" sha ver
  if ct_running "$CT_ID"; then running=1; fi
  state=$(pct status "$CT_ID" 2>/dev/null | awk '{print $2}' || true)
  onboot=$(pct config "$CT_ID" 2>/dev/null | awk -F': ' '/^onboot:/{print $2; exit}' || true)
  rootfs=$(pct config "$CT_ID" 2>/dev/null | awk -F': ' '/^rootfs:/{print $2; exit}' || true)

  printf '%s – Status\n' "$APP_DISPLAY"
  printf '  CTID      : %s (%s)\n' "$CT_ID" "$(ct_hostname "$CT_ID")"
  printf '  Zustand   : %s\n' "${state:-unbekannt}"
  printf '  onboot    : %s\n' "${onboot:-?}"
  printf '  rootfs    : %s\n' "${rootfs:-?}"

  if (( running )); then
    ip=$(get_ct_ip "$CT_ID" || true)
    svc=$(pct exec "$CT_ID" -- systemctl is-active "$SERVICE_NAME" 2>/dev/null | tr -d '\r' || true)
    if (( ! PORT_EXPLICIT )); then
      PORT=$(detect_port)
    fi
    sha=$(pct exec "$CT_ID" -- runuser -u "$APP_USER" -- git -C "$APP_DIR" rev-parse --short HEAD 2>/dev/null | tr -d '\r' || true)
    ver=$(pct exec "$CT_ID" -- awk -F'"' '/"version"/{print $4; exit}' "$APP_DIR/package.json" 2>/dev/null | tr -d '\r' || true)
    http=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 \
      "http://${ip}:${PORT}${HEALTH_PATH}" 2>/dev/null || true)
    printf '  IP        : %s\n' "${ip:-?}"
    printf '  Service   : %s\n' "${svc:-unknown}"
    printf '  HTTP /    : %s\n' "${http:-000}"
    printf '  URL       : http://%s:%s/\n' "$ip" "$PORT"
    printf '  Version   : %s%s%s\n' "${ver:-?}" "${sha:+ (}" "${sha:+$sha)}"
    if [[ "$svc" == "active" && "$http" == "200" ]]; then
      exit 0
    fi
    exit 1
  fi
  printf '  IP        : - (Container gestoppt)\n'
  printf '  Service   : - (Container gestoppt)\n'
  printf '  Hinweis   : Der Planer ist unter seiner letzten IP erreichbar, sobald der CT läuft.\n'
  exit 0
}

uninstall_script() {
  CURRENT_STAGE="Deinstallation"
  resolve_existing_ct
  local host
  host=$(ct_hostname "$CT_ID")
  if (( ! YES )); then
    if (( NON_INTERACTIVE )); then
      msg_err "Zum Löschen in nicht-interaktiver Ausführung --yes angeben."
      exit 1
    fi
    if ! ask_yes_no "Container ${CT_ID} (${host}) wirklich stoppen und löschen?" n; then
      msg_info "Abgebrochen – nichts geändert."
      exit 0
    fi
  fi
  if ct_running "$CT_ID"; then
    msg_info "Stoppe Container ${CT_ID}"
    pct stop "$CT_ID"
  fi
  pct destroy "$CT_ID" --purge
  msg_ok "Container ${CT_ID} (${host}) gelöscht."
  msg_info "Deine Pläne im Browser bleiben erhalten, solange du dieselbe Adresse (Host:Port) nutzt."
}

# ── Hauptablauf ─────────────────────────────────────────────────────────────
main() {
  require_root
  validate_inputs

  case "$MODE" in
    update)
      update_script
      summary
      exit 0
      ;;
    status)
      status_script
      ;;
    uninstall)
      uninstall_script
      exit 0
      ;;
  esac

  # Installationsmodus: CT-ID bestimmen.
  if [[ -z "$CT_ID" ]]; then
    CT_ID=$(next_free_id)
  fi

  if (( ! NON_INTERACTIVE )); then
    local input
    ask "Container-ID" "$CT_ID" input
    while ! validate_ctid_format "$input"; do
      ask "Container-ID" "$CT_ID" input
    done
    CT_ID="$input"

    if ct_exists "$CT_ID"; then
      if [[ "$(ct_hostname "$CT_ID")" == "$CT_HOSTNAME" ]]; then
        if ask_yes_no "Container ${CT_ID} (${CT_HOSTNAME}) existiert bereits – Update durchführen?" y; then
          update_script
          summary
          exit 0
        fi
        msg_info "Kein Update gewünscht – beende."
        exit 0
      fi
      msg_err "Container-ID ${CT_ID} ist bereits belegt (Name: $(ct_hostname "$CT_ID"))."
      exit 1
    fi

    ask "CPU-Kerne" "$CORES" CORES
    ask "RAM in MB" "$RAM" RAM
    ask "Disk in GB" "$DISK" DISK
    if ask_yes_no "Unprivileged Container (empfohlen)?" y; then
      UNPRIV=1
    else
      UNPRIV=0
      msg_warn "Privileged Container: mehr Rechte im Host-Kernel. Nur wenn die App es zwingend braucht."
    fi
    ask "Statische IP (CIDR, leer = DHCP)" "$STATIC_IP" STATIC_IP
    if [[ -n "$STATIC_IP" ]]; then
      ask "Gateway" "$GATEWAY" GATEWAY
    fi
    ask "Root-Passwort für den Container (leer = generieren)" "$CT_PASSWORD" CT_PASSWORD
    validate_inputs
  fi

  # Idempotenz: existierender Container → Update anbieten (bzw. Fehler bei fremdem CT).
  if ct_exists "$CT_ID"; then
    if [[ "$(ct_hostname "$CT_ID")" == "$CT_HOSTNAME" ]]; then
      msg_warn "Container ${CT_ID} (${CT_HOSTNAME}) existiert bereits."
      if (( NON_INTERACTIVE )) || ask_yes_no "Update von ${APP_DISPLAY} in ${CT_ID} durchführen?" y; then
        update_script
        summary
        exit 0
      fi
      msg_info "Kein Update gewünscht – beende."
      exit 0
    fi
    msg_err "Container-ID ${CT_ID} ist bereits belegt (Name: $(ct_hostname "$CT_ID"))."
    exit 1
  fi
  validate_ctid_free "$CT_ID" || exit 1

  if (( UNPRIV == 0 )); then
    msg_warn "Unprivileged=0 gewählt – mehr Host-Angriffsfläche."
  fi
  if [[ -z "$CT_PASSWORD" ]]; then
    CT_PASSWORD=$(openssl rand -base64 12)
  fi

  select_storage
  select_template
  create_container
  wait_for_container
  install_app
  setup_service
  verify
  summary
}

main "$@"
