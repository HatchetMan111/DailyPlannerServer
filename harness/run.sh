#!/usr/bin/env bash
# =============================================================================
#  🗓️  DailyPlanner-Proxmox – Mock-Harness
#  Testet install/dailyplanner.sh End-to-End gegen eine gemockte Proxmox- und
#  Container-Umgebung:
#   - `unshare -rm` mappt den Harness-User auf root (EUID-Prüfung des Scripts)
#   - pct/qm/pvesh/pveam/pvesm/curl/sleep (Host) + apt-get/curl/git/node/
#     runuser/useradd/systemctl/journalctl/ip/timedatectl/chown/id (CT) als Mocks
#   - das In-Container-Setup läuft ECHT gegen einen Mock-Root: apt-get/Node-
#     Source-Install, git clone, Build, systemd-Unit, Rechte, Service-Start
#     werden real erzeugt bzw. geprüft
#  Usage: bash harness/run.sh [-v]   (Exit 0 = alle Cases grün)
# =============================================================================
set -u
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname "$HERE")
SCRIPT="$ROOT/install/dailyplanner.sh"
UNIT_SOURCE="$ROOT/deploy/dailyplanner.service"
[[ -f "$SCRIPT" ]] || { echo "✘ Installer nicht gefunden: $SCRIPT"; exit 1; }
command -v unshare >/dev/null 2>&1 || { echo "✘ unshare fehlt (util-linux)"; exit 1; }

MK=$(mktemp -d /tmp/dp-harness.XXXXXX)
KEEP="${HARNESS_KEEP:-0}"
cleanup() {
    if [[ "$KEEP" == "1" ]]; then echo "(Behalten: $MK)"; else rm -rf "$MK"; fi
}
trap cleanup EXIT

HS="$MK/state"                 # Mock-Status (CT-Liste, Calls, Schalter)
HOSTBIN="$MK/bin-host"         # Mocks für das HOST-Script
INNERBIN="$MK/bin-inner"       # Mocks für pct exec (im CT)
CASES="$MK/cases"
CT_IP="10.120.5.42"
VERBOSE="${HARNESS_VERBOSE:-0}"
mkdir -p "$HS/templates" "$HOSTBIN" "$INNERBIN" "$CASES" \
         "$MK/etc/systemd/system" "$MK/etc/ssl/certs" "$MK/var/log" \
         "$MK/root" "$MK/tmp" "$MK/opt" "$MK/usr/bin"

PASSED=0; FAILED=0; CUR_NAME=""; CUR_DIR=""; CASE_N=0

pass() { PASSED=$((PASSED+1)); echo "  ✔ $CUR_NAME – $1"; }
fail() { FAILED=$((FAILED+1)); echo "  ✘ $CUR_NAME – $1"; [[ -n "${2:-}" ]] && echo "      ↳ $2"; }
t()    { CASE_N=$((CASE_N+1)); CUR_NAME="$1"; CUR_DIR="$CASES/case.$(printf %02d "$CASE_N")"; mkdir -p "$CUR_DIR"; }

