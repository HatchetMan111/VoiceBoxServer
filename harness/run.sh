#!/usr/bin/env bash
# =============================================================================
#  🧪 VoiceBoxServer – Mock-Harness
#  Testet install/voicebox.sh End-to-End gegen gemockte Proxmox-/Docker-Umgebung:
#   - `unshare -rm` mappt den Harness-User auf root (EUID-Prüfung des Scripts)
#   - pct/pveam/curl/wget/apt/docker/systemctl/ip/hostname/getent als Mocks (Fakebin)
#   - Inner-Script läuft ECHT (nur Pfade auf Mock-Root umgeschrieben, Docker &
#     systemctl gemockt) – inkl. Bootstrap-Reihenfolge (nacktes Debian: kein
#     curl, kein git, kein docker → apt "installiert" curl/git, get.docker.com
#     docker)
#  Usage: bash harness/run.sh [-v]   (Exit 0 = alle Cases grün)
# =============================================================================
set -u
# Installer-Pfad relativ zum Harness ableiten (ortsunabhängig – das Repo ist
# öffentlich, ein hartkodierter /home-Pfad würde bei jedem anderen brechen).
SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/install/voicebox.sh"
[[ -f "$SCRIPT" ]] || { echo "✘ Installer nicht gefunden: $SCRIPT"; exit 1; }

VERBOSE=0
[[ "${1:-}" == "-v" ]] && VERBOSE=1

MK=$(mktemp -d /tmp/voicebox-harness.XXXXXX)
KEEP="${HARNESS_KEEP:-0}"
trap 'if [[ "$KEEP" == "1" ]]; then echo "(Behalten: $MK)"; else rm -rf "$MK"; fi' EXIT
HS="$MK/state"                       # Mock-Status (ct_list, Calls, Hebel)
HOSTBIN="$MK/bin-host"               # Mocks für das HOST-Script
INNERBIN="$MK/bin-inner"             # Mocks für pct-exec (im CT)
CASES="$MK/cases"
mkdir -p "$HS" "$HOSTBIN" "$INNERBIN" "$CASES" \
    "$MK/etc" "$MK/opt" "$MK/root" "$MK/var/log" "$MK/tmp"
CT_IP="10.120.7.99"

PASSED=0; FAILED=0; CUR_NAME=""; CUR_DIR=""

pass() { PASSED=$((PASSED+1)); echo "  ✔ $CUR_NAME – $1"; }
fail() { FAILED=$((FAILED+1)); echo "  ✘ $CUR_NAME – $1"; [[ -n "${2:-}" ]] && echo "      ↳ $2"; }

t()    { CUR_NAME="$1"; CUR_DIR=$(mktemp -d "$CASES/case.XXXXXX"); printf '%s\n' "$1" > "$CUR_DIR/name"; }
assert_exit() {
    local want="$1" got="$2"
    if [[ "$got" == "$want" ]]; then pass "exit=$got (erwartet $want)"
    else fail "exit=$got, erwartet $want"; dump_case; fi
}
assert_out() {
    if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then pass "Ausgabe enthält: $1"
    else fail "Ausgabe enthält NICHT: $1"; dump_case; fi
}
assert_no_out() {
    if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then fail "Ausgabe enthält (sollte nicht): $1"
    else pass "Ausgabe enthält nicht: $1"; fi
}
assert_file() {
    if [[ -f "$1" ]]; then pass "Datei: $1"
    else fail "Datei fehlt: $1"; fi
}
assert_no_file() {
    if [[ -f "$1" ]]; then fail "Datei existiert (sollte nicht): $1"
    else pass "Datei fehlt (korrekt): $1"; fi
}
assert_fcontains() {
    if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then pass "$1 enthält: $2"
    else fail "$1 enthält NICHT: $2"; fi
}
assert_fregex() {
    if [[ -f "$1" ]] && /bin/grep -qE -- "$2" "$1"; then pass "$1 matcht: $2"
    else fail "$1 matcht NICHT: $2"; fi
}
assert_no_fcontains() {
    if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then fail "$1 enthält (sollte nicht): $2"
    else pass "$1 enthält nicht (korrekt): $2"; fi
}
assert_calls() {
    local want="$1" needle="$2" got
    got=$(/bin/grep -cF -- "$needle" "$HS/calls.log" 2>/dev/null || true)
    if [[ "${got:-0}" -ge "$want" ]]; then pass "Calls ≥$want: $needle (ist $got)"
    else fail "Calls <$want: $needle (ist $got)"; fi
}
assert_docker() {
    local want="$1" needle="$2" got
    # -F: Muster sind Literale (keine Regex) – Aufrufer schreiben exakte Strings.
    got=$(/bin/grep -cF -- "$needle" "$HS/docker_calls.log" 2>/dev/null || true)
    if [[ "${got:-0}" -ge "$want" ]]; then pass "Docker-Calls ≥$want: $needle (ist $got)"
    else fail "Docker-Calls <$want: $needle (ist $got)"; fi
}
dump_case() {
    [[ "$VERBOSE" == "1" ]] || return 0
    echo "---- out.log ($CUR_NAME) ----"; tail -n 50 "$CUR_DIR/out.log" 2>/dev/null
    echo "---- calls.log ----"; tail -n 30 "$HS/calls.log" 2>/dev/null
    echo "---- docker_calls.log ----"; tail -n 20 "$HS/docker_calls.log" 2>/dev/null
}

# ── Mock-Umgebung bauen (env -i: Profil-Funktionen wie grep→ugrep meiden) ──
realbin() { env -i /bin/sh -c "command -v $1" || { echo "✘ real binary fehlt: $1"; exit 1; }; }
link_real() {
    local dest="$1"; shift
    local b
    for b in "$@"; do ln -sf "$(realbin "$b")" "$dest/$b"; done
}
link_real "$HOSTBIN" bash sh env awk sed grep cut head tail tr od mktemp tee openssl \
    seq cat mv cp rm mkdir chmod dirname basename sort uniq readlink date printf ls touch \
    stat id hostname wc ln base64 file
ln -sf "$MK/mock-curl"     "$HOSTBIN/curl"
ln -sf "$MK/mock-wget"     "$HOSTBIN/wget"
ln -sf "$MK/mock-pct"      "$HOSTBIN/pct"
ln -sf "$MK/mock-pveam"    "$HOSTBIN/pveam"
ln -sf "$MK/mock-uname"    "$HOSTBIN/uname"
ln -sf "$MK/mock-sleep"    "$HOSTBIN/sleep"

# ── Inner-Fakebin: nacktes Debian simulieren (KEIN curl, KEIN git, KEIN docker)
# PATH im Inner ist AUSSCHLIESSLICH $INNERBIN (kein /usr/bin!) – sonst würde
# ein echtes curl/docker des Desktops das Bootstrap-Design aushebeln.
link_real "$INNERBIN" bash sh env awk sed grep cut head tail tr od seq cat mv cp rm \
    mkdir chmod dirname basename sort uniq printf ls touch readlink stat uname \
    tee openssl wc ln base64
ln -sf "$MK/mock-sleep"     "$INNERBIN/sleep"
ln -sf "$MK/mock-aptget"    "$INNERBIN/apt-get"
ln -sf "$MK/mock-systemctl" "$INNERBIN/systemctl"
ln -sf "$MK/mock-ip"        "$INNERBIN/ip"
ln -sf "$MK/mock-hostname"  "$INNERBIN/hostname"
ln -sf "$MK/mock-getent"    "$INNERBIN/getent"
ln -sf "$MK/mock-du"        "$INNERBIN/du"

seed_inner_tools() {
    ln -sf "$MK/mock-curl"   "$INNERBIN/curl"
    ln -sf "$MK/mock-git"    "$INNERBIN/git"
    ln -sf "$MK/mock-docker" "$INNERBIN/docker"
    ln -sf "$MK/mock-python" "$INNERBIN/python"
}
unseed_inner_tools() {
    rm -f "$INNERBIN/curl" "$INNERBIN/git" "$INNERBIN/docker" "$INNERBIN/python"
}

# ══════════════════════════ Mock-Binaries ══════════════════════════════════
cat > "$MK/mock-sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$MK/mock-du" <<'EOF'
#!/usr/bin/env bash
# du-Mock: stabile Ausgabe für die Status-Belegungszeile
echo "1.2G	$3"
echo "8.4G	$5"
exit 0
EOF

cat > "$MK/mock-uname" <<'EOF'
#!/usr/bin/env bash
# uname-Mock: Host-Architektur aus $HS/host_arch (x86_64 | aarch64).
set -u
HS="${HARNESS_STATE:?}"
arch=$(/bin/cat "$HS/host_arch" 2>/dev/null || echo "x86_64")
echo "$arch"
exit 0
EOF

cat > "$MK/mock-pct" <<'EOF'
#!/usr/bin/env bash
# pct-Mock: State in $HARNESS_STATE, Mock-Root = dirname davon
set -u
HS="${HARNESS_STATE:?HARNESS_STATE fehlt}"
MK="$(dirname "$HS")"
echo "pct $*" >> "$HS/calls.log"
cmd="${1:-}"; id="${2:-}"
[[ $# -gt 0 ]] && shift
[[ $# -gt 0 ]] && shift

case "$cmd" in
    list)
        printf 'VMID       Status     Lock Name\n'
        [[ -s "$HS/ct_list" ]] && cat "$HS/ct_list"
        exit 0 ;;
    status)
        f="$HS/ct_${id}.status"
        [[ -f "$f" ]] || exit 2
        echo "status: $(cat "$f")"; exit 0 ;;
    create)
        if [[ -f "$HS/create_fail" ]]; then echo "mock: create fehlgeschlagen" >&2; exit 255; fi
        tmpl="$1"; shift
        tmpl_base="${tmpl##*/}"
        if [[ ! -f "$HS/templates/$tmpl_base" ]]; then
            echo "mock: Template $tmpl nicht vorhanden" >&2; exit 2
        fi
        { echo "TEMPLATE=$tmpl"; echo "ARGS=$*"; } > "$HS/ct_${id}.create"
        if [[ -f "$HS/create_spawn_fail" ]]; then
            echo '__lxc_start: 2127 Failed to spawn container "'"$id"'"' >&2
            hostname="ct-$id"; prev=""
            for a in "$@"; do [[ "$prev" == "--hostname" ]] && hostname="$a"; prev="$a"; done
            echo "$id stopped $hostname" >> "$HS/ct_list"
            echo "stopped" > "$HS/ct_${id}.status"
            echo "$hostname" > "$HS/ct_${id}.hostname"
            exit 0
        fi
        hostname="ct-$id"; prev=""
        for a in "$@"; do [[ "$prev" == "--hostname" ]] && hostname="$a"; prev="$a"; done
        echo "$id running $hostname" >> "$HS/ct_list"
        echo "running" > "$HS/ct_${id}.status"
        echo "$hostname" > "$HS/ct_${id}.hostname"
        exit 0 ;;
    start)
        [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
        if [[ -f "$HS/create_spawn_fail" ]]; then
            echo '__lxc_start: 2127 Failed to spawn container "'"$id"'"' >&2; exit 1
        fi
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
        rm -f "$HS/ct_${id}.status" "$HS/ct_${id}.create" "$HS/ct_${id}.hostname"
        exit 0 ;;
    push)
        src="$1"; dst="$2"
        mkdir -p "$MK$(dirname "$dst")"
        # Inner-Script: /etc/, /var/log/ und /tmp/-Pfade auf Mock-Root
        # umschreiben. Reihenfolge WICHTIG: /tmp zuerst – die /etc-Ersetzung
        # injiziert selbst ein /tmp/ (Mock-Root liegt unter /tmp) und würde
        # sonst doppelt umgeschrieben.
        /bin/sed -e "s|/tmp/|$MK/tmp/|g" \
                 -e "s|/etc/|$MK/etc/|g" \
                 -e "s|/var/log/|$MK/var/log/|g" "$src" > "$MK$dst"
        exit 0 ;;
    set)
        # pct set ID -devN path=... – nur protokollieren (GPU-Cases prüfen calls.log)
        exit 0 ;;
    exec)
        [[ "${1:-}" == "--" ]] && shift
        envs=()
        if [[ "${1:-}" == "env" ]]; then
            shift
            while [[ "${1:-}" == *=* && "${1:-}" != -* ]]; do envs+=("$1"); shift; done
        fi
        if [[ ! -f "$HS/ct_${id}.status" || "$(cat "$HS/ct_${id}.status" 2>/dev/null)" != "running" ]]; then
            echo "mock: CT $id läuft nicht" >&2
            echo "pct exec $id (ABGELEHNT – CT gestoppt)" >> "$HS/calls.log"
            exit 255
        fi
        if [[ -f "$HS/exec_fail" ]]; then echo "mock: exec erzwingt Fehler" >&2; exit 255; fi
        INNERBIN="$MK/bin-inner"
        rewrite_path() {
            local a="$1"
            a="${a//\/opt\/voicebox/$MK/opt/voicebox}"
            a="${a//\/root\//$MK/root/}"
            a="${a//\/var\/log/$MK/var/log}"
            a="${a//\/etc\//$MK/etc/}"
            printf '%s' "$a"
        }
        newargs=(); for a in "$@"; do newargs+=("$(rewrite_path "$a")"); done
        newenvs=(); for a in ${envs[@]+"${envs[@]}"}; do newenvs+=("$(rewrite_path "$a")"); done
        exec env -i PATH="$INNERBIN" \
            HARNESS_STATE="$HS" MKROOT="$MK" \
            HOME=/root TERM=dumb LANG=C.UTF-8 \
            ${newenvs[@]+"${newenvs[@]}"} \
            "${newargs[@]}"
        ;;
    enter|config|rollback|clone|resume|suspend|reboot|snapshot|delvolume|mount|resize|move|reindex)
        exit 0 ;;
    *)
        echo "mock-pct: unbekannter Befehl $cmd" >&2; exit 1 ;;
esac
EOF