assert_exit() {
    local want="$1" got="$2"
    if [[ "$got" == "$want" ]]; then pass "exit=$got (erwartet $want)"
    else fail "exit=$got, erwartet $want"; fi
}
assert_nonzero() {
    local got="$1"
    if [[ "$got" != "0" ]]; then pass "exit=$got (≠0, erwartet)"
    else fail "exit=0, Fehler erwartet"; fi
}
assert_out() {
    if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then pass "Ausgabe enthält: $1"
    else fail "Ausgabe enthält NICHT: $1"; fi
}
assert_out_re() {
    if /bin/grep -qE -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then pass "Ausgabe matcht: $1"
    else fail "Ausgabe matcht NICHT: $1"; fi
}
assert_no_out() {
    if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then fail "Ausgabe enthält (sollte nicht): $1"
    else pass "Ausgabe enthält nicht: $1"; fi
}
assert_file() {
    if [[ -f "$1" ]]; then pass "Datei: ${1#"$MK"}"
    else fail "Datei fehlt: ${1#"$MK"}"; fi
}
assert_no_file() {
    if [[ ! -e "$1" ]]; then pass "Datei fehlt (korrekt): ${1#"$MK"}"
    else fail "Datei existiert (sollte nicht): ${1#"$MK"}"; fi
}
assert_fcontains() {
    if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then pass "$(basename "$1") enthält: $2"
    else fail "$(basename "$1") enthält NICHT: $2"; fi
}
assert_no_fcontains() {
    if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then fail "$(basename "$1") enthält (sollte nicht): $2"
    else pass "$(basename "$1") enthält nicht (korrekt): $2"; fi
}
assert_calls() { # COUNT needle
    local want="$1" needle="$2" got
    got=$(/bin/grep -cF -- "$needle" "$HS/calls.log" 2>/dev/null || true)
    if [[ "$got" -ge "$want" ]]; then pass "Calls ≥$want: $needle (ist $got)"
    else fail "Calls <$want: $needle (ist $got)"; fi
}
assert_no_calls() {
    local needle="$1" got
    got=$(/bin/grep -cF -- "$needle" "$HS/calls.log" 2>/dev/null || true)
    if [[ "$got" -eq 0 ]]; then pass "Calls 0: $needle"
    else fail "Calls >0 (unerwartet): $needle (ist $got)"; fi
}
assert_log() { # needle in git_ops/builds/apt packages
    local needle="$1" got
    got=$(cat "$HS"/*.log 2>/dev/null | /bin/grep -cF -- "$needle" || true)
    if [[ "$got" -ge 1 ]]; then pass "Log enthält: $needle"
    else fail "Log enthält NICHT: $needle"; fi
}
dump_case() {
    echo "---- out.log ($CUR_NAME) ----"; tail -n 100 "$CUR_DIR/out.log" 2>/dev/null
    echo "---- calls.log ----"; tail -n 60 "$HS/calls.log" 2>/dev/null
}

# ── Echte Binaries verlinken (env -i meidet Profil-Wrapper wie grep→ugrep) ──
realbin() { env -i /bin/sh -c "command -v $1" || { echo "✘ real binary fehlt: $1"; exit 1; }; }
REAL_SLEEP=$(realbin sleep)
link_real() {
    local dest="$1"; shift
    local b
    for b in "$@"; do ln -sf "$(realbin "$b")" "$dest/$b"; done
}

link_real "$HOSTBIN" bash sh env awk sed grep cut head tail tr od mktemp tee openssl \
    seq cat mv cp rm mkdir chmod dirname basename sort uniq readlink date printf ls touch \
    stat id uname hostname wc sha256sum ln base64 diff
ln -sf "$MK/mock-curl"  "$HOSTBIN/curl"
ln -sf "$MK/mock-pct"   "$HOSTBIN/pct"
ln -sf "$MK/mock-qm"    "$HOSTBIN/qm"
ln -sf "$MK/mock-pvesh" "$HOSTBIN/pvesh"
ln -sf "$MK/mock-pveam" "$HOSTBIN/pveam"
ln -sf "$MK/mock-pvesm" "$HOSTBIN/pvesm"
ln -sf "$MK/mock-sleep" "$HOSTBIN/sleep"

# Inner-Fakebin: nacktes Debian – curl/git/node werden erst durch apt „installiert".
link_real "$INNERBIN" bash sh env awk sed grep cut head tail tr od seq cat mv cp rm \
    mkdir chmod dirname basename sort uniq printf ls touch readlink stat uname \
    tee openssl wc ln base64 mktemp sha256sum
ln -sf "$MK/mock-sleep"     "$INNERBIN/sleep"
ln -sf "$MK/mock-aptget"    "$INNERBIN/apt-get"
ln -sf "$MK/mock-systemctl" "$INNERBIN/systemctl"
ln -sf "$MK/mock-journalctl" "$INNERBIN/journalctl"
ln -sf "$MK/mock-ip"        "$INNERBIN/ip"
ln -sf "$MK/mock-timedatectl" "$INNERBIN/timedatectl"
ln -sf "$MK/mock-useradd"   "$INNERBIN/useradd"
ln -sf "$MK/mock-runuser"   "$INNERBIN/runuser"
ln -sf "$MK/mock-id"        "$INNERBIN/id"
ln -sf "$MK/mock-chown"     "$INNERBIN/chown"

seed_inner_tools() {
    ln -sf "$MK/mock-curl" "$INNERBIN/curl"
    ln -sf "$MK/mock-git"  "$INNERBIN/git"
    ln -sf "$MK/mock-node" "$INNERBIN/node"
}
unseed_inner_tools() {
    rm -f "$INNERBIN/curl" "$INNERBIN/git" "$INNERBIN/node"
}

# ══════════════════════════ Mock-Binaries ══════════════════════════════════
cat > "$MK/mock-sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$MK/mock-pvesh" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?HARNESS_STATE fehlt}"
echo "pvesh $*" >> "$HS/calls.log"
if [[ "${1:-}" == "get" && "${2:-}" == "/cluster/nextid" ]]; then
    cat "$HS/nextid" 2>/dev/null || echo 125
    exit 0
fi
exit 0
EOF

cat > "$MK/mock-qm" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "qm $*" >> "$HS/calls.log"
case "${1:-}" in
    list) printf '      VMID NAME                 STATUS     MEM(MB)    BOOTDISK(GB) PID\n'; cat "$HS/qm_list" 2>/dev/null; exit 0 ;;
    status) if /bin/grep -q "^${2:-} " "$HS/qm_list" 2>/dev/null; then exit 0; else exit 2; fi ;;
    *) exit 0 ;;
esac
EOF

cat > "$MK/mock-pvesm" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pvesm $*" >> "$HS/calls.log"
if [[ "$*" == *vztmpl* ]]; then
    if [[ -f "$HS/pvesm_vztmpl_rows" ]]; then cat "$HS/pvesm_vztmpl_rows"; else
        printf 'Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %%\n'
        printf 'local             dir     active        71126168        57067412        14058756   80.23%%\n'
    fi
    exit 0
fi
if [[ -f "$HS/pvesm_rows" ]]; then cat "$HS/pvesm_rows"; exit 0; fi
cat <<'ROWS'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local             dir     active        71126168        57067400        10400016   80.23%
local-lvm     lvmthin     active       165195776       131033289        34162486   79.32%
ROWS
EOF

cat > "$MK/mock-pveam" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pveam $*" >> "$HS/calls.log"
sub="${1:-}"
case "$sub" in
    update) exit 0 ;;
    available)
        if [[ -f "$HS/pveam_available" ]]; then cat "$HS/pveam_available"; else
            printf 'system debian-13-standard_13.6-1_amd64.tar.zst\n'
            printf 'system debian-13-standard_13.6-1_arm64.tar.zst\n'
            printf 'system debian-12-standard_12.12-1_amd64.tar.zst\n'
        fi
        exit 0 ;;
    list)
        for f in "$HS/templates"/*; do
            [[ -e "$f" ]] || continue
            printf 'local:vztmpl/%s  123.93MB\n' "$(basename "$f")"
        done
        exit 0 ;;
    download)
        [[ -f "$HS/pveam_download_fail" ]] && exit 1
        tpl="${*: -1}"
        touch "$HS/templates/$tpl"
        exit 0 ;;
    *) exit 0 ;;
esac
EOF

cat > "$MK/mock-pct" <<'EOF'
#!/usr/bin/env bash
# pct-Mock: State in $HARNESS_STATE, Mock-Root = dirname davon
set -u
HS="${HARNESS_STATE:?HARNESS_STATE fehlt}"
MK="$(dirname "$HS")"
echo "pct $*" >> "$HS/calls.log"
cmd="${1:-}"; id="${2:-}"
if [[ $# -gt 0 ]]; then shift; fi
if [[ $# -gt 0 ]]; then shift; fi

case "$cmd" in
    list)
        printf 'VMID       Status     Lock Name\n'
        [[ -s "$HS/ct_list" ]] && cat "$HS/ct_list"
        exit 0 ;;
    status)
        f="$HS/ct_${id}.status"
        [[ -f "$f" ]] || exit 2
        echo "status: $(cat "$f")"; exit 0 ;;
    config)
        [[ -f "$HS/ct_${id}.status" ]] || exit 2
        echo "hostname: $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)"
        echo "onboot: $(cat "$HS/ct_${id}.onboot" 2>/dev/null || echo 0)"
        echo "rootfs: $(cat "$HS/ct_${id}.rootfs" 2>/dev/null || echo local:$id/vm-$id-disk-0,size=4G)"
        exit 0 ;;
    create)
        if [[ -f "$HS/create_fail" ]]; then echo "mock: create fehlgeschlagen" >&2; exit 255; fi
        tmpl="$1"; shift
        tmpl_base="${tmpl##*/}"
        if [[ ! -f "$HS/templates/$tmpl_base" ]]; then
            echo "mock: Template $tmpl nicht vorhanden" >&2; exit 2
        fi
        hostname="ct-$id"; onboot=0; rootfs="local:$id/vm-$id-disk-0,size=4G"
        prev=""
        for a in "$@"; do
            case "$prev" in
                --hostname) hostname="$a" ;;
                --onboot)   onboot="$a" ;;
                --rootfs)   st="${a%%:*}"; sz="${a##*:}"; rootfs="${st}:${id}/vm-${id}-disk-0,size=${sz}G" ;;
            esac
            prev="$a"
        done
        { echo "TEMPLATE=$tmpl"; printf 'ARGS=%s\n' "$*"; } > "$HS/ct_${id}.create"
        echo "$id running $hostname" >> "$HS/ct_list"
        echo "running" > "$HS/ct_${id}.status"
        echo "$hostname" > "$HS/ct_${id}.hostname"
        echo "$onboot" > "$HS/ct_${id}.onboot"
        echo "$rootfs" > "$HS/ct_${id}.rootfs"
        exit 0 ;;
    start)
        [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
        echo "running" > "$HS/ct_${id}.status"
        /bin/sed -i "s|^$id .*|$id running $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
        exit 0 ;;
    stop)
        [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
        echo "stopped" > "$HS/ct_${id}.status"
        /bin/sed -i "s|^$id .*|$id stopped $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
        exit 0 ;;
    destroy)
        /bin/sed -i "/^$id /d" "$HS/ct_list"
        rm -f "$HS/ct_${id}".status "$HS/ct_${id}".create "$HS/ct_${id}".hostname \
              "$HS/ct_${id}".onboot "$HS/ct_${id}".rootfs "$HS/service_active"
        exit 0 ;;
    exec)
        if [[ "${1:-}" == "--" ]]; then shift; fi
        if [[ ! -f "$HS/ct_${id}.status" || "$(cat "$HS/ct_${id}.status" 2>/dev/null)" != "running" ]]; then
            echo "mock: CT $id läuft nicht" >&2
            echo "pct exec $id (ABGELEHNT – CT gestoppt)" >> "$HS/calls.log"
            exit 255
        fi
        if [[ -f "$HS/exec_fail" ]]; then echo "mock: exec erzwingt Fehler" >&2; exit 255; fi
        INNERBIN="$MK/bin-inner"
        rewrite_path() {
            local a="$1"
            case "$a" in "$MK"/*|"$MK") printf '%s' "$a"; return ;; esac
            a="${a//\/tmp\//$MK/tmp/}"
            a="${a//\/opt\/daily-planner/$MK/opt/daily-planner}"
            a="${a//\/etc\//$MK/etc/}"
            a="${a//\/var\/log\//$MK/var/log/}"
            a="${a//\/root\//$MK/root/}"
            a="${a//\/usr\/bin\/node/$MK/usr/bin/node}"
            printf '%s' "$a"
        }
        newargs=()
        for a in "$@"; do newargs+=("$(rewrite_path "$a")"); done
        exec env -i PATH="$INNERBIN" HARNESS_STATE="$HS" MKROOT="$MK" \
            HOME=/root TERM=dumb LANG=C.UTF-8 "${newargs[@]}"
        ;;
    enter|rollback|reboot|snapshot|set|resize|move)
        exit 0 ;;
    *)
        echo "mock-pct: unbekannter Befehl $cmd" >&2; exit 1 ;;
esac
EOF

cat > "$MK/mock-curl" <<'EOF'
#!/usr/bin/env bash
# curl-Mock: NodeSource-Setup + Health-Checks (Host und CT)
set -u
HS="${HARNESS_STATE:?HS fehlt}"
orig="$*"
url=""; outfile=""; writefmt=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -o|--output) outfile="${2:-}"; shift 2 ;;
        -w|--write-out) writefmt="${2:-}"; shift 2 ;;
        --max-time|-m|--connect-timeout|-H|--header) shift 2 ;;
        -*) shift ;;
        *) url="$1"; shift ;;
    esac
done
echo "curl $orig" >> "$HS/calls.log" 2>/dev/null || true
[[ -n "$url" ]] && echo "$url" >> "$HS/curl_urls.log" 2>/dev/null || true

case "$url" in
    https://deb.nodesource.com/setup_22.x)
        if [[ -n "$outfile" ]]; then
            printf '#!/usr/bin/env bash\nexit 0\n' > "$outfile"
        fi
        [[ "$writefmt" == *http_code* ]] && echo "200"
        exit 0 ;;
esac

ip=$(cat "$HS/ct_ip" 2>/dev/null || echo "")
if [[ -n "$ip" && "$url" == "http://${ip}:"* ]]; then
    if [[ -f "$HS/health_fail" ]]; then
        [[ "$writefmt" == *http_code* ]] && echo "000"
        exit 7
    fi
    if [[ -f "$HS/service_active" ]]; then
        if [[ -n "$outfile" && "$outfile" != "/dev/null" ]]; then
            printf '<!doctype html><title>Daily Planner by Ben Morin</title>\n' > "$outfile"
        fi
        [[ "$writefmt" == *http_code* ]] && echo "200"
        exit 0
    fi
    [[ "$writefmt" == *http_code* ]] && echo "000"
    exit 7
fi

echo "curl mock: unerwartete URL: ${url:-<leer>}" >&2
exit 22
EOF

cat > "$MK/mock-aptget" <<'EOF'
#!/usr/bin/env bash
# apt-Mock: „installiert" curl/git/nodejs in die Inner-Fakebin (Bootstrap!)
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
INNERBIN_DIR="$MK/bin-inner"
echo "apt-get $*" >> "$HS/calls.log"
if [[ "${1:-}" == "install" ]]; then
    for a in "$@"; do
        case "$a" in
            curl)           ln -sf "$MK/mock-curl" "$INNERBIN_DIR/curl" ;;
            git)            ln -sf "$MK/mock-git"  "$INNERBIN_DIR/git" ;;
            nodejs)         ln -sf "$MK/mock-node" "$INNERBIN_DIR/node" ;;
            ca-certificates) mkdir -p "$MK/etc/ssl/certs"; touch "$MK/etc/ssl/certs/ca-certificates.crt" ;;
        esac
        case "$a" in
            curl|git|nodejs|ca-certificates|gnupg) echo "$a" >> "$HS/apt_packages.log" ;;
        esac
    done
fi
exit 0
EOF

cat > "$MK/mock-systemctl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
echo "systemctl $*" >> "$HS/calls.log"
unitdir="$MK/etc/systemd/system"
sub="${1:-}"; shift || true
svc=""
for a in "$@"; do
    [[ "$a" == -* ]] && continue
    svc="$a"; break
done
norm_unit() {
    case "$1" in
        *.service) printf '%s' "$1" ;;
        "")        printf '' ;;
        *)         printf '%s.service' "$1" ;;
    esac
}
u=$(norm_unit "$svc")
need_unit() {
    if [[ -n "$u" && ! -f "$unitdir/$u" ]]; then
        echo "mock-systemctl: $unitdir/$u fehlt" >&2
        return 1
    fi
    return 0
}
case "$sub" in
    daemon-reload) exit 0 ;;
    enable) mkdir -p "$unitdir"; echo "${u:-unknown.service}" >> "$HS/enabled_units"; exit 0 ;;
    restart)
        need_unit || exit 1
        touch "$HS/service_active"
        echo "restart $svc" >> "$HS/restarts.log"
        exit 0 ;;
    start)
        need_unit || exit 1
        touch "$HS/service_active"
        exit 0 ;;
    stop) rm -f "$HS/service_active"; exit 0 ;;
    is-active)
        if [[ "$u" == "daily-planner.service" && -f "$HS/service_active" ]]; then echo "active"; exit 0; fi
        echo "inactive"; exit 3 ;;
    is-enabled) exit 0 ;;
    status) echo "mock: ${u:-unknown} active (mock)"; exit 0 ;;
    *) exit 0 ;;
esac
EOF

cat > "$MK/mock-journalctl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "journalctl $*" >> "$HS/calls.log"
echo "-- mock journalctl output --"
exit 0
EOF

cat > "$MK/mock-ip" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
if [[ "${1:-}" == "-4" ]]; then
    echo "2: eth0    inet $(cat "$HS/ct_ip" 2>/dev/null || echo 10.120.5.42)/24 brd 10.120.5.255 scope global eth0"
    exit 0
fi
exit 0
EOF

cat > "$MK/mock-timedatectl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "timedatectl $*" >> "$HS/calls.log"
exit 0
EOF

cat > "$MK/mock-useradd" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "useradd $*" >> "$HS/calls.log"
for a in "$@"; do
    case "$a" in
        daily-planner) touch "$HS/user_daily-planner" ;;
    esac
done
exit 0
EOF

cat > "$MK/mock-id" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
if [[ "${1:-}" == "-u" ]]; then
    if [[ "${2:-}" == "daily-planner" ]]; then
        [[ -f "$HS/user_daily-planner" ]] && { echo 999; exit 0; }
        exit 1
    fi
    echo 0; exit 0
fi
exit 0
EOF

cat > "$MK/mock-chown" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "chown $*" >> "$HS/calls.log"
exit 0
EOF

cat > "$MK/mock-runuser" <<'EOF'
#!/usr/bin/env bash
set -u
while [[ $# -gt 0 ]]; do
    case "$1" in
        -u) shift 2 ;;
        --) shift; break ;;
        *) break ;;
    esac
done
exec "$@"
EOF

cat > "$MK/mock-git" <<'EOF'
#!/usr/bin/env bash
# git-Mock: klont einen Fake-Upstream (package.json, scripts/build.mjs)
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
echo "git $*" >> "$HS/calls.log"

dir=""
if [[ "${1:-}" == "-C" ]]; then dir="$2"; shift 2; fi
dir="${dir:-$PWD}"
sub="${1:-}"; shift || true

make_repo() {
    local dest="$1" ref="$2"
    mkdir -p "$dest/scripts" "$dest/.git"
    printf '{\n  "name": "daily-planner",\n  "version": "1.40.2",\n  "license": "MIT"\n}\n' > "$dest/package.json"
    printf '// mock build\n' > "$dest/scripts/build.mjs"
    printf '%s\n' "$ref" > "$dest/.mock_ref"
    printf 'abc1234\n' > "$dest/.mock_commit"
}

case "$sub" in
    clone)
        ref="main"; url=""; dest=""
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --depth) shift 2 ;;
                --branch) ref="$2"; shift 2 ;;
                http://*|https://*|git@*) url="$1"; shift ;;
                *) dest="$1"; shift ;;
            esac
        done
        if [[ -f "$HS/git_clone_fail" ]]; then echo "mock-git: clone fehlgeschlagen" >&2; exit 128; fi
        [[ -n "$dest" ]] || { echo "mock-git: kein Ziel" >&2; exit 1; }
        make_repo "$dest" "$ref"
        echo "clone $url $ref" >> "$HS/git_ops.log"
        exit 0 ;;
    fetch)
        ref=""
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --depth) shift 2 ;;
                origin)   shift ;;
                *) ref="$1"; shift ;;
            esac
        done
        if [[ -f "$HS/git_fetch_fail" ]]; then echo "mock-git: fetch fehlgeschlagen" >&2; exit 128; fi
        [[ -n "$dir" && -d "$dir" ]] || { echo "mock-git: Repo fehlt" >&2; exit 1; }
        printf '%s\n' "${ref:-main}" > "$dir/.mock_fetched"
        echo "fetch $ref" >> "$HS/git_ops.log"
        exit 0 ;;
    reset)
        [[ -n "$dir" && -d "$dir" ]] || { echo "mock-git: Repo fehlt" >&2; exit 1; }
        printf 'feed123\n' > "$dir/.mock_commit"
        echo "reset" >> "$HS/git_ops.log"
        exit 0 ;;
    checkout) exit 0 ;;
    rev-parse)
        if [[ -n "$dir" && -f "$dir/.mock_commit" ]]; then cat "$dir/.mock_commit"; else echo "abc1234"; fi
        exit 0 ;;
    *) exit 0 ;;
esac
EOF

cat > "$MK/mock-node" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "node $*" >> "$HS/calls.log"
if [[ "${1:-}" == "-v" ]]; then echo "v22.23.5"; exit 0; fi
if [[ "${1:-}" == "scripts/build.mjs" ]]; then
    if [[ ! -f package.json || ! -f scripts/build.mjs ]]; then
        echo "mock-node: kein Projekt im cwd ($(pwd))" >&2; exit 1
    fi
    if [[ -f "$HS/build_fail" ]]; then echo "mock-node: Build fehlgeschlagen" >&2; exit 1; fi
    mkdir -p dist/welcome dist/contact dist/legal
    printf '<!doctype html><title>Daily Planner by Ben Morin</title>\n' > dist/index.html
    printf '{"name":"Daily Planner","display":"standalone"}\n' > dist/manifest.webmanifest
    printf '/* planner */\n' > dist/styles.css
    printf '/* landing */\n' > dist/welcome/landing.css
    printf '/* contact */\n' > dist/contact/contact.css
    printf '/* legal */\n' > dist/legal/legal.css
    echo "build $(pwd)" >> "$HS/builds.log"
    echo "Built dist/"
    exit 0
fi
exit 0
EOF

chmod +x "$MK"/mock-* "$HOSTBIN"/* "$INNERBIN"/* 2>/dev/null || true

# ── Runner ─────────────────────────────────────────────────────────────────
reset_state() {
    rm -rf "$HS" "$MK/opt/daily-planner" "$MK/etc/systemd/system" "$MK/var/log" \
           "$MK/root" "$MK/tmp" "$MK/usr/bin" "$MK/etc/ssl/certs"
    mkdir -p "$HS/templates" "$MK/opt" "$MK/etc/systemd/system" "$MK/var/log" \
             "$MK/root" "$MK/tmp" "$MK/usr/bin" "$MK/etc/ssl/certs"
    echo "$CT_IP" > "$HS/ct_ip"
    echo "125" > "$HS/nextid"
    : > "$HS/ct_list"
    : > "$HS/qm_list"
    touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
    touch "$HS/templates/debian-12-standard_12.12-1_amd64.tar.zst"
    touch "$MK/etc/ssl/certs/ca-certificates.crt"
    unseed_inner_tools
    rm -f "$HS"/calls.log "$HS"/curl_urls.log "$HS"/apt_packages.log "$HS"/restarts.log \
          "$HS"/enabled_units "$HS"/builds.log "$HS"/git_ops.log \
          "$HS"/create_fail "$HS"/build_fail "$HS"/health_fail "$HS"/exec_fail \
          "$HS"/git_fetch_fail "$HS"/git_clone_fail "$HS"/pveam_download_fail \
          "$HS"/pvesm_rows "$HS"/pvesm_vztmpl_rows "$HS"/pveam_available \
          "$HS"/user_daily-planner "$HS"/service_active
    : > "$HS/calls.log"
}

run_installer() {
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        DAILYPLANNER_LOG_FILE="$CUR_DIR/installer.log" \
        bash "$SCRIPT" "$@" < /dev/null > "$CUR_DIR/out.log" 2>&1 )
    local ec=$?
    "$REAL_SLEEP" 0.25
    echo "$ec"
}
run_installer_env() { # "K=V K2=V2" [args...]
    local envs="$1"; shift
    local -a ev=()
    read -r -a ev <<< "$envs"
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        DAILYPLANNER_LOG_FILE="$CUR_DIR/installer.log" "${ev[@]}" \
        bash "$SCRIPT" "$@" < /dev/null > "$CUR_DIR/out.log" 2>&1 )
    local ec=$?
    "$REAL_SLEEP" 0.25
    echo "$ec"
}
run_installer_bash_c() { # args wie bei `bash -c "$(wget ...)" "$@"` (erster = $0)
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        DAILYPLANNER_LOG_FILE="$CUR_DIR/installer.log" \
        bash -c "$(cat "$SCRIPT")" "$@" < /dev/null > "$CUR_DIR/out.log" 2>&1 )
    local ec=$?
    "$REAL_SLEEP" 0.25
    echo "$ec"
}

run_installer_stdin() { # interaktiv: stdin vom Aufrufer (Pipe)
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        DAILYPLANNER_LOG_FILE="$CUR_DIR/installer.log" \
        bash "$SCRIPT" "$@" > "$CUR_DIR/out.log" 2>&1 )
    local ec=$?
    "$REAL_SLEEP" 0.25
    echo "$ec"
}

BASE_MOCK="$MK/opt/daily-planner"
DIST_MOCK="$BASE_MOCK/dist"
UNIT_PATH="$MK/etc/systemd/system/daily-planner.service"
INSTALL_ARGS=(--non-interactive --id 150)

echo "════════════════════════════════════════════════════════════"
echo " 🗓️  DailyPlanner-Proxmox Harness – $(date +%H:%M:%S)"
echo "════════════════════════════════════════════════════════════"

# ════════════════ A. Argumente & Validierung ════════════════
t "--help"
reset_state
ec=$(run_installer --help); assert_exit 0 "$ec"
assert_out "--update"; assert_out "--non-interactive"; assert_out "Daily Planner"

t "unbekannte Option"
reset_state
ec=$(run_installer --bogus); assert_exit 1 "$ec"
assert_out "Unbekannte Option"

t "--id nicht numerisch / zu klein / zu groß"
reset_state
ec=$(run_installer --id abc --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige Container-ID"
reset_state
ec=$(run_installer --id 50 --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige Container-ID"
reset_state
ec=$(run_installer --id 1000000000 --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige Container-ID"

t "--id belegt (fremder CT)"
reset_state
echo "150 running admidio" >> "$HS/ct_list"
echo "running" > "$HS/ct_150.status"; echo "admidio" > "$HS/ct_150.hostname"
ec=$(run_installer --id 150 --non-interactive); assert_exit 1 "$ec"
assert_out "bereits belegt"; assert_out "admidio"

t "--port ungültig (Text, zu klein, zu groß)"
reset_state
ec=$(run_installer --port abc --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültiger Port"
reset_state
ec=$(run_installer --port 80 --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültiger Port"
reset_state
ec=$(run_installer --port 70000 --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültiger Port"

t "--cores / --memory / --disk ungültig"
reset_state
ec=$(run_installer --cores 0 --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige CPU-Anzahl"
reset_state
ec=$(run_installer --memory 128 --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige RAM-Größe"
reset_state
ec=$(run_installer --disk 1 --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige Disk-Größe"

t "--hostname / --ip / --version ungültig"
reset_state
ec=$(run_installer --hostname Bad_Name --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültiger Hostname"
reset_state
ec=$(run_installer --ip 10.0.0.5 --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige statische IP"
reset_state
ec=$(run_installer --version 'main;rm -rf /' --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige Upstream-Version"

t "--debug zeigt bash-Trace"
reset_state
ec=$(run_installer --debug --port 80 --non-interactive); assert_exit 1 "$ec"
assert_out_re '^\+ msg_err'

# ════════════════ B. Frische Installation ════════════════
t "Standard-Installation (non-interactive, Defaults)"
reset_state
ec=$(run_installer "${INSTALL_ARGS[@]}"); assert_exit 0 "$ec"
# Ausgabe
assert_out "erfolgreich installiert"
assert_out "http://10.120.5.42:8080/"
assert_out "CTID      : 150 (daily-planner)"
assert_out "bemorin/planner @ main (abc1234)"
assert_out "Version   : 1.40.2"
assert_out "1 vCPU, 512 MB RAM, 512 MB Swap, 4 GB Disk"
assert_out "Root-PW   :"
assert_out "-- --update --id 150"
# Storage/Backend-Auswahl
assert_out "Storage automatisch gewählt: local ("
assert_out "Thin-Pool hatte nicht genug Platz/Reserve"
# pct create
assert_calls 1 "pct create 150"
assert_calls 1 "--hostname daily-planner"
assert_calls 1 "--cores 1"
assert_calls 1 "--memory 512"
assert_calls 1 "--swap 512"
assert_calls 1 "--rootfs local:4"
assert_calls 1 "--unprivileged 1"
assert_calls 1 "--features nesting=1,keyctl=1"
assert_calls 1 "--onboot 1"
assert_calls 1 "--start 1"
assert_calls 1 "--net0 name=eth0,bridge=vmbr0,ip=dhcp"
assert_fcontains "$HS/ct_150.create" "TEMPLATE=local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst"
# In-Container-Installation
assert_log "ca-certificates"; assert_log "curl"; assert_log "gnupg"; assert_log "git"; assert_log "nodejs"
assert_calls 1 "https://deb.nodesource.com/setup_22.x"
assert_calls 1 "useradd --system --home-dir"
assert_log "clone https://github.com/bemorin/planner.git main"
assert_file "$BASE_MOCK/package.json"
assert_file "$DIST_MOCK/index.html"
assert_file "$DIST_MOCK/manifest.webmanifest"
assert_file "$DIST_MOCK/styles.css"
assert_fcontains "$DIST_MOCK/styles.css" "DailyPlanner-Proxmox: mobile touch hardening"
assert_fcontains "$DIST_MOCK/styles.css" "font-size: 16px !important"
assert_fcontains "$DIST_MOCK/styles.css" "overflow-x: clip"
assert_fcontains "$DIST_MOCK/welcome/landing.css" ".rp { overflow-x: clip; }"
assert_fcontains "$DIST_MOCK/contact/contact.css" "font-size: 16px !important"
assert_fcontains "$DIST_MOCK/legal/legal.css" "overflow-x: clip"
assert_file "$CUR_DIR/installer.log"
# Unit
assert_file "$UNIT_PATH"
assert_fcontains "$UNIT_PATH" "ExecStart=/usr/bin/node /opt/daily-planner/scripts/serve.mjs --dist --lan --port 8080"
assert_fcontains "$UNIT_PATH" "User=daily-planner"
assert_fcontains "$UNIT_PATH" "WorkingDirectory=/opt/daily-planner"
assert_fcontains "$UNIT_PATH" "Restart=always"
assert_fcontains "$UNIT_PATH" "ProtectSystem=strict"
assert_fcontains "$UNIT_PATH" "After=network-online.target"
if [[ -f "$UNIT_SOURCE" ]] && diff -q "$UNIT_SOURCE" "$UNIT_PATH" >/dev/null 2>&1; then
    pass "Unit == deploy/dailyplanner.service"
else
    fail "Unit weicht von deploy/dailyplanner.service ab"
fi
# Service
if /bin/grep -qx "daily-planner.service" "$HS/enabled_units" 2>/dev/null; then pass "Service enabled (Autostart)"
else fail "Service nicht enabled"; fi
assert_calls 1 "systemctl restart daily-planner"
assert_calls 1 "timedatectl set-timezone Europe/Berlin"
# Health
assert_calls 1 "http://10.120.5.42:8080/"
assert_out "Service daily-planner ist aktiv"
assert_out "HTTP 200 (Daily Planner)"

t "Default-Installation: pvesm-Fixture wie Live-Host (thin 32,6 GB frei von 157 GB)"
reset_state
ec=$(run_installer "${INSTALL_ARGS[@]}"); assert_exit 0 "$ec"
assert_out "Storage automatisch gewählt: local (9.9 GB frei)" 2>/dev/null || true
assert_calls 1 "--rootfs local:4"
assert_no_calls "--rootfs local-lvm:4"

t "Storage: Thin-Pool mit genug Reserve wird bevorzugt"
reset_state
cat > "$HS/pvesm_rows" <<'ROWS'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local             dir     active        71126168        57067400        10400016   80.23%
local-lvm     lvmthin     active       165195776        20000000       140000000   20.00%
ROWS
ec=$(run_installer "${INSTALL_ARGS[@]}"); assert_exit 0 "$ec"
assert_out "Storage automatisch gewählt: local-lvm (Thin-Pool"
assert_calls 1 "--rootfs local-lvm:4"

t "Storage: nirgends genug Platz → Abbruch vor pct create"
reset_state
cat > "$HS/pvesm_rows" <<'ROWS'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local             dir     active        71126168        69000000         1000000   97.00%
local-lvm     lvmthin     active       165195776       130000000        30000000   80.00%
ROWS
ec=$(run_installer "${INSTALL_ARGS[@]}"); assert_exit 1 "$ec"
assert_out "Kein Storage hat genug freien Platz"
assert_no_calls "pct create"

t "--storage explizit (gültig) und ungültig"
reset_state
ec=$(run_installer "${INSTALL_ARGS[@]}" --storage local); assert_exit 0 "$ec"
assert_out "explizit vorgegeben"; assert_calls 1 "--rootfs local:4"
reset_state
ec=$(run_installer "${INSTALL_ARGS[@]}" --storage nope); assert_exit 1 "$ec"
assert_out "existiert nicht oder unterstützt kein rootdir"

t "Template-Fallback auf Debian 12 (13 fehlt, Download nötig)"
reset_state
rm -f "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst" "$HS/templates/debian-12-standard_12.12-1_amd64.tar.zst"
cat > "$HS/pveam_available" <<'AV'
system debian-12-standard_12.12-1_amd64.tar.zst
system debian-12-standard_12.12-1_arm64.tar.zst
AV
ec=$(run_installer "${INSTALL_ARGS[@]}"); assert_exit 0 "$ec"
assert_calls 1 "pveam download local debian-12-standard_12.12-1_amd64.tar.zst"
assert_fcontains "$HS/ct_150.create" "TEMPLATE=local:vztmpl/debian-12-standard_12.12-1_amd64.tar.zst"

t "Optionen: --hostname --ip --gateway --cores --memory --disk --swap --storage"
reset_state
ec=$(run_installer --non-interactive --id 151 --hostname planner-test --ip 10.120.1.55/24 \
      --gateway 10.120.1.1 --cores 2 --memory 1024 --disk 8 --swap 256 --storage local-lvm); assert_exit 0 "$ec"
assert_calls 1 "pct create 151"
assert_calls 1 "--hostname planner-test"
assert_calls 1 "--cores 2"
assert_calls 1 "--memory 1024"
assert_calls 1 "--swap 256"
assert_calls 1 "--rootfs local-lvm:8"
assert_calls 1 "--net0 name=eth0,bridge=vmbr0,ip=10.120.1.55/24,gw=10.120.1.1"
assert_out "CTID      : 151 (planner-test)"

t "Port-Option --port 8081 (und Status erkennt Port aus Unit)"
reset_state
ec=$(run_installer --non-interactive --id 152 --port 8081); assert_exit 0 "$ec"
assert_fcontains "$UNIT_PATH" "--port 8081"
assert_out "http://10.120.5.42:8081/"
ec=$(run_installer --status --id 152); assert_exit 0 "$ec"
assert_out "HTTP /    : 200"
assert_out "URL       : http://10.120.5.42:8081/"
assert_no_out "URL       : http://10.120.5.42:8080/"

t "nextid belegt → nächste freie ID"
reset_state
echo "125" > "$HS/nextid"
echo "125 running daily-planner" >> "$HS/ct_list"
echo "running" > "$HS/ct_125.status"; echo "daily-planner" > "$HS/ct_125.hostname"
echo "1" > "$HS/ct_125.onboot"; echo "local:125/vm-125-disk-0,size=4G" > "$HS/ct_125.rootfs"
ec=$(run_installer --non-interactive); assert_exit 0 "$ec"
assert_calls 1 "pct create 126"
assert_out "CTID      : 126 (daily-planner)"

t "CTID/CPU/RAM/DISK via Umgebungsvariablen"
reset_state
ec=$(run_installer_env "CTID=153 CPU=2 RAM=768 DISK=6" --non-interactive); assert_exit 0 "$ec"
assert_calls 1 "pct create 153"
assert_calls 1 "--memory 768"
assert_calls 1 "--rootfs local:6"

# ════════════════ C. Idempotenz, Status, Update ════════════════
t "Status: laufende Installation"
reset_state
ec=$(run_installer "${INSTALL_ARGS[@]}"); assert_exit 0 "$ec"
ec=$(run_installer --status --id 150); assert_exit 0 "$ec"
assert_out "Zustand   : running"
assert_out "onboot    : 1"
assert_out "Service   : active"
assert_out "HTTP /    : 200"
assert_out "Version   : 1.40.2 (abc1234)"

t "Status ohne --id findet CT per Hostname"
reset_state
ec=$(run_installer "${INSTALL_ARGS[@]}"); assert_exit 0 "$ec"
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "CTID      : 150 (daily-planner)"

t "Status: keine Installation → Exit 1"
reset_state
ec=$(run_installer --status); assert_exit 1 "$ec"
assert_out "Keine Daily Planner-Installation gefunden"

t "Update --id (fetch, reset, rebuild, restart)"
reset_state
ec=$(run_installer "${INSTALL_ARGS[@]}"); assert_exit 0 "$ec"
ec=$(run_installer --update --id 150); assert_exit 0 "$ec"
assert_out "Update abgeschlossen"
assert_out "HTTP 200 (Daily Planner)"
assert_log "fetch main"
assert_log "reset"
assert_calls 1 "systemctl restart daily-planner"
if [[ "$(/bin/grep -c '^build ' "$HS/builds.log" 2>/dev/null || true)" -ge 2 ]]; then pass "Build erneut gelaufen (2×)"
else fail "Build nicht erneut gelaufen"; fi
ec=$(run_installer --status --id 150); assert_exit 0 "$ec"
assert_out "Version   : 1.40.2 (feed123)"

t "Update ohne --id findet CT per Hostname"
reset_state
ec=$(run_installer "${INSTALL_ARGS[@]}"); assert_exit 0 "$ec"
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_out "Aktualisiere Daily Planner"
assert_out "Update abgeschlossen"

t "Update: gestoppter CT wird gestartet"
reset_state
ec=$(run_installer "${INSTALL_ARGS[@]}"); assert_exit 0 "$ec"
pct_stop() {
    ( HARNESS_STATE="$HS" PATH="$HOSTBIN:/usr/bin:/bin" pct stop 150 ) >/dev/null 2>&1
}
pct_stop
assert_calls 1 "pct status 150"
ec=$(run_installer --update --id 150); assert_exit 0 "$ec"
assert_calls 1 "pct start 150"
assert_out "Update abgeschlossen"

t "Update: Ziel fehlt im CT → Fehlerkette"
reset_state
echo "150 running daily-planner" >> "$HS/ct_list"
echo "running" > "$HS/ct_150.status"; echo "daily-planner" > "$HS/ct_150.hostname"
echo "1" > "$HS/ct_150.onboot"; echo "local:150/vm-150-disk-0,size=4G" > "$HS/ct_150.rootfs"
# kein /opt/daily-planner/.git im Mock-Root
ec=$(run_installer --update --id 150); assert_nonzero "$ec"
assert_out "Keine Daily-Planner-Installation unter"
assert_out "FEHLER"
assert_out "Phase     : Update"

t "Idempotent: erneuter Install-Lauf auf eigenem CT → automatisch Update"
reset_state
ec=$(run_installer "${INSTALL_ARGS[@]}"); assert_exit 0 "$ec"
ec=$(run_installer "${INSTALL_ARGS[@]}"); assert_exit 0 "$ec"
assert_out "existiert bereits"
assert_out "Update abgeschlossen"
assert_calls 1 "pct create 150"

t "Update unbekannter CT → Exit 1"
reset_state
ec=$(run_installer --update --id 999); assert_exit 1 "$ec"
assert_out "existiert nicht"

# ════════════════ D. Fehlerfälle ════════════════
t "pct create schlägt fehl → Fehlerkette mit Phase/CTID"
reset_state
touch "$HS/create_fail"
ec=$(run_installer "${INSTALL_ARGS[@]}"); assert_nonzero "$ec"
assert_out "FEHLER"; assert_out "Phase     : Container-Erstellung"; assert_out "CTID      : 150"
assert_out "mock: create fehlgeschlagen"

t "Build schlägt fehl → Diagnose (systemctl status + journalctl)"
reset_state
touch "$HS/build_fail"
ec=$(run_installer "${INSTALL_ARGS[@]}"); assert_nonzero "$ec"
assert_out "FEHLER"; assert_out "Phase     : App-Installation (Clone + Build)"
assert_calls 1 "systemctl status daily-planner"
assert_calls 1 "journalctl -u daily-planner"

t "Health-Check fehlschlägt → Exit 1 + Diagnose"
reset_state
touch "$HS/health_fail"
ec=$(run_installer "${INSTALL_ARGS[@]}"); assert_exit 1 "$ec"
assert_out "Web-UI antwortet nicht korrekt"
assert_out "HTTP 000"
assert_out "---- Diagnose ----"
assert_out "Service daily-planner ist aktiv"

t "git clone schlägt fehl"
reset_state
touch "$HS/git_clone_fail"
ec=$(run_installer "${INSTALL_ARGS[@]}"); assert_nonzero "$ec"
assert_out "FEHLER"

t "pveam download schlägt fehl (Template nicht vorhanden)"
reset_state
rm -f "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst" "$HS/templates/debian-12-standard_12.12-1_amd64.tar.zst"
printf 'system debian-13-standard_13.6-1_amd64.tar.zst\n' > "$HS/pveam_available"
touch "$HS/pveam_download_fail"
ec=$(run_installer "${INSTALL_ARGS[@]}"); assert_exit 1 "$ec"
assert_out "Template debian-13-standard"
assert_out "wurde nicht in local gefunden"

# ════════════════ E. Uninstall ════════════════
t "--uninstall ohne --yes (non-interactive) → Abbruch"
reset_state
ec=$(run_installer "${INSTALL_ARGS[@]}"); assert_exit 0 "$ec"
ec=$(run_installer --uninstall --id 150 --non-interactive); assert_exit 1 "$ec"
assert_out "--yes angeben"
assert_calls 0 "pct destroy 150"

t "--uninstall --yes → stoppen + destroy --purge"
reset_state
ec=$(run_installer "${INSTALL_ARGS[@]}"); assert_exit 0 "$ec"
ec=$(run_installer --uninstall --id 150 --yes); assert_exit 0 "$ec"
assert_out "gelöscht"
assert_calls 1 "pct stop 150"
assert_calls 1 "pct destroy 150 --purge"
if [[ ! -f "$HS/ct_150.status" ]]; then pass "CT-Status nach Destroy entfernt"
else fail "CT-Status noch vorhanden"; fi

t "--uninstall ohne --id findet CT per Hostname"
reset_state
ec=$(run_installer "${INSTALL_ARGS[@]}"); assert_exit 0 "$ec"
ec=$(run_installer --uninstall --yes); assert_exit 0 "$ec"
assert_calls 1 "pct destroy 150 --purge"

# ════════════════ F. bash -c-Aufrufmuster ($0-Fallback) ════════════════
t "bash -c: Option als \$0 (ohne --, wie im README)"
reset_state
ec=$(run_installer_bash_c --non-interactive --id 154); assert_exit 0 "$ec"
assert_calls 1 "pct create 154"
assert_out "erfolgreich installiert"

t "bash -c: mit -- Trenner"
reset_state
ec=$(run_installer_bash_c -- --non-interactive --id 155); assert_exit 0 "$ec"
assert_calls 1 "pct create 155"
assert_out "erfolgreich installiert"

# ════════════════ G. Interaktiver Modus ════════════════
t "interaktiv: Abfragen + Update-Angebot bei vorhandenem CT"
reset_state
ec=$(run_installer "${INSTALL_ARGS[@]}"); assert_exit 0 "$ec"
# Eingaben: ID 150, dann Update-Frage mit y
ec=$(printf '150\ny\n' | run_installer_stdin); assert_exit 0 "$ec"
assert_out "Aktualisiere Daily Planner"
assert_out "Update abgeschlossen"

t "interaktiv: fremde belegte ID → Fehler"
reset_state
echo "150 running admidio" >> "$HS/ct_list"
echo "running" > "$HS/ct_150.status"; echo "admidio" > "$HS/ct_150.hostname"
ec=$(printf '150\n' | run_installer_stdin); assert_exit 1 "$ec"
assert_out "bereits belegt"

# ════════════════ H. Log-Datei ════════════════
t "Installer-Logdatei wird geschrieben"
reset_state
ec=$(run_installer "${INSTALL_ARGS[@]}"); assert_exit 0 "$ec"
assert_file "$CUR_DIR/installer.log"
assert_fcontains "$CUR_DIR/installer.log" "erfolgreich installiert"

echo "════════════════════════════════════════════════════════════"
echo " Ergebnis: $PASSED bestanden, $FAILED fehlgeschlagen ($CASE_N Fälle)"
echo "════════════════════════════════════════════════════════════"
(( FAILED == 0 ))