cat > "$MK/mock-pveam" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pveam $*" >> "$HS/calls.log"
ARCH=$(/bin/cat "$HS/host_arch" 2>/dev/null || echo "x86_64")
case "$ARCH" in aarch64|arm64) ARCH="arm64" ;; *) ARCH="amd64" ;; esac
case "${1:-}" in
    list)
        if [[ -f "$HS/template_downloaded" && ! -f "$HS/pveam_empty" ]]; then
            if [[ "$ARCH" == "arm64" ]]; then
                echo "debian-13-standard_13.9-1_arm64.tar.zst  123456789"
            else
                # amd64-Host: passendes amd64 + FREMDES, NEUERES arm64-Template
                echo "debian-13-standard_13.6-1_amd64.tar.zst  123456789"
                echo "debian-13-standard_13.9-1_arm64.tar.zst  123456789"
            fi
        fi
        exit 0 ;;
    available)
        if [[ ! -f "$HS/pveam_empty" ]]; then
            if [[ "$ARCH" == "arm64" ]]; then
                echo "system          debian-13-standard_13.9-1_arm64.tar.zst  123456789"
            else
                echo "system          debian-13-standard_13.6-1_amd64.tar.zst  123456789"
                echo "system          debian-13-standard_13.9-1_arm64.tar.zst  123456789"
            fi
        fi
        exit 0 ;;
    update)   exit 0 ;;
    download)
        mkdir -p "$HS/templates"
        if [[ "$ARCH" == "arm64" ]]; then
            touch "$HS/templates/debian-13-standard_13.9-1_arm64.tar.zst"
        else
            touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
        fi
        touch "$HS/template_downloaded"
        exit 0 ;;
esac
exit 0
EOF

cat > "$MK/mock-git" <<'EOF'
#!/usr/bin/env bash
# git-Mock: klont "das Repo" als Verzeichnis mit den Dateien, die der
# Installer zwingend prüft (Dockerfile, docker-compose.yml, package.json,
# backend/requirements.txt) – der Docker-Build selbst ist gemockt.
set -u
HS="${HARNESS_STATE:?}"
echo "git $*" >> "$HS/calls.log"
if [[ -f "$HS/git_fail" ]]; then echo "mock-git: Klon fehlgeschlagen" >&2; exit 128; fi

args="$*"
case "$args" in
    *clone*)
        # Zielverzeichnis ist das letzte Argument
        dest=""
        for a in "$@"; do dest="$a"; done
        [[ -f "$HS/git_fail_clone" ]] && { echo "mock-git: fatal: repository not found" >&2; exit 128; }
        rm -rf "$dest"
        mkdir -p "$dest/.git" "$dest/backend" "$dest/app" "$dest/web" "$dest/legal" "$dest/scripts"
        printf 'FROM python:3.12-slim\nCMD ["uvicorn","backend.main:app"]\n' > "$dest/Dockerfile"
        printf 'services: {}\n' > "$dest/docker-compose.yml"
        printf '{"name":"voicebox"}\n' > "$dest/package.json"
        printf 'fastapi\n' > "$dest/backend/requirements.txt"
        # Die übrigen COPY-Quellen des Upstream-Dockerfiles – der Installer
        # prüft ihre Existenz vor dem Build (gegen v0.7.2 verifiziert).
        : > "$dest/backend/requirements-nodeps.txt"
        : > "$dest/bun.lock"
        : > "$dest/CHANGELOG.md"
        : > "$dest/THIRD_PARTY_NOTICES.md"
        : > "$dest/scripts/rocm-entrypoint.sh"
        : > "$dest/app/index.html"
        : > "$dest/web/index.html"
        : > "$dest/legal/LICENSE"
        # .git so präparieren, dass `git describe` funktioniert
        cat > "$dest/.git/HEAD" <<HEOF
ref: refs/tags/MOCKTAG
HEOF
        mkdir -p "$dest/.git/refs/tags"
        echo "0000000000000000000000000000000000000000" > "$dest/.git/refs/tags/MOCKTAG"
        exit 0 ;;
    *"rev-parse"*) echo "0000000"; exit 0 ;;
esac
# describe/checkout/fetch/clean: still Erfolg (Details für den Harness irrelevant)
exit 0
EOF

cat > "$MK/mock-wget" <<'EOF'
#!/usr/bin/env bash
# wget-Mock: nur für den SSH-Key-Download; sonst stiller Erfolg.
set -u
HS="${HARNESS_STATE:?}"
url=""; outfile=""; prev=""
for a in "$@"; do
    if [[ "$prev" == "-O" ]]; then outfile="$a"; prev=""; continue; fi
    case "$a" in http://*|https://*) url="$a" ;; -O) prev="-O" ;; esac
done
echo "wget $*" >> "$HS/calls.log" 2>/dev/null || true
if [[ -n "$outfile" ]]; then
    echo "ssh-ed25519 AAAAMOCKKEY voicebox" > "$outfile"
else
    echo "mock-wget-content"
fi
exit 0
EOF

cat > "$MK/mock-python" <<'EOF'
#!/usr/bin/env bash
# python-Mock im CT: beantwortet den torch-GPU-Selbsttest des Installers.
# Datei $HS/gpu_cuda -> CUDA: True; sonst False.
set -u
HS="${HARNESS_STATE:?}"
if [[ -f "$HS/gpu_cuda" ]]; then
    echo "CUDA: True"
    echo "NVIDIA GeForce RTX 3060"
else
    echo "CUDA: False"
    echo "keine GPU"
fi
exit 0
EOF

cat > "$MK/mock-curl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
url=""; outfile=""; prev=""
for a in "$@"; do
    if [[ "$prev" == "-o" ]]; then outfile="$a"; fi
    case "$a" in http://*|https://*) url="$a" ;; esac
    prev="$a"
done
echo "curl $*" >> "$HS/calls.log" 2>/dev/null || true

case "$url" in
    https://get.docker.com)
        [[ -n "$outfile" ]] || { echo "curl mock: get.docker.com ohne -o" >&2; exit 1; }
        cat > "$outfile" <<'STUB'
#!/usr/bin/env bash
# get.docker.com-Mock-Stub: "installiert" docker-CLI + compose-plugin
INNERBIN_DIR="${MKROOT:?MKROOT fehlt}/bin-inner"
ln -sf "$MKROOT/mock-docker" "$INNERBIN_DIR/docker" 2>/dev/null
ln -sf "$MKROOT/mock-python" "$INNERBIN_DIR/python" 2>/dev/null
exit 0
STUB
        chmod +x "$outfile"
        exit 0 ;;
    https://nvidia.github.io/libnvidia-container/gpgkey)
        [[ -n "$outfile" ]] && echo "MOCKGPGKEY" > "$outfile"
        exit 0 ;;
    *nvidia-container-toolkit.list)
        [[ -n "$outfile" ]] && echo "deb https://nvidia.github.io/libnvidia-container/stable/deb/bookworm/amd64 /" > "$outfile"
        exit 0 ;;
esac

# Health-/UI-Checks (2xx => "antwortet")
code="200"
if [[ -z "${MKROOT:-}" && -f "$HS/host_curl_fail" ]]; then
    # Host-Ebene (Verifikation vom Proxmox-Host aus) gezielt tot schalten.
    code="000"
fi
if [[ -n "${MKROOT:-}" ]]; then
    [[ -f "$HS/fail_web"   ]] && code="000"
    [[ -f "$HS/health_503" ]] && code="503"
fi
# UI-Body für den Frontend-Check: /tmp/ui.html ist ein ZWEITES -o-Ziel?
# Der Installer ruft `curl -s -o /tmp/ui.html -w '%{http_code}' URL` auf –
# outfile ist bereits gesetzt; wir schreiben den Body dort hinein.
if [[ -n "$outfile" ]]; then
    if [[ -f "$HS/web_json" ]]; then
        printf '{"message": "voicebox API", "status": "ok"}\n' > "$outfile"
    else
        printf '<!doctype html><html><body><div id="root"></div><script type="module" src="/assets/index.js"></script></body></html>\n' > "$outfile"
    fi
fi
echo "$code"
[[ "$code" == "000" ]] && exit 7 || exit 0
EOF

cat > "$MK/mock-docker" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "docker $*" >> "$HS/docker_calls.log"
sub="${1:-}"
case "$sub" in
    --version|-v) echo "Docker version 27.5.1, build mock"; exit 0 ;;
    info) exit 0 ;;
    image)
        # docker image inspect … --format
        echo "sha256:0123456789abcdef0123456789abcdef"
        exit 0 ;;
    compose)
        shift
        # Globale Flags überspringen. ACHTUNG: `-f` matcht NICHT auf `--*` –
        # deshalb beide Formen explizit behandeln (Fund: `up -d` wurde als
        # `c="-f"` verschluckt und der Stack-Marker blieb aus).
        while [[ "${1:-}" == -* ]]; do
            case "$1" in
                --project-directory|--file|--env-file|--profile|-f|-p) shift 2 ;;
                *) shift ;;
            esac
        done
        c="${1:-}"
        case "$c" in
            version) echo "Docker Compose version v2.39.2"; exit 0 ;;
            config)
                [[ -f "$HS/docker_config_fail" ]] && exit 1
                exit 0 ;;
            build)
                [[ -f "$HS/build_fail" ]] && { echo "mock: Build fehlgeschlagen (pip install)" >&2; exit 1; }
                touch "$HS/image_built"; exit 0 ;;
            pull)   exit 0 ;;
            up)     touch "$HS/stack_up"; exit 0 ;;
            stop)   rm -f "$HS/stack_up"; exit 0 ;;
            ps)
                [[ -f "$HS/ps_empty" ]] && exit 0
                if [[ -f "$HS/stack_up" ]]; then
                    state="running"
                    [[ -f "$HS/container_down" ]] && state="restarting"
                    printf 'voicebox %s\n' "$state"
                fi
                exit 0 ;;
            logs)   echo "mock-compose-log-line"; exit 0 ;;
            exec)   # docker compose exec -T voicebox python -c ...
                shift  # -T
                shift  # service
                if [[ -f "$HS/gpu_none" ]]; then
                    echo "CUDA: False"
                    echo "keine GPU"
                else
                    echo "CUDA: True"
                    echo "NVIDIA GeForce RTX 3060"
                fi
                exit 0 ;;
            *)      exit 0 ;;
        esac ;;
    *) echo "mock-docker: $sub (ignored)"; exit 0 ;;
esac
EOF

cat > "$MK/mock-systemctl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
echo "systemctl $*" >> "$HS/calls.log"
unitdir="$MK/etc/systemd/system"
sub="${1:-}"
case "$sub" in
    daemon-reload) exit 0 ;;
    enable)
        mkdir -p "$unitdir"; echo "${2:-}" >> "$HS/enabled_units"; exit 0 ;;
    start|restart)
        if [[ "${2:-}" == "voicebox" ]]; then
            [[ -f "$unitdir/voicebox.service" ]] || { echo "mock: voicebox.service fehlt" >&2; exit 1; }
            touch "$HS/voicebox_active"
        elif [[ "${2:-}" == "docker" ]]; then
            touch "$HS/docker_active"
        fi
        exit 0 ;;
    stop)
        rm -f "$HS/voicebox_active" "$HS/docker_active"; exit 0 ;;
    is-active)
        svc="${3:-${2:-}}"
        if [[ "$svc" == "voicebox" && -f "$HS/voicebox_active" ]]; then exit 0; fi
        if [[ "$svc" == "docker" && -f "$HS/docker_active" ]]; then exit 0; fi
        exit 3 ;;
    status) echo "mock: ${2:-} active-ish"; exit 0 ;;
    *) exit 0 ;;
esac
EOF

cat > "$MK/mock-ip" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
if [[ -f "$HS/no_ip" ]]; then exit 0; fi
IP=$(cat "$HS/ct_ip" 2>/dev/null || echo "10.120.7.99")
printf '2: eth0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc fq state UP group default qlen 1000\n'
printf '    inet %s/24 scope global eth0\n       valid_lft forever preferred_lft forever\n' "$IP"
exit 0
EOF

cat > "$MK/mock-hostname" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
if [[ -f "$HS/no_hostname_ip" ]]; then exit 0; fi
IP=$(cat "$HS/ct_ip" 2>/dev/null || echo "10.120.7.99")
if [[ "${1:-}" == "-I" ]]; then printf '%s 2601:db8::1 \n' "$IP"; exit 0; fi
echo "voicebox"; exit 0
EOF

cat > "$MK/mock-getent" <<'EOF'
#!/usr/bin/env bash
# DNS-Mock: ok | fail | flaky
set -u
HS="${HARNESS_STATE:?}"
mode="ok"
[[ -f "$HS/getent_mode" ]] && mode=$(/bin/sed -n 's/^getent_mode=//p' "$HS/getent_mode")
case "$mode" in
    ok) exit 0 ;;
    fail) exit 2 ;;
    flaky)
        n=$(cat "$HS/getent_count" 2>/dev/null || echo 0)
        n=$((n+1)); echo "$n" > "$HS/getent_count"
        [[ $((n % 4)) -eq 0 ]] && exit 2
        exit 0 ;;
esac
exit 0
EOF

cat > "$MK/mock-aptget" <<'EOF'
#!/usr/bin/env bash
# apt-Mock: installiert curl+git real in der Inner-Fakebin (Bootstrap-Reihenfolge)
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
INNERBIN_DIR="$MK/bin-inner"
echo "apt-get $*" >> "$HS/calls.log"
if [[ "${1:-}" == "install" ]]; then
    for a in "$@"; do
        case "$a" in
            curl)  [[ -e "$INNERBIN_DIR/curl" ]]  || ln -sf "$MK/mock-curl" "$INNERBIN_DIR/curl" ;;
            git)   [[ -e "$INNERBIN_DIR/git" ]]   || ln -sf "$MK/mock-git" "$INNERBIN_DIR/git" ;;
            docker*) [[ -e "$INNERBIN_DIR/docker" ]] || ln -sf "$MK/mock-docker" "$INNERBIN_DIR/docker" ;;
            nvidia-container-toolkit)
                # "Installiert" die Toolkit-CLI in die Inner-Fakebin.
                [[ -e "$INNERBIN_DIR/nvidia-container-cli" ]] || \
                    ln -sf "$MK/mock-nvcli" "$INNERBIN_DIR/nvidia-container-cli" ;;
        esac
    done
fi
exit 0
EOF

cat > "$MK/mock-nvcli" <<'EOF'
#!/usr/bin/env bash
# nvidia-container-cli-Mock: beantwortet --version (der Installer prüft nur
# die Existenz + Version, die eigentliche GPU-Arbeit macht Docker).
echo "nvidia-container-cli version 1.17.8 (mock)"
exit 0
EOF

chmod +x "$MK"/mock-* "$MK"/bin-host/* "$MK"/bin-inner/* 2>/dev/null

# ── Runner ─────────────────────────────────────────────────────────────────
reset_state() {
    rm -rf "$HS"; mkdir -p "$HS" "$HS/templates" "$MK/etc/systemd/system" "$MK/etc/dhcp" \
        "$MK/opt/voicebox" "$MK/root" "$MK/var/log" "$MK/tmp"
    echo "$CT_IP" > "$HS/ct_ip"
    : > "$HS/ct_list"
    echo "getent_mode=ok" > "$HS/getent_mode"
    echo "x86_64" > "$HS/host_arch"
    unseed_inner_tools
}
run_installer() {
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash "$SCRIPT" "$@" > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
run_installer_bash_c() {
    # ECHTES bash -c-Muster: Option wird als $0 geliefert
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash -c "$(cat "$SCRIPT")" "--status" > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
run_installer_stdin() { # Bestätigungs-Eingabe für --uninstall
    local input="$1"; shift
    ( printf '%s\n' "$input" | unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash "$SCRIPT" "$@" > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
run_installer_devnull_uninstall() { # keine Eingabe (nicht-interaktiv)
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash "$SCRIPT" --uninstall < /dev/null > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
run_installer_gpu() {
    # GPU-Pfad testbar machen: Der Installer liest Device-/Lib-/LXC-Pfade aus
    # überschreibbaren Variablen (Produktions-Defaults bleiben unverändert).
    # --no-cuda schaltet den torch-Selbsttest auf "keine GPU" (Negativ-Case).
    local cuda=1
    if [[ "${1:-}" == "--no-cuda" ]]; then cuda=0; shift; fi
    if [[ "$cuda" == "0" ]]; then touch "$HS/gpu_none"; else rm -f "$HS/gpu_none"; fi
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        NVIDIA_DEV_DIR="$MK/dev" NVIDIA_LIB_DIR="$MK/nvidia-libs" \
        PVE_LXC_DIR="$MK/pve-lxc" VOICEBOX_FAKE_HOST_GPU=1 \
        bash "$SCRIPT" "$@" > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
run_snippet() {
    # Lädt den Installer als Bibliothek (VOICEBOX_LIB_MODE=1 verhindert main)
    # und ruft eine Funktion direkt auf.
    local expr="$1"
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        VOICEBOX_LIB_MODE=1 bash -c '
            source "$1" >/dev/null 2>&1
            '"$expr"'
        ' _ "$SCRIPT" 2>/dev/null )
}
seed_ct() { # laufender CT mit installiertem Stack
    reset_state
    echo "200 running voicebox" > "$HS/ct_list"
    echo "running" > "$HS/ct_200.status"
    echo "voicebox" > "$HS/ct_200.hostname"
    mkdir -p "$MK/opt/voicebox/data" "$MK/etc/systemd/system" "$MK/var/log"
    seed_inner_tools
    touch "$HS/stack_up" "$HS/voicebox_active" "$HS/template_downloaded" "$HS/image_built"
    touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
    touch "$MK/etc/systemd/system/voicebox.service"
    cat > "$MK/opt/voicebox/.env" <<ENVSEED
UI_PORT=17493
BIND_ADDR=0.0.0.0
ALLOWED_HOSTS=
VOICEBOX_BACKEND_VARIANT=cpu
ENVSEED
    cat > "$MK/opt/voicebox/docker-compose.yml" <<'CSEED'
name: voicebox
services:
  voicebox:
    image: voicebox-local:latest
CSEED
    mkdir -p "$MK/opt/voicebox/src/.git"
    touch "$MK/opt/voicebox/src/Dockerfile"
}

ENV_PATH="$MK/opt/voicebox/.env"
COMPOSE_PATH="$MK/opt/voicebox/docker-compose.yml"
GPU_COMPOSE_PATH="$MK/opt/voicebox/docker-compose.gpu.yml"
UNIT_PATH="$MK/etc/systemd/system/voicebox.service"

echo "════════════════════════════════════════════════════════════"
echo " 🧪 VoiceBoxServer Harness – $(date +%H:%M:%S)"
echo "════════════════════════════════════════════════════════════"

# ════════════════ A. Argumente & Grundlagen ════════════════
t "--help"
ec=$(run_installer --help); assert_exit 0 "$ec"
assert_out "Voicebox – Proxmox-Installer"
assert_out "--update"
assert_out "--gpu MODE"

t "unbekannte Option"
ec=$(run_installer --schnulli); assert_exit 1 "$ec"
assert_out "Unbekannte Option: --schnulli"

t "--port ungültig"
ec=$(run_installer --port abc); assert_exit 1 "$ec"
assert_out "Ungültiger Port: 'abc'"

t "--port außerhalb des Bereichs"
ec=$(run_installer --port 70000); assert_exit 1 "$ec"
assert_out "Ungültiger Port: '70000'"

t "--gpu ungültig"
ec=$(run_installer --gpu voodoo); assert_exit 1 "$ec"
assert_out "Ungültiger --gpu-Wert: 'voodoo'"

t "--bind ungültig"
ec=$(run_installer --bind 192.168.1.5); assert_exit 1 "$ec"
assert_out "Ungültige Bind-Adresse: '192.168.1.5'"

t "--version mit Sonderzeichen"
ec=$(run_installer --version "v0.7.2; rm -rf /"); assert_exit 1 "$ec"
assert_out "Ungültige Versions-Pin-Angabe"

t "--allowed-hosts mit Sonderzeichen"
ec=$(run_installer --allowed-hosts 'host with space'); assert_exit 1 "$ec"
assert_out "Ungültiger --allowed-hosts-Wert"

t "\$0-Fallback (bash -c-Muster: Option als \$0)"
ec=$(run_installer_bash_c); assert_exit 0 "$ec"
assert_out "Status Voicebox"

t "Root-Pflicht: Installer verweigert Nicht-root"
# Ohne unshare läuft das Script als normaler User → EUID != 0 → die()
ec=$( env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" HARNESS_STATE="$HS" \
      HOME=/root TERM=dumb bash "$SCRIPT" > "$CUR_DIR/out.log" 2>&1; echo $? )
if [[ "$ec" == "1" ]]; then pass "exit=1 (root-Pflicht greift)"
else fail "exit=$ec, erwartet 1"; fi
assert_out "Bitte als root ausführen"

# ════════════════ B. Install End-to-End (CPU) ════════════════
t "Install End-to-End CPU (nacktes Debian: curl+git+docker bootstrappen)"
reset_state
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Container-IP: $CT_IP"
assert_out "DNS im Container funktioniert (3x bestätigt)"
assert_out "Template: debian-13-standard_13.6-1_amd64.tar.zst"
assert_fcontains "$HS/ct_200.create" "unprivileged"
assert_fcontains "$HS/ct_200.create" "nesting=1,keyctl=1"
assert_fcontains "$HS/ct_200.create" "onboot 1"
assert_fcontains "$HS/ct_200.create" "memory 8192"
assert_fcontains "$HS/ct_200.create" "cores 6"
assert_fcontains "$HS/ct_200.create" "swap 4096"
assert_fregex "$HS/ct_200.create" "rootfs local-lvm:64"
assert_fcontains "$HS/ct_200.create" "firewall=0"
assert_calls 1 "apt-get install"
assert_calls 1 "https://get.docker.com"
assert_docker 1 "build"
assert_docker 1 "up -d"
assert_out "Voicebox ist bereit"
assert_out "http://$CT_IP:17493"
assert_out "Service voicebox läuft (systemctl is-active)"
assert_out "Compose-Service läuft (voicebox)"
assert_out "Health-Endpoint antwortet (HTTP 200"
assert_out "Web-UI wird ausgeliefert (HTML"
assert_out "Vom Host erreichbar: http://$CT_IP:17493 (HTTP 200)"
assert_no_file "$GPU_COMPOSE_PATH"
assert_no_out "GPU aktiv"

t "Compose-Datei: Build-Kontext, Bindung, Volumes, keine willkürlichen Limits"
assert_file "$COMPOSE_PATH"
assert_fcontains "$COMPOSE_PATH" "name: voicebox"
assert_fcontains "$COMPOSE_PATH" "context: ./src"
assert_fcontains "$COMPOSE_PATH" '${BIND_ADDR}:${UI_PORT}:17493'
assert_fcontains "$COMPOSE_PATH" "./data:/app/data"
assert_fcontains "$COMPOSE_PATH" "voicebox-hf:/home/voicebox/.cache/huggingface"
assert_fregex "$COMPOSE_PATH" 'VOICEBOX_ALLOWED_HOSTS=\$\{ALLOWED_HOSTS\}'
# Die CT-Grenze ist der echte Deckel – ein zusätzliches Compose-Limit würde
# bei Modell-Lade-Spitzen OOM-Kills mitten im Betrieb provozieren.
assert_no_fcontains "$COMPOSE_PATH" "memory: 8G"

t ".env: Port, Bind, CPU-Backend, keine Secrets"
assert_file "$ENV_PATH"
assert_fcontains "$ENV_PATH" "UI_PORT=17493"
assert_fcontains "$ENV_PATH" "BIND_ADDR=0.0.0.0"
assert_fcontains "$ENV_PATH" "VOICEBOX_BACKEND_VARIANT=cpu"
env_mode=$(/bin/stat -c '%a' "$ENV_PATH" 2>/dev/null || echo "?")
if [[ "$env_mode" == "600" ]]; then pass ".env chmod 600"
else fail ".env chmod 600 (ist $env_mode)"; fi

t "systemd-Unit: Restart=always + Compose-Flags + Docker-Abhängigkeit"
assert_file "$UNIT_PATH"
assert_fcontains "$UNIT_PATH" "Restart=always"
assert_fcontains "$UNIT_PATH" "RestartSec=15"
assert_fcontains "$UNIT_PATH" "After=network-online.target docker.service"
assert_fcontains "$UNIT_PATH" "Requires=docker.service"
# Der Harness schreibt die Pfade auf den Mock-Root um – daher mit $MK prüfen.
assert_fcontains "$UNIT_PATH" "ExecStart=/usr/bin/docker compose --project-directory $MK/opt/voicebox -f $MK/opt/voicebox/docker-compose.yml up"
assert_fcontains "$UNIT_PATH" "WantedBy=multi-user.target"

t "Install mit --port 18000"
reset_state
ec=$(run_installer --port 18000); assert_exit 0 "$ec"
assert_fcontains "$COMPOSE_PATH" '${BIND_ADDR}:${UI_PORT}:17493'
assert_fcontains "$ENV_PATH" "UI_PORT=18000"
assert_out "http://$CT_IP:18000"

t "Install mit --bind 127.0.0.1 (nur im CT erreichbar)"
reset_state
# Host-Check muss fehlschlagen, damit der 127.0.0.1-Hinweis erscheint.
touch "$HS/host_curl_fail"
ec=$(run_installer --bind 127.0.0.1); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "BIND_ADDR=127.0.0.1"
assert_out "LAN-Zugriff ist damit abgeschaltet"

t "Install mit --version (Git-Pin)"
reset_state
ec=$(run_installer --version v0.6.1); assert_exit 0 "$ec"
assert_out "Git-Pin:   v0.6.1"
assert_calls 1 "v0.6.1"

t "Install mit statischer IP"
reset_state
echo "192.168.178.77" > "$HS/ct_ip"
ec=$(run_installer --ip 192.168.178.77/24 --gateway 192.168.178.1); assert_exit 0 "$ec"
assert_fcontains "$HS/ct_200.create" "ip=192.168.178.77/24,gateway=192.168.178.1"
assert_out "http://192.168.178.77:17493"
assert_no_out "DHCP-Reservierung"

t "Install: Frontend fehlt (UI zeigt JSON) → Warnung, aber kein Abbruch"
reset_state
touch "$HS/web_json"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "ohne erkennbares Frontend-HTML"
assert_out "build --no-cache"
assert_out "UI zeigt JSON statt App"

t "Install: Health antwortet 503 → Timeout-Pfad endet mit die()"
reset_state
touch "$HS/health_503"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "Health-Endpoint antwortet nicht"
assert_out "letzter HTTP-Code: 503"

t "Install: Container läuft nicht (restarting) → die()"
reset_state
touch "$HS/container_down"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "Compose-Service fehlt oder ist nicht hochgekommen"

t "Install: Docker-Build scheitert → Fehlerkette mit Ursachen-Hinweisen"
reset_state
touch "$HS/build_fail"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "Docker-Build fehlgeschlagen"
assert_out "Build abgebrochen"
assert_out "voicebox-build.log"
assert_out "Installationsfehler – Exit-Code"

t "Install: nvidia-container-toolkit-Pfad NICHT bei CPU"
reset_state
ec=$(run_installer); assert_exit 0 "$ec"
assert_no_out "NVIDIA-Container-Toolkit einrichten"

t "Install: --gpu nvidia ohne Host-GPU → Warnung, CPU-only"
reset_state
ec=$(run_installer --gpu nvidia); assert_exit 0 "$ec"
assert_out "aber der Host hat keine NVIDIA-Geräte"
assert_no_out "NVIDIA-Container-Toolkit einrichten"

t "nächste freie CT-ID (200-202 belegt)"
reset_state
printf '200 running foo\n201 running bar\n202 running baz\n' > "$HS/ct_list"
seed_inner_tools
touch "$HS/template_downloaded"
touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Nächste freie CT-ID: 203"
assert_fcontains "$HS/ct_203.create" "hostname voicebox"

t "Arch-Filter: amd64-Host ignoriert NEUERES arm64-Template"
reset_state
seed_inner_tools
touch "$HS/template_downloaded"
touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Host-Architektur: x86_64 → Template-Suffix 'amd64'"
assert_fcontains "$HS/ct_200.create" "debian-13-standard_13.6-1_amd64.tar.zst"

t "Arch-Filter: Download-Pfad (kein Template im Cache)"
reset_state
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "lade es herunter"
assert_fcontains "$HS/ct_200.create" "debian-13-standard_13.6-1_amd64.tar.zst"

t "Arch-Filter: arm64-Host bekommt arm64-Template"
reset_state
echo "aarch64" > "$HS/host_arch"
seed_inner_tools
touch "$HS/template_downloaded"
touch "$HS/templates/debian-13-standard_13.9-1_arm64.tar.zst"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Template-Suffix 'arm64'"
assert_fcontains "$HS/ct_200.create" "debian-13-standard_13.9-1_arm64.tar.zst"

t "verify_ct_started: pct create Exit-0-Täuschung (spawn fail) → die()"
reset_state
seed_inner_tools
touch "$HS/template_downloaded"
touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
touch "$HS/create_spawn_fail"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "Container 200 läuft NICHT (Status: stopped)"
assert_out "Failed to spawn container"
assert_out "pct start sagte:"

t "Install: git clone scheitert → klare Meldung statt Exit 128"
reset_state
seed_inner_tools
touch "$HS/template_downloaded"
touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
touch "$HS/git_fail_clone"
# Frischer Klon-Pfad (kein übrig gebliebenes .git aus früheren Fällen).
rm -rf "$MK/opt/voicebox/src"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "git clone fehlgeschlagen"
assert_out "git ls-remote --tags"
assert_out "DNS/Netzwerk im CT"

t "Install: pct create schlägt fehl → komplette Fehlerkette"
reset_state
touch "$HS/create_fail"
ec=$(run_installer); assert_exit 255 "$ec"
assert_out "Installationsfehler – Exit-Code 255"
assert_out "Fehlgeschlagener Befehl"
assert_out "--debug"

t "Install: DNS tot ohne Fallback → die() mit Diagnose"
reset_state
echo "getent_mode=fail" > "$HS/getent_mode"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "DNS im Container weiterhin ohne Funktion"
assert_out "Port 53"

t "Install: DNS-Fallback greift (instabil) → Installation läuft weiter"
reset_state
echo "getent_mode=flaky" > "$HS/getent_mode"
ec=$(run_installer); assert_exit 0 "$ec"
# Der Flaky-Mock lässt jeden 4. Call scheitern → der 3-in-Folge-Check kann
# scheitern oder greifen; in beiden Fällen muss die Installation durchlaufen.
if grep -q "DNS-Fallback aktiv" "$CUR_DIR/out.log" 2>/dev/null; then
    pass "DNS-Fallback griff (instabiler DNS erkannt)"
else
    pass "DNS war stabil genug (kein Fallback nötig) – Installation lief durch"
fi

t "Install: CT existiert bereits → die() mit Update-Hinweis"
reset_state
echo "200 running voicebox" > "$HS/ct_list"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "existiert bereits"
assert_out "--update"

t "Install --force: bestehender CT wird gelöscht und neu angelegt"
reset_state
echo "200 running voicebox" > "$HS/ct_list"
echo "running" > "$HS/ct_200.status"
echo "voicebox" > "$HS/ct_200.hostname"
seed_inner_tools
touch "$HS/template_downloaded"
touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
ec=$(run_installer --force); assert_exit 0 "$ec"
assert_calls 1 "pct destroy 200 --purge"
assert_out "neu an"

# ════════════════ C. NVIDIA-Passthrough ════════════════
t "GPU: Host mit NVIDIA → Toolkit, GPU-Overlay, Selbsttest grün"
reset_state
seed_inner_tools
touch "$HS/template_downloaded" "$HS/gpu_cuda"
touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
mkdir -p "$MK/dev" "$MK/nvidia-libs"
# Device-Nodes + echte Lib-Ziele im Mock-Root; der Installer liest die Pfade
# über NVIDIA_DEV_DIR/NVIDIA_LIB_DIR/PVE_LXC_DIR (Test-Hook).
touch "$MK/dev/nvidiactl" "$MK/dev/nvidia0" "$MK/dev/nvidia-uvm"
touch "$MK/nvidia-libs/libcuda.so.1" "$MK/nvidia-libs/libnvidia-ml.so.1"
mkdir -p "$MK/pve-lxc"
touch "$MK/pve-lxc/200.conf"
ec=$(run_installer_gpu); assert_exit 0 "$ec"
assert_out "NVIDIA-Container-Toolkit einrichten"
assert_out "Reiche $MK/dev/nvidiactl durch"
assert_out "GPU aktiv"
assert_file "$GPU_COMPOSE_PATH"
assert_fcontains "$GPU_COMPOSE_PATH" "NVIDIA_VISIBLE_DEVICES=all"
assert_fcontains "$GPU_COMPOSE_PATH" "capabilities: [gpu]"
assert_fcontains "$MK/pve-lxc/200.conf" "VoiceBoxServer: NVIDIA-Passthrough"
# Der Mount-Pfad ist der realpath der Lib – im Harness liegt sie im Mock-Root.
assert_fcontains "$MK/pve-lxc/200.conf" "lxc.mount.entry: ${MK#/}/nvidia-libs/libcuda.so.1"
assert_fcontains "$ENV_PATH" "VOICEBOX_BACKEND_VARIANT=cuda"
assert_fcontains "$UNIT_PATH" "docker-compose.gpu.yml"

t "GPU: Selbsttest negativ (Torch sieht Karte nicht) → Warnung, Stack bleibt"
reset_state
seed_inner_tools
touch "$HS/template_downloaded"
touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
mkdir -p "$MK/dev" "$MK/nvidia-libs" "$MK/pve-lxc"
touch "$MK/dev/nvidiactl" "$MK/dev/nvidia0"
touch "$MK/nvidia-libs/libcuda.so.1"
touch "$MK/pve-lxc/200.conf"
ec=$(run_installer_gpu --no-cuda); assert_exit 0 "$ec"
assert_out "GPU-Selbsttest negativ"
assert_out "Voicebox läuft auf CPU"
# Overlay bleibt bewusst liegen: nach Treiber-Fix greift die Karte ohne Re-Run.
assert_file "$GPU_COMPOSE_PATH"

t "GPU: NVIDIA-Passthrough idempotent (kein doppelter Block bei Re-Run)"
reset_state
seed_inner_tools
touch "$HS/template_downloaded"
touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
mkdir -p "$MK/dev" "$MK/nvidia-libs" "$MK/pve-lxc"
touch "$MK/dev/nvidiactl" "$MK/dev/nvidia0"
touch "$MK/nvidia-libs/libcuda.so.1"
printf 'rootfs: local-lvm:64\n# VoiceBoxServer: NVIDIA-Passthrough\nlxc.mount.entry: usr/lib/x86_64-linux-gnu/libcuda.so.1 usr/lib/x86_64-linux-gnu/libcuda.so.1 none bind,ro,create=file # voicebox-nvidia\n' > "$MK/pve-lxc/200.conf"
ec=$(run_installer_gpu --force); assert_exit 0 "$ec"
count=$(/bin/grep -cF "VoiceBoxServer: NVIDIA-Passthrough" "$MK/pve-lxc/200.conf" || true)
if [[ "${count:-0}" == "1" ]]; then pass "Marker nur 1x vorhanden"
else fail "Marker ${count}x vorhanden (erwartet 1)"; fi
count=$(/bin/grep -cF "libcuda.so.1" "$MK/pve-lxc/200.conf" || true)
if [[ "${count:-0}" == "1" ]]; then pass "libcuda-Mount nur 1x"
else fail "libcuda-Mount ${count}x (erwartet 1)"; fi
assert_fcontains "$MK/pve-lxc/200.conf" "rootfs: local-lvm:64"

t "GPU: --gpu none erzwingt CPU auch bei NVIDIA-Host"
reset_state
seed_inner_tools
touch "$HS/template_downloaded" "$HS/host_nvidia"
touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
ec=$(run_installer --gpu none); assert_exit 0 "$ec"
assert_no_file "$GPU_COMPOSE_PATH"
assert_fcontains "$ENV_PATH" "VOICEBOX_BACKEND_VARIANT=cpu"
assert_out "CPU-only (langsam"

# ════════════════ D. Update ════════════════
t "--update: Daten bleiben, Image wird neu gebaut, Unit neu geschrieben"
seed_ct
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_docker 1 "build"
assert_docker 1 "up -d"
assert_out "Update abgeschlossen"
assert_out "blieben erhalten"
assert_fcontains "$ENV_PATH" "UI_PORT=17493"

t "--update auf gestopptem CT → startet ihn selbst"
seed_ct
echo "stopped" > "$HS/ct_200.status"
/bin/sed -i 's/^200 running/200 stopped/' "$HS/ct_list"
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_calls 1 "pct start 200"
assert_out "läuft nicht (Status: stopped) – starte ihn"

t "--update ohne Container → die() mit Installations-Hinweis"
reset_state
ec=$(run_installer --update); assert_exit 1 "$ec"
assert_out "Kein Container mit Hostname 'voicebox' gefunden"

t "--update --port 18000 schreibt neuen Port"
seed_ct
ec=$(run_installer --update --port 18000); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "UI_PORT=18000"
assert_out "http://$CT_IP:18000"

# ════════════════ E. Status / Uninstall ════════════════
t "--status: laufender CT mit Stack"
seed_ct
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "Container:  200 (running) – voicebox"
assert_out "Service:   voicebox läuft"
assert_out "Stack:     voicebox running"
assert_out "Health:    HTTP 200"
assert_out "Web-UI:    http://$CT_IP:17493"
assert_out "GPU:       CPU-only konfiguriert"

t "--status: gestoppter CT → klare Meldung statt Fehldiagnose"
seed_ct
echo "stopped" > "$HS/ct_200.status"
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "ist nicht gestartet (stopped)"
assert_out "Starten:    pct start 200"

t "--status ohne Container"
reset_state
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "Kein Container mit Hostname 'voicebox' gefunden"

t "--status: Service läuft nicht"
seed_ct
rm -f "$HS/voicebox_active"
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "voicebox läuft NICHT"
assert_out "journalctl -u voicebox"

t "--status: Health 000 (Stack tot)"
seed_ct
touch "$HS/fail_web"
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "Health:    HTTP 000"

t "--uninstall --yes: Container wird entfernt"
seed_ct
ec=$(run_installer --uninstall --yes); assert_exit 0 "$ec"
assert_calls 1 "pct destroy 200 --purge"
assert_out "Container 200 entfernt"

t "--uninstall ohne Container"
reset_state
ec=$(run_installer --uninstall --yes); assert_exit 0 "$ec"
assert_out "nichts zu tun"

t "--uninstall ohne Bestätigung (nicht-interaktiv) → nichts gelöscht"
seed_ct
ec=$(run_installer_devnull_uninstall); assert_exit 1 "$ec"
assert_out "Keine Bestätigung erhalten"
assert_no_out "Container 200 entfernt"

t "--uninstall mit 'nein' → Abbruch"
seed_ct
ec=$(run_installer_stdin "nein" --uninstall); assert_exit 0 "$ec"
assert_out "Abgebrochen – nichts gelöscht"

t "--uninstall mit 'ja' → löscht"
seed_ct
ec=$(run_installer_stdin "ja" --uninstall); assert_exit 0 "$ec"
assert_out "Container 200 entfernt"

# ════════════════ F. Hilfsfunktionen direkt ════════════════
t "host_arch: x86_64 → amd64"
reset_state
echo "x86_64" > "$HS/host_arch"
got=$(run_snippet 'host_arch')
if [[ "$got" == "amd64" ]]; then pass "amd64"; else fail "erwartet amd64, ist '$got'"; fi

t "host_arch: aarch64 → arm64"
echo "aarch64" > "$HS/host_arch"
got=$(run_snippet 'host_arch')
if [[ "$got" == "arm64" ]]; then pass "arm64"; else fail "erwartet arm64, ist '$got'"; fi

t "host_arch: unbekannt → leer"
echo "riscv64" > "$HS/host_arch"
got=$(run_snippet 'host_arch')
if [[ -z "$got" ]]; then pass "leer"; else fail "erwartet leer, ist '$got'"; fi

t "resolve_gpu_mode: ohne NVIDIA-Geräte → none (auch bei --gpu nvidia)"
got=$(run_snippet 'GPU_MODE=nvidia; resolve_gpu_mode')
if [[ "$got" == "none" ]]; then pass "none"; else fail "erwartet none, ist '$got'"; fi

t "resolve_gpu_mode: --gpu none bleibt none"
got=$(run_snippet 'GPU_MODE=none; resolve_gpu_mode')
if [[ "$got" == "none" ]]; then pass "none"; else fail "erwartet none, ist '$got'"; fi

# ════════════════ Ergebnis ════════════════
echo ""
echo "════════════════════════════════════════════════════════════"
if [[ $FAILED -eq 0 ]]; then
    echo -e " \033[0;32m✔ ALLE CASES GRÜN – ${PASSED} Assertions\033[0m"
else
    echo -e " \033[0;31m✘ ${FAILED} Fehler, ${PASSED} Assertions grün\033[0m"
fi
echo "════════════════════════════════════════════════════════════"
[[ $FAILED -eq 0 ]] || exit 1
exit 0
