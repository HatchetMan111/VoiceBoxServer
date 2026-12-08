#!/usr/bin/env bash
# =============================================================================
#  🎙️  Voicebox – One-Click-Installer (Proxmox VE)
#  https://github.com/HatchetMan111/VoiceBoxServer
#
#  Erstellt einen unprivilegierten LXC-Container und installiert darin
#  Voicebox (https://github.com/jamiepine/voicebox): das Open-Source-
#  KI-Stimmstudio („The open-source AI voice studio. Clone, dictate,
#  create.") – Voice-Cloning, TTS in 23 Sprachen über 9 Engines, Stories-
#  Editor, Effekte, OpenAI-kompatible API (/v1/audio/speech) und ein
#  eingebauter MCP-Server (/mcp) für Claude Code, Cursor & Co.
#
#  Architektur im Container: Docker CE + offizieller Docker-Build von
#  Voicebox (3 Stages: Bun/Vite-Frontend → Python-Deps → Runtime). Die
#  komplette Web-UI wird vom FastAPI-Backend selbst ausgeliefert – KEIN
#  Desktop, KEIN Xvfb, KEIN noVNC nötig. Erreichbar unter
#  http://<CT-IP>:<PORT> (Default 17493 = Upstream-Port).
#
#  WICHTIG (Hardware-Realität):
#   - Es gibt (Stand v0.7.2) KEIN fertiges Image auf ghcr.io → der Build
#     läuft im Container und dauert je nach Host 5–20 Minuten.
#   - CPU-only funktioniert, ist aber 5–50× langsamer als GPU. Schnell auf
#     CPU: LuxTTS (~150× Echtzeit) und Kokoro (82M-Modell). Träge: Qwen3-TTS,
#     Chatterbox, TADA.
#   - RAM: 8 GB sind das Minimum für EINE Engine, 16 GB wenn mehrere
#     gleichzeitig geladen sein sollen.
#   - NVIDIA in LXC ist Fummelei (Devices + Treiber-Libs + Toolkit im CT).
#     Der Installer richtet das ein, prüft es per torch-Selbsttest und fällt
#     bei Problemen LAUT auf CPU zurück statt zu sterben. Für Dauerbetrieb
#     mit GPU ist eine VM mit PCIe-Passthrough die robustere Variante.
#   - Die API hat KEINE Authentifizierung: nur ins vertrauenswürdige LAN
#     hängen (oder Reverse-Proxy mit Basic-Auth + --allowed-hosts).
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/VoiceBoxServer/main/install/voicebox.sh)"
#  (Das --no-cache --no-cookies beugt einem STALE wget-Cache vor – Live-Grube
#   2026-11-23 bei einem Schwester-Installer: ein alter Stand lief und die
#   Fixes fehlten. INSTALLER_VERSION am Anfang der Ausgabe zeigt, welchen
#   Stand man wirklich erwischt hat.)
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " --id 210 --memory 16384 --gpu nvidia --port 17493
#
#  Update / Deinstall / Status / Debug:
#    ... " --update        |  ... " --uninstall  |  ... " --status  |  ... " --debug
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) sind Absicht
set -Eeuo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.0"   # wird in --status/-Logs ausgegeben – hilft bei Fehlersuche
APP_NAME="voicebox"
UPSTREAM_OWNER="jamiepine"
UPSTREAM_REPO="voicebox"
REPO_URL="https://github.com/jamiepine/voicebox.git"
VERSION_PIN="v0.7.2"        # Git-Tag; --version überschreibt (Repo wird flach geklont)
APP_DIR="/opt/voicebox"     # Projektverzeichnis im Container (Compose-Projekt)
SRC_DIR="/opt/voicebox/src" # flacher Repo-Klon (Build-Kontext)
DATA_DIR="/opt/voicebox/data"  # Bind-Mount für DB, Profile, generierte Audios
UI_PORT=17493               # Upstream-Default des FastAPI-Backends
BIND_ADDR="0.0.0.0"         # LAN-erreichbar; 127.0.0.1 = nur im CT
ALLOWED_HOSTS=""            # nur für Reverse-Proxy nötig (VOICEBOX_ALLOWED_HOSTS)
GPU_MODE="auto"             # auto | nvidia | none
CT_ID=""                    # leer = automatisch nächste freie ID ab ID_SCAN_START
ID_SCAN_START=200
CT_HOSTNAME="voicebox"
CT_STORAGE="local-lvm"
CT_ROOTFS=64                # GB – Build-Layer (~10 GB) + Images (~5 GB) +
                            # HuggingFace-Modell-Cache (1–6 GB je Engine).
                            # 32 GB war bei ML-Builds zu knapp kalkuliert.
CT_CORES=6                  # vCPU – CPU-Inferenz skaliert mit Kernen
CT_MEMORY=8192              # MB – Minimum für EINE Engine; 16384 empfohlen
CT_SWAP=4096                # MB Puffer für Modell-Lade-Spitzen
CT_BRIDGE="vmbr0"
CT_IP="dhcp"
CT_GATEWAY=""               # nur bei statischer IP nötig, z. B. 192.168.1.1
CT_PASSWORD=""              # leer = automatisch generieren
CT_SSHKEY=""                # Pfad ODER URL zu einer Public-Key-Datei (optional)
SSH_KEY_FILE=""             # aufgelöste Key-Datei für pct create
UNINSTALL=false
UPDATE=false
STATUS_CHECK=false
FORCE_RECREATE=false
ASSUME_YES=false
TMP_DIR=""
LOG_FILE="/tmp/${APP_NAME}-installer-$(date +%Y%m%d-%H%M%S).log"
# Der fertige Einzeiler für Hinweise/Fehlerausgaben – exakt kopierbar
# (Optionen hinter dem schließenden Anführungszeichen; der Installer erkennt
#  sie via $0-Fallback, weil `bash -c` das erste Argument als $0 belegt).
ONE_LINER='bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/VoiceBoxServer/main/install/voicebox.sh)"'

# ── Farben & Logging ───────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'; BOLD='\033[1m'

info()  { echo -e "${BLUE}ℹ${NC}  $1"; }
ok()    { echo -e "${GREEN}✔${NC}  $1"; }
warn()  { echo -e "${YELLOW}⚠${NC}  $1"; }
err()   { echo -e "${RED}✘${NC}  $1" >&2; }
die()   { err "$1"; exit 1; }
header(){ echo -e "\n${CYAN}${BOLD}━━━ $1 ━━━${NC}"; }

# ── Vollständiges Log mitschneiden (Debugging-Anforderung) ─────────────────
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
exec > >(tee "$LOG_FILE") 2>&1

# ── Cleanup & Fehlerkette ──────────────────────────────────────────────────
cleanup() {
    # if statt [[ ]] && – sonst gibt cleanup() bei leerem TMP_DIR Exit-Code 1
    # zurück und überschreibt den eigentlichen Exit-Status des Scripts.
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT

# Gibt bei Fehlern die KOMPLETTE Fehlerkette aus: Zeile, Befehl, Exit-Code,
# letzte Logzeilen sowie Container-Logs (Setup + Docker-Build/Compose).
on_error() {
    local ec=$1 line=$2 cmd=$3
    err "Installationsfehler – Exit-Code ${ec} in Zeile ${line}"
    err "Fehlgeschlagener Befehl: ${cmd}"
    if [[ -f "$LOG_FILE" ]]; then
        info "Letzte Logzeilen (${LOG_FILE}):"
        tail -n 20 "$LOG_FILE" | sed 's/^/    /' || true
    fi
    if [[ -n "${CT_ID:-}" ]] && pct status "$CT_ID" &>/dev/null; then
        info "Container-Logs (Setup + Docker):"
        pct exec "$CT_ID" -- sh -c '
            tail -n 60 /var/log/voicebox-setup.log 2>/dev/null
            echo "--- docker compose ps -a ---"
            docker compose --project-directory /opt/voicebox ps -a 2>/dev/null || true
            echo "--- docker compose logs (letzte 30 Zeilen) ---"
            docker compose --project-directory /opt/voicebox logs --tail 30 2>/dev/null || true
            echo "--- journalctl -u voicebox -u docker ---"
            journalctl -u voicebox --no-pager 2>/dev/null | tail -n 10 || true
            journalctl -u docker --no-pager 2>/dev/null | tail -n 10 || true
        ' 2>/dev/null | sed 's/^/    /' || true
        info "Container $CT_ID wurde NICHT gelöscht – Inspektion: pct enter $CT_ID"
        info "Aufräumen: pct stop $CT_ID && pct destroy $CT_ID --purge"
        info "Build-Log im CT: pct exec $CT_ID -- tail -n 100 /var/log/voicebox-build.log"
    fi
    info "Vollständiges Log: $LOG_FILE"
    info "Neu ausführen mit vollem bash -x-Trace (exakter Befehl):"
    echo "    ${ONE_LINER} --debug"
    exit "$ec"
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

# ── Debug-Modus (voller bash -x-Trace) ─────────────────────────────────────
# (Vor parse_args, damit --debug selbst noch mitgetraced wird.)
if [[ "${1:-}" == "--debug" || "$0" == "--debug" ]]; then
    set -x
fi

# ── Hilfsfunktionen ────────────────────────────────────────────────────────
ct_exists() {
    # if statt [[ ]] && … – Rückgabewert sauber halten.
    # Name ist in `pct list` IMMER die letzte Spalte (Lock kann leer sein).
    if pct list 2>/dev/null | awk '{print $NF}' | grep -qx "${1:-}"; then
        return 0
    fi
    return 1
}

find_free_id() {
    local id="$ID_SCAN_START"
    while pct list 2>/dev/null | awk '{print $1}' | grep -qx "$id"; do
        id=$((id + 1))
    done
    echo "$id"
}

find_ct_id_by_hostname() {
    pct list 2>/dev/null | awk -v h="$CT_HOSTNAME" '$NF==h {print $1; exit}'
}

get_ct_ip() {
    # Grube (pipefail): bei pct-exec-Fehlschlag stirbt die Substitution –
    # deshalb || true INNERHALB von $(). Bei statischer IP direkt nutzen.
    local ct_id="$1"
    if [[ "$CT_IP" != "dhcp" ]]; then
        echo "${CT_IP%%/*}"
        return 0
    fi
    pct exec "$ct_id" -- hostname -I 2>/dev/null | awk '{print $1}' || true
    return 0
}

wait_for_ct_network() {
    # Nach pct create --start nicht blind sleep 3 (DHCP/DNS-Race) – aktiv pollen.
    local id="$1" tries=0 ip=""
    info "Warte auf Netzwerk im Container (DHCP) ..."
    while true; do
        ip=$(pct exec "$id" -- hostname -I 2>/dev/null | awk '{print $1}' || true)
        if [[ -n "$ip" ]]; then
            ok "Container-IP: $ip"
            return 0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 60 ]]; then
            err "Container hat nach 60 s keine IP bekommen."
            info "Prüfe: pct exec $id -- ip a   und DHCP am Bridge-Interface ($CT_BRIDGE)"
            return 1
        fi
        sleep 1
    done
}

verify_ct_dns() {
    # IP allein reicht nicht – Docker-Images, get.docker.com und der
    # pip/git-Build brauchen Namensauflösung. Live-Lehre aus Schwester-
    # Installern: ein einzelner getent-Erfolg genügt NICHT (DNS war Stunden
    # später wieder tot) → 3 Erfolge in Folge verlangen, sonst Fallback.
    local id="$1" ok_count=0 tries=0
    info "Prüfe DNS im Container (3x hintereinander) ..."
    while true; do
        if pct exec "$id" -- getent hosts get.docker.com >/dev/null 2>&1; then
            ok_count=$((ok_count + 1))
            if [[ $ok_count -ge 3 ]]; then
                ok "DNS im Container funktioniert (3x bestätigt)"
                return 0
            fi
        else
            ok_count=0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 10 ]]; then
            break
        fi
        sleep 2
    done
    # Fallback: DNS des Hosts (falls nicht loopback) + öffentliche Resolver
    local host_ns ns_list
    host_ns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    ns_list="1.1.1.1 8.8.8.8 9.9.9.9"
    if [[ -n "$host_ns" ]]; then
        ns_list="$host_ns $ns_list"
    fi
    warn "DNS im Container defekt – schreibe Fallback-Nameserver ($ns_list) nach /etc/resolv.conf"
    pct exec "$id" -- sh -c "printf 'nameserver %s\n' $ns_list > /etc/resolv.conf"
    # Dauerhaft: dhclient-Hook (verhindert das Überschreiben durch Lease-
    # Renewals – chattr +i funktioniert in unprivilegierten LXCs nicht).
    pct exec "$id" -- bash -c 'mkdir -p /etc/dhcp/dhclient-enter-hooks.d && printf "make_resolv_conf() { :; }\n" > /etc/dhcp/dhclient-enter-hooks.d/no-dns'
    if pct exec "$id" -- getent hosts get.docker.com >/dev/null 2>&1; then
        ok "DNS-Fallback aktiv und gegen DHCP-Überschreiben geschützt – Auflösung funktioniert"
        return 0
    fi
    die "DNS im Container weiterhin ohne Funktion (auch mit Fallback).\n  Prüfe: pct exec $id -- cat /etc/resolv.conf && pct exec $id -- ping -c2 1.1.1.1\n  Firewall/Router: ausgehende DNS-Anfragen (Port 53) am Bridge-Netz erlauben."
}

ensure_ct_running() {
    # Update-/Verwaltungs-Pfade müssen einen GESTOPPTEN CT selbst starten –
    # pct exec auf gestopptem CT scheitert kryptisch (Exit 255).
    local ct_id="$1"
    local state
    state=$(pct status "$ct_id" 2>/dev/null || echo "unknown")
    state="${state#status: }"
    if [[ "$state" == *"running"* ]]; then
        return 0
    fi
    warn "Container $ct_id läuft nicht (Status: ${state}) – starte ihn ..."
    if ! pct start "$ct_id" 2>&1 | tail -2; then
        die "Container $ct_id konnte nicht gestartet werden.\n  Manuell prüfen: pct start $ct_id && pct status $ct_id"
    fi
    info "Warte auf Netzwerk des Containers ..."
    local i ip=""
    for i in $(seq 1 60); do
        ip=$(pct exec "$ct_id" -- hostname -I 2>/dev/null | tr -d ' \n' || true)
        if [[ -n "$ip" ]]; then
            ok "Container läuft (IP: ${ip%% *})"
            return 0
        fi
        sleep 1
    done
    die "Container $ct_id hat nach 60 s keine IP (Bridge/Netz prüfen: pct exec $ct_id -- ip a)"
}

host_arch() {
    # Host-Architektur auf die Template-Suffixe mappen (Live-Grube: auf einem
    # x86-Host darf NIE ein arm64-Template gewählt werden, auch wenn es die
    # neuere Versionsnummer trägt).
    case "$(uname -m 2>/dev/null || echo "unbekannt")" in
        x86_64)         echo "amd64" ;;
        aarch64|arm64)  echo "arm64" ;;
        *)              echo "" ;;
    esac
}

verify_ct_started() {
    # Exit-0-Täuschung: `pct create --start 1` kann Exit 0 liefern, obwohl der
    # Start intern scheitert ("Failed to spawn container" – u. a. bei
    # Architektur-Mismatch des Templates). Deshalb: Status prüfen, bei Defekt
    # einmal pct start mit sichtbarer Ausgabe und sonst mit kompletter
    # Fehlerkette die().
    local id="$1" state out=""
    state=$(pct status "$id" 2>/dev/null | awk '{print $2}' || true)
    if [[ "$state" == "running" ]]; then
        ok "Container $id läuft (Status: running)"
        return 0
    fi
    warn "Container $id läuft NICHT (Status: ${state:-unbekannt}) – 'pct create --start 1' hat es nicht gestartet."
    info "Start-Versuch mit vollständiger Fehlerausgabe:"
    out=$(pct start "$id" 2>&1 || true)
    while IFS= read -r line; do
        echo "    $line"
    done <<< "$out"
    if pct status "$id" 2>/dev/null | grep -q 'status: running'; then
        warn "Container $id läuft nach manuellem pct start – fahre fort."
        return 0
    fi
    die "Container $id startet nicht.\n  pct start sagte: ${out:-<keine Ausgabe>}\n  Häufigste Ursache: Template-Architektur ≠ Host-Architektur ($(uname -m) → $(host_arch || echo unbekannt)).\n  Manuell prüfen: pct start $id && pct status $id && journalctl -u pveproxy -n 50"
}

# ── NVIDIA-Erkennung auf dem Host ──────────────────────────────────────────
# Pfade/Schalter sind überschreibbar: das macht den GPU-Pfad ohne echte Karte
# testbar (Harness) und deckt Setups ab, die Geräte/Libs anders ablegen.
NVIDIA_DEV_DIR="${NVIDIA_DEV_DIR:-/dev}"
NVIDIA_LIB_DIR="${NVIDIA_LIB_DIR:-/usr/lib/x86_64-linux-gnu}"
PVE_LXC_DIR="${PVE_LXC_DIR:-/etc/pve/lxc}"

host_has_nvidia() {
    # Test-Hook: erzwingt die Antwort, ohne echte Geräte zu brauchen.
    if [[ -n "${VOICEBOX_FAKE_HOST_GPU:-}" ]]; then
        [[ "$VOICEBOX_FAKE_HOST_GPU" == "1" ]] && return 0
        return 1
    fi
    # Ein Gerät allein genügt nicht – ohne nvidiactl gibt es keinen Kontext.
    if [[ -e "${NVIDIA_DEV_DIR}/nvidiactl" && -e "${NVIDIA_DEV_DIR}/nvidia0" ]]; then
        return 0
    fi
    return 1
}

host_nvidia_driver_version() {
    # /proc/driver/nvidia/version ist da, wenn der Host-Treiber geladen ist.
    sed -n 's/.*Module  *for NVIDIA Graphics Driver  *\([0-9.]*\).*/\1/p' \
        /proc/driver/nvidia/version 2>/dev/null | head -1 || true
}

resolve_gpu_mode() {
    # auto → nvidia, wenn der Host eine nutzbare NVIDIA-GPU hat; sonst none.
    # "nvidia" wird NUR zurückgegeben, wenn die Geräte wirklich da sind –
    # sonst würde der In-Container-Pfad den Toolkit installieren wollen und
    # an fehlenden Devices scheitern (Live-Fehlerbild vermeiden).
    case "$GPU_MODE" in
        auto|nvidia)
            if host_has_nvidia; then
                echo "nvidia"
            else
                echo "none"
            fi
            ;;
        *) echo "none" ;;
    esac
}

# ── Argumente parsen ───────────────────────────────────────────────────────
parse_args() {
    # Grube (bash -c): `bash -c "$(wget -qLO - URL)" --id 5` belegt das ERSTE
    # Argument nach dem Script-String mit $0, nicht $1 – die Option würde
    # still geschluckt. Fallback: beginnt $0 mit "-", ist es eine Option.
    local args=("$@")
    if [[ "$0" == -* ]]; then
        args=("$0" "$@")
    fi
    local i=0
    while [[ $i -lt ${#args[@]} ]]; do
        case "${args[$i]}" in
            --id)             CT_ID="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --hostname)       CT_HOSTNAME="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --storage)        CT_STORAGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --rootfs)         CT_ROOTFS="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --cores)          CT_CORES="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --memory)         CT_MEMORY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --swap)           CT_SWAP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --bridge)         CT_BRIDGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --ip)             CT_IP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --gateway)        CT_GATEWAY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --password)       CT_PASSWORD="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --sshkey)         CT_SSHKEY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --port)           UI_PORT="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --bind)           BIND_ADDR="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --allowed-hosts)  ALLOWED_HOSTS="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --gpu)            GPU_MODE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --version)        VERSION_PIN="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --force)          FORCE_RECREATE=true; i=$((i+1)) ;;
            --yes|-y)         ASSUME_YES=true; i=$((i+1)) ;;
            --update)         UPDATE=true; i=$((i+1)) ;;
            --uninstall)      UNINSTALL=true; i=$((i+1)) ;;
            --status)         STATUS_CHECK=true; i=$((i+1)) ;;
            --debug)          set -x; i=$((i+1)) ;;
            --help|-h)        print_help; exit 0 ;;
            *) die "Unbekannte Option: ${args[$i]}  (--help zeigt alle Optionen)" ;;
        esac
    done
    # Port hart validieren – er landet direkt in der Compose-Config im Container.
    if ! [[ "$UI_PORT" =~ ^[0-9]+$ ]] || [[ "$UI_PORT" -lt 1 || "$UI_PORT" -gt 65535 ]]; then
        die "Ungültiger Port: '$UI_PORT' (1–65535 erwartet, z. B. --port 17493)"
    fi
    case "$BIND_ADDR" in
        0.0.0.0|127.0.0.1|"") : ;;
        *) die "Ungültige Bind-Adresse: '$BIND_ADDR' (0.0.0.0 oder 127.0.0.1 erwartet)" ;;
    esac
    case "$GPU_MODE" in
        auto|nvidia|none) : ;;
        *) die "Ungültiger --gpu-Wert: '$GPU_MODE' (auto | nvidia | none)" ;;
    esac
    if ! [[ "$VERSION_PIN" =~ ^[0-9A-Za-z._-]+$ ]]; then
        die "Ungültige Versions-Pin-Angabe: '$VERSION_PIN' (erwartet z. B. v0.7.2)"
    fi
    # --allowed-hosts landet in der Compose-Umgebung; grob auf Hostname-Zeichen
    # prüfen (Kommas/Ports sind erlaubt, Leerzeichen/Sonderzeichen nicht).
    if [[ -n "$ALLOWED_HOSTS" && ! "$ALLOWED_HOSTS" =~ ^[A-Za-z0-9.,:_*\[\]-]+$ ]]; then
        die "Ungültiger --allowed-hosts-Wert: '$ALLOWED_HOSTS' (kommaseparierte Hostnamen erwartet)"
    fi
    for v in CT_CORES CT_MEMORY CT_SWAP CT_ROOTFS; do
        if ! [[ "${!v}" =~ ^[0-9]+$ ]]; then
            die "Ungültiger numerischer Wert für ${v}: '${!v}'"
        fi
    done
}

print_help() {
    cat <<'EOF'
🎙️  Voicebox – Proxmox-Installer (KI-Stimmstudio, jamiepine/voicebox)

Installation:   bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/VoiceBoxServer/main/install/voicebox.sh)"

Optionen (hinter dem schließenden Anführungszeichen anhängen, z. B. ... " --id 210):
  --id ID            Container-ID (Default: nächste freie ab 200)
  --hostname NAME    Container-Hostname (Default: voicebox)
  --storage NAME     Storage für rootfs (Default: local-lvm)
  --rootfs GB        Disk-Größe (Default: 64 – Build-Layer + Images + Modelle;
                     32 GB reicht für einen Build, aber nicht für mehrere Engines)
  --cores N          vCPUs (Default: 6 – CPU-Inferenz skaliert mit Kernen)
  --memory MB        RAM (Default: 8192 – Minimum für EINE Engine;
                     16384 wenn mehrere Engines gleichzeitig geladen sein sollen)
  --swap MB          Swap (Default: 4096 – Puffer für Modell-Lade-Spitzen)
  --bridge BR        Netzwerk-Bridge (Default: vmbr0)
  --ip CIDR          Statt DHCP, z. B. 192.168.1.50/24 (+ --gateway 192.168.1.1)
                     Empfehlenswert: feste IP (oder DHCP-Reservierung), damit
                     die URL dauerhaft stimmt.
  --gateway GW       Gateway für statische IP
  --password PW      Root-Passwort (Default: automatisch generiert)
  --sshkey PFAD      Public-Key-Datei oder URL – ssh-key-Login als root im CT
  --port PORT        Web-UI-Port (Default: 17493 – Upstream-Default)
  --bind ADDR        0.0.0.0 = LAN-erreichbar (Default), 127.0.0.1 = nur im CT
  --gpu MODE         auto (Default: NVIDIA nutzen, wenn der Host eine hat) |
                     nvidia (erzwingen) | none (CPU-only erzwingen)
  --allowed-hosts H  VOICEBOX_ALLOWED_HOSTS – NUR für Reverse-Proxy nötig
                     (kommasepariert, z. B. voicebox.example.com)
  --version TAG      Git-Tag des Upstream (Default: v0.7.2)
  --force            Vorhandenen Container mit gleichem Hostname löschen und neu anlegen
  --yes / -y         Rückfragen überspringen
  --update           Voicebox im bestehenden Container aktualisieren (Daten bleiben)
  --uninstall        Container stoppen und löschen (ALLE Daten gehen verloren!)
  --status           Status anzeigen
  --debug            Vollständiges bash -x-Trace

  Modus:  Install (Default) / --update / --uninstall / --status / --debug
EOF
}

# ── In-Container-Setup-Script (idempotent) ─────────────────────────────────
# ACHTUNG: QUOTETER Heredoc ('INNEREOF') – nichts wird vom HOST-Script expandiert.
# Alle Werte (Pfade, Ports, Version, GPU-Modus) kommen als Umgebungsvariablen
# via `pct exec -- env …` in den Container. Das vermeidet die Escaping-Grube
# bei Compose-/Shell-Sonderzeichen komplett.
write_inner_script() {
    cat > "$TMP_DIR/setup-inner.sh" <<'INNEREOF'
#!/usr/bin/env bash
# =============================================================================
# Voicebox In-Container-Setup (idempotent – safe für Update & Re-Run)
# Variablen via env: APP_DIR, SRC_DIR, DATA_DIR, REPO_URL, VERSION_PIN,
#                    UI_PORT, BIND_ADDR, ALLOWED_HOSTS, GPU_MODE, GPU_DEVICES,
#                    GPU_LIBS, GPU_DRIVER, HOST_DNS, IS_UPDATE
# =============================================================================
set -Eeuo pipefail
trap 'echo "✘ Setup-Fehler: exit $? in Zeile $LINENO: $BASH_COMMAND" >&2' ERR
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C   # verhindert perl/locale-Warnungen im frischen Debian-CT

err(){ echo "✘ $1" >&2; }
ok(){ echo "✔ $1"; }
warn(){ echo "⚠ $1"; }
die(){ err "$1"; exit 1; }

: "${APP_DIR:?APP_DIR fehlt (env)}"
: "${SRC_DIR:?SRC_DIR fehlt (env)}"
: "${DATA_DIR:?DATA_DIR fehlt (env)}"
: "${REPO_URL:?REPO_URL fehlt (env)}"
: "${VERSION_PIN:?VERSION_PIN fehlt (env)}"
: "${UI_PORT:?UI_PORT fehlt (env)}"

GPU_MODE="${GPU_MODE:-none}"
IS_UPDATE="${IS_UPDATE:-0}"

# ── 1. Basiswerkzeuge ──────────────────────────────────────────────────────
echo ">>> Basiswerkzeuge sicherstellen (nacktes Debian-Template hat KEIN curl/git) ..."
if ! command -v curl >/dev/null 2>&1 || ! command -v git >/dev/null 2>&1; then
    apt-get update -qq
    apt-get install -y -qq curl ca-certificates git >/dev/null
fi

# ── 2. DNS festschreiben ───────────────────────────────────────────────────
# dhclient-Hook: verhindert, dass Lease-Renewals /etc/resolv.conf überschreiben.
# (chattr +i funktioniert in unprivilegierten LXCs nicht – fehlende Capability.)
echo ">>> DNS festschreiben ..."
mkdir -p /etc/dhcp/dhclient-enter-hooks.d
printf '# Voicebox: resolv.conf nicht von DHCP überschreiben lassen\nmake_resolv_conf() { :; }\n' > /etc/dhcp/dhclient-enter-hooks.d/no-dns
if [[ -n "${HOST_DNS:-}" ]]; then
    printf 'nameserver %s\nnameserver 1.1.1.1\nnameserver 8.8.8.8\n' "$HOST_DNS" > /etc/resolv.conf
fi

# ── 3. Docker installieren / prüfen ────────────────────────────────────────
echo ">>> Docker installieren / prüfen ..."
if ! command -v docker >/dev/null 2>&1; then
    curl -fsSL --retry 3 "https://get.docker.com" -o /tmp/get-docker.sh
    sh /tmp/get-docker.sh >/dev/null 2>&1 || sh /tmp/get-docker.sh
else
    echo "    Docker bereits vorhanden: $(docker --version 2>/dev/null || echo 'unbekannt')"
fi
if ! docker compose version >/dev/null 2>&1; then
    die "docker compose (v2-Plugin) fehlt – get.docker.com hätte es installieren müssen.
  Debug: docker --version; ls /usr/libexec/docker/cli-plugins/"
fi
systemctl enable docker >/dev/null 2>&1 || true
if ! docker info >/dev/null 2>&1; then
    systemctl start docker
    for _ in $(seq 1 30); do
        if docker info >/dev/null 2>&1; then break; fi
        sleep 1
    done
    docker info >/dev/null 2>&1 || die "Docker-Daemon startet nicht.
  Debug: journalctl -u docker -e"
fi
ok "Docker: $(docker --version 2>/dev/null | head -1)"

# ── 4. NVIDIA-Container-Toolkit (nur bei GPU_MODE=nvidia) ──────────────────
# Im unprivilegierten LXC kann der Docker-Daemon keine Device-Cgroups setzen –
# deshalb MUSS der Toolkit mit --no-cgroups laufen (Standard-Setup für
# NVIDIA-in-LXC). Die Treiber-Libs kommen per Host-Bind-Mount in den CT.
if [[ "$GPU_MODE" == "nvidia" ]]; then
    echo ">>> NVIDIA-Container-Toolkit einrichten ..."
    if ! command -v nvidia-container-cli >/dev/null 2>&1; then
        # Offizielles Repo; Debian-Codename kann vom Toolkit-Repo (noch) nicht
        # bedient werden → Fallback auf bookworm (ABI-kompatibel).
        # mkdir statt `install -d`: install kommt aus coreutils und ist in
        # Minimal-Templates nicht zwingend vorhanden (Harness-Fund); mkdir -p
        # ist überall da und hier gleichwertig (0755 ist bei Verzeichnissen
        # von der umask ohnehin der Normalfall).
        # sources.list.d kann in Minimal-Templates fehlen (Live-Grube: sed
        # scheiterte mit "No such file or directory") → mit anlegen.
        mkdir -p /etc/apt/keyrings /usr/share/keyrings /etc/apt/sources.list.d
        chmod 0755 /etc/apt/keyrings
        if curl -fsSL --retry 3 https://nvidia.github.io/libnvidia-container/gpgkey \
             -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg 2>/dev/null; then
            # /etc/os-release kann in Minimal-Templates fehlen; die Substitution
            # darf dann NICHT das ganze Script killen (set -e). `|| true` IN die
            # Substitution, danach auf den Default zurückfallen.
            CODENAME=""
            if [[ -r /etc/os-release ]]; then
                CODENAME=$(. /etc/os-release 2>/dev/null && echo "${VERSION_CODENAME:-}" || true)
            fi
            [[ -n "$CODENAME" ]] || CODENAME="bookworm"
            # Arch-Segment des Repo-Pfads ist amd64/arm64 – NICHT $(arch), das
            # liefert x86_64 und führt zu einem 404 (Repo hat kein x86_64/).
            case "$(uname -m)" in
                x86_64)        NVARCH="amd64" ;;
                aarch64|arm64) NVARCH="arm64" ;;
                *)             NVARCH="amd64" ;;
            esac
            for dist in "$CODENAME" bookworm; do
                if curl -fsSL --retry 2 \
                     "https://nvidia.github.io/libnvidia-container/stable/deb/${dist}/${NVARCH}/nvidia-container-toolkit.list" \
                     -o /tmp/nv.list 2>/dev/null; then
                    sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' \
                        /tmp/nv.list > /etc/apt/sources.list.d/nvidia-container-toolkit.list
                    if apt-get update -qq >/dev/null 2>&1; then break; fi
                fi
                rm -f /etc/apt/sources.list.d/nvidia-container-toolkit.list
            done
            apt-get install -y -qq nvidia-container-toolkit >/dev/null 2>&1 || true
        fi
    fi
    if command -v nvidia-container-cli >/dev/null 2>&1; then
        ok "nvidia-container-cli vorhanden: $(nvidia-container-cli --version 2>/dev/null | head -1 || echo ok)"
        mkdir -p /etc/docker
        cat > /etc/docker/daemon.json <<'DAEMONEOF'
{
  "runtimes": {
    "nvidia": {
      "path": "nvidia-container-runtime",
      "runtimeArgs": []
    }
  }
}
DAEMONEOF
        # --no-cgroups ist im unprivilegierten LXC Pflicht; ohne diese Zeile
        # scheitert jeder GPU-Start mit "failed to create cgroup".
        mkdir -p /etc/nvidia-container-runtime
        cat > /etc/nvidia-container-runtime/config.toml <<'NVCONF'
disable-require = false
[nvidia-container-cli]
no-cgroups = true
ldconfig = "@/sbin/ldconfig"
NVCONF
        systemctl restart docker
        for _ in $(seq 1 30); do
            if docker info >/dev/null 2>&1; then break; fi
            sleep 1
        done
    else
        warn "nvidia-container-toolkit konnte NICHT installiert werden – GPU wird übersprungen."
        GPU_MODE="none"
    fi
fi

# GPU-Overlay nur, wenn die GPU nach den Vorprüfungen noch aktiv ist.
# (Ohne diese Zeile bliebe ein von "none" überschriebenes GPU_MODE in der
# Compose-Datei stehen und Docker würde beim Start ein --gpus-Request bauen,
# den es ohne Toolkit nicht erfüllen kann.)
if [[ "$GPU_MODE" != "nvidia" ]]; then
    GPU_MODE="none"
fi

# ── 5. Repo flach klonen (Build-Kontext) ───────────────────────────────────
echo ">>> Voicebox-Quellcode holen (Tag ${VERSION_PIN}) ..."
mkdir -p "$(dirname "$SRC_DIR")"
if [[ -d "$SRC_DIR/.git" ]]; then
    # Update-Pfad: gezielt auf den Pin ziehen (flach, ohne History-Ballast).
    # FETCH_HEAD ist der zuverlässige Weg für einen Tag-Fetch über depth 1.
    git -C "$SRC_DIR" fetch --depth 1 origin "refs/tags/${VERSION_PIN}" 2>/dev/null \
        || git -C "$SRC_DIR" fetch --depth 1 origin "$VERSION_PIN"
    git -C "$SRC_DIR" checkout -q --force FETCH_HEAD
    git -C "$SRC_DIR" clean -q -fdx || true
    echo "    Repo aktualisiert: $(git -C "$SRC_DIR" describe --tags --always 2>/dev/null || echo 'unbekannt')"
else
    rm -rf "$SRC_DIR"
    # Fehlschlag abfangen: sonst stirbt das Script mit Exit 128 (git-Code) und
    # ohne erklärende Meldung – der ERR-Trap zeigt nur den nackten Befehl.
    if ! git clone --depth 1 --branch "$VERSION_PIN" "$REPO_URL" "$SRC_DIR" 2>&1 | tail -3; then
        die "git clone fehlgeschlagen (Tag '$VERSION_PIN').
  Häufigste Ursachen:
   - Tag existiert nicht: git ls-remote --tags $REPO_URL | tail -20
   - DNS/Netzwerk im CT: getent hosts github.com
   - GitHub nicht erreichbar (Proxy/Firewall)"
    fi
    [[ -d "$SRC_DIR/.git" ]] || die "git clone meldete Erfolg, aber $SRC_DIR/.git fehlt.
  Debug: git ls-remote --tags $REPO_URL"
    echo "    Repo geklont: $(git -C "$SRC_DIR" describe --tags --always 2>/dev/null || echo "$VERSION_PIN")"
fi
# Der Docker-Build braucht diese Dateien zwingend – früh und klar prüfen,
# statt später im Build mit "file not found" zu sterben. Die Liste entspricht
# den COPY-Zeilen des Upstream-Dockerfiles (gegen v0.7.2 verifiziert).
for f in Dockerfile docker-compose.yml package.json bun.lock CHANGELOG.md \
         THIRD_PARTY_NOTICES.md backend/requirements.txt \
         backend/requirements-nodeps.txt scripts/rocm-entrypoint.sh; do
    [[ -e "$SRC_DIR/$f" ]] || die "Repo unvollständig: $SRC_DIR/$f fehlt.
  Prüfe Tag '$VERSION_PIN' (git ls-remote --tags $REPO_URL)."
done
# Verzeichnisse, die das Dockerfile kopiert (app/ = Frontend-Quellen,
# web/ = Web-Entry, legal/ = Lizenztexte, backend/ = Server).
for d in app web legal backend; do
    [[ -d "$SRC_DIR/$d" ]] || die "Repo unvollständig: Verzeichnis $SRC_DIR/$d fehlt.
  Prüfe Tag '$VERSION_PIN' (git ls-remote --tags $REPO_URL)."
done
ok "Build-Kontext vollständig ($SRC_DIR)"

# ── 6. Verzeichnisse & Compose-Datei (gehärtet) ────────────────────────────
echo ">>> Verzeichnisse und Compose-Datei schreiben ..."
mkdir -p "$APP_DIR" "$DATA_DIR/generations" "$DATA_DIR/profiles"

# .env: Compose liest sie automatisch für ${…}-Substitution.
# Bewusst KEINE Secrets hier – Voicebox braucht keine (keine Auth!).
cat > "$APP_DIR/.env" <<ENVEOF
UI_PORT=${UI_PORT}
BIND_ADDR=${BIND_ADDR}
ALLOWED_HOSTS=${ALLOWED_HOSTS}
VOICEBOX_BACKEND_VARIANT=$([ "$GPU_MODE" = "nvidia" ] && echo "cuda" || echo "cpu")
ENVEOF
chmod 600 "$APP_DIR/.env"

# Base-Compose: Build aus ./src, Daten als Bind-Mount (Audio sofort am Host
# sichtbar), Modelle im Named Volume (überleben Rebuilds).
#  - restarts übernehmen systemd UND docker (Robustheit nach Crash/Reboot)
#  - KEIN deploy.resources.limits: die CT-Grenze ist der echte Deckel; ein
#    zusätzliches Speicher-Limit führt bei Modell-Lade-Spitzen zu OOM-Kills
#    mitten im Betrieb.
cat > "$APP_DIR/docker-compose.yml" <<'COMPEOF'
name: voicebox

services:
  voicebox:
    build:
      context: ./src
      dockerfile: Dockerfile
    image: voicebox-local:latest
    container_name: voicebox
    restart: unless-stopped
    ports:
      - "${BIND_ADDR}:${UI_PORT}:17493"
    volumes:
      - ./data:/app/data
      - voicebox-hf:/home/voicebox/.cache/huggingface
    environment:
      - LOG_LEVEL=info
      - NUMBA_CACHE_DIR=/tmp/numba_cache
      - VOICEBOX_BACKEND_VARIANT=${VOICEBOX_BACKEND_VARIANT}
      - VOICEBOX_ALLOWED_HOSTS=${ALLOWED_HOSTS}
    networks:
      - voicebox-net

networks:
  voicebox-net:
    driver: bridge

volumes:
  voicebox-hf:
COMPEOF

# GPU-Overlay: nur wenn NVIDIA aktiv. Device-Reservations übersetzt Docker
# Compose v2 in einen --gpus-Request (Toolkit im CT + --no-cgroups, s.o.).
if [[ "$GPU_MODE" == "nvidia" ]]; then
    cat > "$APP_DIR/docker-compose.gpu.yml" <<'GPUEOF'
services:
  voicebox:
    environment:
      - NVIDIA_VISIBLE_DEVICES=all
      - NVIDIA_DRIVER_CAPABILITIES=compute,utility
    deploy:
      resources:
        reservations:
          devices:
            - driver: nvidia
              count: all
              capabilities: [gpu]
GPUEOF
else
    rm -f "$APP_DIR/docker-compose.gpu.yml"
fi

cd "$APP_DIR"
COMPOSE_ARGS=(--project-directory "$APP_DIR" -f "$APP_DIR/docker-compose.yml")
# ACHTUNG set -e: `[[ ... ]] && VAR+=...` als eigenständiges Kommando liefert
# bei fehlender Datei Exit 1 → der ERR-Trap bricht ab. Deshalb if.
if [[ -f "$APP_DIR/docker-compose.gpu.yml" ]]; then
    COMPOSE_ARGS+=(-f "$APP_DIR/docker-compose.gpu.yml")
fi

# ── 7. Build (langsam – hier verbrennt die Zeit) ───────────────────────────
echo ">>> Docker-Image bauen (3 Stages: Frontend → Python-Deps → Runtime) ..."
echo "    Das dauert je nach Host 5–20 Minuten. Log: /var/log/voicebox-build.log"
if ! docker compose "${COMPOSE_ARGS[@]}" build > /var/log/voicebox-build.log 2>&1; then
    err "Docker-Build fehlgeschlagen – letzte 40 Zeilen:"
    tail -n 40 /var/log/voicebox-build.log 2>/dev/null | sed 's/^/    /' >&2 || true
    die "Build abgebrochen.
  Häufige Ursachen:
   - Netzwerk/DNS beim pip-install (git+https://github.com/QwenLM/Qwen3-TTS) → DNS im CT prüfen
   - Kein Platz: docker system df; df -h /var/lib/docker (--rootfs erhöhen)
   - overlay2 auf ungeeignetem Storage: /etc/docker/daemon.json { \"storage-driver\": \"vfs\" }, docker neu starten
  Volles Log: /var/log/voicebox-build.log"
fi
ok "Image gebaut: $(docker image inspect voicebox-local:latest --format '{{.Id}}' 2>/dev/null | cut -c1-19 || echo voicebox-local)"

# ── 8. Start ───────────────────────────────────────────────────────────────
echo ">>> Stack starten ..."
docker compose "${COMPOSE_ARGS[@]}" up -d

# ── 9. systemd-Unit (überwacht den Compose-Prozess) ────────────────────────
# Attached `docker compose up`: systemd überwacht den Compose-Prozess und
# startet den Stack nach Crash/Reboot neu. Ohne Unit würde nach einem
# CT-Reboot nur der Docker-Daemon starten – die Container aber nur, wenn
# ihre restart-Policy greift (die greift, aber die Unit macht den Zustand
# sichtbar und erzwingt einen Reconcile).
echo ">>> systemd-Unit 'voicebox' schreiben ..."
COMPOSE_FLAGS="-f ${APP_DIR}/docker-compose.yml"
# if statt [[ ]] && – sonst Exit 1 bei fehlendem Overlay (set -e/ERR-Trap).
if [[ -f "$APP_DIR/docker-compose.gpu.yml" ]]; then
    COMPOSE_FLAGS="${COMPOSE_FLAGS} -f ${APP_DIR}/docker-compose.gpu.yml"
fi
cat > /etc/systemd/system/voicebox.service <<UNITEOF
[Unit]
Description=Voicebox AI Voice Studio (docker compose)
Documentation=https://github.com/jamiepine/voicebox
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=simple
WorkingDirectory=${APP_DIR}
ExecStart=/usr/bin/docker compose --project-directory ${APP_DIR} ${COMPOSE_FLAGS} up
ExecStop=/usr/bin/docker compose --project-directory ${APP_DIR} ${COMPOSE_FLAGS} stop
TimeoutStartSec=0
Restart=always
RestartSec=15
# Modell-Laden braucht Zeit; kein vorzeitiges SIGKILL beim Herunterfahren.
TimeoutStopSec=60

[Install]
WantedBy=multi-user.target
UNITEOF
systemctl daemon-reload
systemctl enable voicebox >/dev/null 2>&1 || true
# Unit übernimmt den bereits laufenden Stack nicht (der Prozess existiert
# schon) – ein restart ist hier der saubere Weg.
systemctl restart voicebox >/dev/null 2>&1 || systemctl start voicebox

# ── 10. GPU-Selbsttest (nur bei NVIDIA) ────────────────────────────────────
if [[ "$GPU_MODE" == "nvidia" ]]; then
    echo ">>> GPU-Selbsttest (torch sieht die Karte?) ..."
    gpu_ok=0
    for _ in $(seq 1 24); do
        if docker compose "${COMPOSE_ARGS[@]}" ps --format '{{.Service}} {{.State}}' 2>/dev/null | grep -q '^voicebox running'; then
            break
        fi
        sleep 5
    done
    out=$(docker compose "${COMPOSE_ARGS[@]}" exec -T voicebox \
          python -c 'import torch;print("CUDA:", torch.cuda.is_available());print(torch.cuda.get_device_name(0) if torch.cuda.is_available() else "keine GPU")' 2>&1 || true)
    if grep -q 'CUDA: True' <<<"$out"; then
        gpu_ok=1
        ok "GPU aktiv: $(grep -v 'CUDA:' <<<"$out" | head -1)"
    else
        warn "GPU-Selbsttest negativ – Voicebox läuft auf CPU (weiter nutzbar, aber langsam)."
        warn "Ausgabe: $(tr '\n' ' ' <<<"$out" | cut -c1-300)"
        warn "Typische Ursachen: Host-Treiber fehlt/geladen? /dev/nvidia* in den CT"
        warn "durchgereicht? nvidia-container-toolkit im CT? Siehe README-Abschnitt GPU."
        # Compose bleibt bewusst mit GPU-Overlay stehen: sobald der Host-Treiber
        # nachgezogen ist, greift die Karte ohne Neuinstallation. Der CPU-Fallback
        # von Voicebox (Auto-Detection) übernimmt bis dahin automatisch.
    fi
fi

echo ">>> Setup fertig."
INNEREOF
}

# ── NVIDIA-Passthrough in den CT einrichten (Host-Seite) ───────────────────
# Unprivilegierte LXCs brauchen zwei Dinge:
#  1. Device-Nodes (pct set -devN …) – Proxmox erzeugt Mount + Device-Allow.
#  2. Treiber-Libs im CT (lxc.mount.entry in /etc/pve/lxc/<id>.conf) – sie
#     sind im unprivilegierten CT nicht vorhanden, der Toolkit im CT findet
#     sie aber genau dort und injiziert sie in den Docker-Container.
setup_lxc_gpu() {
    local ct_id="$1"
    local dev gid idx=0
    local marker="# VoiceBoxServer: NVIDIA-Passthrough"

    header "🎮 NVIDIA-Passthrough in Container $ct_id"

    if ! host_has_nvidia; then
        warn "Keine NVIDIA-Geräte auf dem Host (/dev/nvidiactl, /dev/nvidia0 fehlen) – CPU-only."
        return 0
    fi
    local drv
    drv=$(host_nvidia_driver_version || true)
    if [[ -n "$drv" ]]; then
        ok "Host-Treiber: ${drv}"
    else
        warn "Host-Treiberversion nicht ermittelbar (/proc/driver/nvidia/version) – fahre fort."
    fi

    # 1. Device-Nodes durchreichen. -devN ist der Proxmox-Weg für
    #    unprivilegierte Container (erzeugt Mount-Entry + cgroup-Allow).
    local devs=("${NVIDIA_DEV_DIR}/nvidiactl" "${NVIDIA_DEV_DIR}/nvidia0" \
                "${NVIDIA_DEV_DIR}/nvidia-uvm" "${NVIDIA_DEV_DIR}/nvidia-uvm-tools")
    local have_devs=()
    for dev in "${devs[@]}"; do
        if [[ -e "$dev" ]]; then
            have_devs+=("$dev")
        fi
    done
    if [[ ${#have_devs[@]} -eq 0 ]]; then
        warn "Trotz Treiber keine /dev/nvidia*-Nodes gefunden – CPU-only."
        return 0
    fi
    for dev in "${have_devs[@]}"; do
        gid=$(stat -c '%g' "$dev" 2>/dev/null || echo "0")
        ok "Reiche $dev durch (Host-GID ${gid})"
        # PVE-Syntax: dev[n]: [[path=]<Pfad>][,gid=<int>][,mode=<oktal>]
        if ! pct set "$ct_id" "-dev${idx}" "path=${dev},gid=${gid}" >/dev/null 2>&1; then
            warn "pct set -dev${idx} ${dev} fehlgeschlagen – GPU evtl. unvollständig."
        fi
        idx=$((idx + 1))
    done

    # 2. Treiber-Libs in den CT mounten (read-only). Ohne sie meldet der
    #    Toolkit im CT "libcuda.so.1 not found" und Docker startet nicht.
    local conf="${PVE_LXC_DIR}/${ct_id}.conf"
    local lib
    local libs=()
    # Realpath auflösen: libcuda.so.1 ist ein Symlink auf libcuda.so.<treiber>.
    for lib in libcuda.so.1 libnvidia-ml.so.1 libnvidia-ptxjitcompiler.so.1 \
               libnvidia-nvvm.so.4 libnvidia-allocator.so.1 libnvidia-cfg.so.1 \
               libnvidia-gpucomp.so.1; do
        local p="${NVIDIA_LIB_DIR}/${lib}"
        if [[ -e "$p" ]]; then
            libs+=("$(readlink -f "$p")")
        elif [[ -e "/usr/lib64/${lib}" ]]; then
            libs+=("$(readlink -f "/usr/lib64/${lib}")")
        fi
    done
    # Deduplizieren (mehrere Namen können auf dieselbe Datei zeigen)
    local uniq_libs=()
    local seen=" "
    for lib in ${libs[@]+"${libs[@]}"}; do
        if [[ "$seen" != *" $lib "* ]]; then
            uniq_libs+=("$lib")
            seen+="$lib "
        fi
    done

    if [[ -f "$conf" ]]; then
        # Idempotenz: alten Block (inkl. Marker) entfernen, dann neu schreiben.
        if grep -qF "$marker" "$conf" 2>/dev/null; then
            cp "$conf" "${conf}.voicebox-bak"
            # Alle Zeilen ab dem Marker bis zum Ende des Blocks (Marker + folgende
            # lxc.mount.entry-Zeilen mit unserem Suffix) entfernen.
            awk -v m="$marker" '
                index($0, m) { skip=1; next }
                skip && /^lxc\.mount\.entry:.*voicebox-nvidia/ { next }
                { skip=0; print }
            ' "${conf}.voicebox-bak" > "$conf"
            rm -f "${conf}.voicebox-bak"
        fi
        {
            printf '%s\n' "$marker"
            for lib in ${uniq_libs[@]+"${uniq_libs[@]}"}; do
                # create=file: die Datei existiert im CT nicht und muss angelegt
                # werden (mount.entry legt sie ohne create nicht an).
                local rel="${lib#/}"
                printf 'lxc.mount.entry: %s %s none bind,ro,create=file # voicebox-nvidia\n' \
                    "$rel" "$rel"
            done
        } >> "$conf"
        ok "${#uniq_libs[@]} Treiber-Libs in ${conf} eingetragen"
        # Konfiguration gilt erst nach einem CT-Neustart. Der Aufrufer startet
        # den CT danach neu (siehe do_install).
        info "Container $ct_id wird neu gestartet, damit Devices/Libs greifen ..."
        pct stop "$ct_id" >/dev/null 2>&1 || true
        pct start "$ct_id" >/dev/null 2>&1 || warn "pct start nach GPU-Setup fehlgeschlagen."
        wait_for_ct_network "$ct_id" || true
    else
        warn "LXC-Config $conf nicht gefunden – Libs nicht eingetragen (GPU evtl. unvollständig)."
    fi
    return 0
}

# ── In-Container-Setup ausführen ───────────────────────────────────────────
run_inner_setup() {
    local ct_id="$1"
    header "⚙️  Installiere Voicebox im Container $ct_id"

    # DNS des Hosts in den Container bringen (dort resolviert der Build
    # garantiert – der DHCP-DNS des Zielnetzes war live unzuverlässig).
    local host_dns gpu_devices="" gpu_libs="" gpu_driver=""
    host_dns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null \
               | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    gpu_driver=$(host_nvidia_driver_version || true)

    write_inner_script
    # EIN fester Zielpfad – der Exec unten ruft exakt diese Datei auf.
    # (Früher Entwurf pushte nach /var/log und rief /root auf → "No such file".)
    pct push "$ct_id" "$TMP_DIR/setup-inner.sh" /root/setup-inner.sh

    # Variablen via env in den Container (kein Expansion-Heredoc → keine
    # Escaping-Gruben). set -o pipefail: ein Crash im Inner-Script darf nicht
    # durch `tee` maskiert werden.
    local is_update=0
    $UPDATE && is_update=1
    pct exec "$ct_id" -- env \
        APP_DIR="$APP_DIR" SRC_DIR="$SRC_DIR" DATA_DIR="$DATA_DIR" \
        REPO_URL="$REPO_URL" VERSION_PIN="$VERSION_PIN" \
        UI_PORT="$UI_PORT" BIND_ADDR="$BIND_ADDR" ALLOWED_HOSTS="$ALLOWED_HOSTS" \
        GPU_MODE="$(resolve_gpu_mode)" GPU_DEVICES="$gpu_devices" \
        GPU_LIBS="$gpu_libs" GPU_DRIVER="$gpu_driver" \
        HOST_DNS="${host_dns:-1.1.1.1}" IS_UPDATE="$is_update" \
        bash -c 'set -o pipefail; bash /root/setup-inner.sh 2>&1 | tee /var/log/voicebox-setup.log'
}

# ── Verifikation ───────────────────────────────────────────────────────────
verify_installation() {
    local ct_id="$1" tries=0 code=""

    header "✅ Verifikation"

    # systemd-Service aktiv?
    while true; do
        if pct exec "$ct_id" -- systemctl is-active --quiet voicebox 2>/dev/null; then
            ok "Service voicebox läuft (systemctl is-active)"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            die "Service voicebox läuft nicht.\n  Debug: pct exec $ct_id -- journalctl -u voicebox -e && pct exec $ct_id -- systemctl status voicebox"
        fi
        sleep 1
    done

    # Container oben? Nicht nur auf den Namen prüfen, sondern auf den STATUS:
    # `restarting` bedeutet Crash-Loop – der Health-Check würde danach zwar
    # scheitern, aber die Fehlermeldung wäre irreführend ("Health antwortet
    # nicht" statt "Container crasht").
    local ps_out="" missing=""
    ps_out=$(pct exec "$ct_id" -- docker compose --project-directory "$APP_DIR" ps --format '{{.Service}} {{.State}}' 2>/dev/null || true)
    if ! grep -qE '^voicebox[[:space:]]+running' <<<"$ps_out"; then
        missing="voicebox (Status: $(awk '/^voicebox /{print $2}' <<<"$ps_out" || echo "nicht gestartet"))"
    fi
    if [[ -n "$missing" ]]; then
        die "Compose-Service fehlt oder ist nicht hochgekommen: ${missing}\n  Debug: pct exec $ct_id -- docker compose --project-directory $APP_DIR ps -a\n  Logs:  pct exec $ct_id -- docker compose --project-directory $APP_DIR logs --tail 60"
    fi
    ok "Compose-Service läuft (voicebox)"

    # Health-Endpoint: /health liefert JSON mit "healthy" (der echte Check des
    # Upstream-Images). Erststart kann Modell-Metadaten laden → großzügig.
    # Grube: `curl -w '%{http_code}'` gibt bei Verbindungsfehler bereits 000
    # aus – niemals zusätzlich `|| echo 000` anhängen (falsch-positiv).
    tries=0
    code="000"
    while true; do
        code=$(pct exec "$ct_id" -- curl -s -o /dev/null --max-time 5 -w '%{http_code}' \
               "http://127.0.0.1:${UI_PORT}/health" || true)
        if [[ "$code" =~ ^2[0-9][0-9]$ ]]; then
            ok "Health-Endpoint antwortet (HTTP ${code} auf Port ${UI_PORT})"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 60 ]]; then
            die "Health-Endpoint antwortet nicht (letzter HTTP-Code: ${code:-unbekannt}).\n  Debug: pct exec $ct_id -- docker compose --project-directory $APP_DIR logs --tail 60\n  (Erststart kann bei CPU-only minutenlang Modelle laden – dann ist ein Timeout normal.)"
        fi
        sleep 3
    done

    # Web-UI (das ist der eigentliche Nutzen): muss HTML ausliefern, nicht die
    # nackte API-JSON. Genau diese Verwechslung ist ein bekannter Upstream-
    # Fehlerfall (fehlgeschlagener Frontend-Build) – deshalb prüfen wir auf
    # "<div id=" bzw. "root".
    local body="" ui_code=""
    ui_code=$(pct exec "$ct_id" -- curl -s -o /tmp/ui.html --max-time 8 -w '%{http_code}' \
              "http://127.0.0.1:${UI_PORT}/" || true)
    body=$(pct exec "$ct_id" -- head -c 4000 /tmp/ui.html 2>/dev/null || true)
    if [[ "$ui_code" =~ ^2[0-9][0-9]$ ]] && grep -qiE '<div id="root"|<script' <<<"$body"; then
        ok "Web-UI wird ausgeliefert (HTML, HTTP ${ui_code})"
    elif [[ "$ui_code" =~ ^2[0-9][0-9]$ ]]; then
        warn "Port ${UI_PORT} antwortet (HTTP ${ui_code}), aber ohne erkennbares Frontend-HTML."
        warn "Das ist der bekannte Upstream-Fall 'UI zeigt JSON statt App' – der"
        warn "Frontend-Build ist im Image nicht angekommen. Abhilfe im CT:"
        info "  pct exec $ct_id -- docker compose --project-directory $APP_DIR build --no-cache"
        info "  pct exec $ct_id -- docker compose --project-directory $APP_DIR up -d"
    else
        die "Web-UI antwortet nicht (HTTP ${ui_code:-000}).\n  Debug: pct exec $ct_id -- docker compose --project-directory $APP_DIR logs --tail 60"
    fi

    # Erreichbarkeit vom PROXMOX-HOST aus (die Nutzer-URL läuft über die CT-IP;
    # im CT-Loopback kann alles OK sein, während die Bindung auf 127.0.0.1
    # steht oder eine Firewall draußen blockt).
    local ct_ip="" host_code=""
    ct_ip=$(get_ct_ip "$ct_id")
    if [[ -n "$ct_ip" ]]; then
        host_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
                    "http://${ct_ip}:${UI_PORT}/" || true)
        if [[ "$host_code" =~ ^2[0-9][0-9]$ ]]; then
            ok "Vom Host erreichbar: http://${ct_ip}:${UI_PORT} (HTTP ${host_code})"
        elif [[ "$BIND_ADDR" == "127.0.0.1" ]]; then
            info "Bind ist bewusst 127.0.0.1 – LAN-Zugriff ist damit abgeschaltet."
        else
            warn "Im CT OK, aber vom Proxmox-Host nicht erreichbar (HTTP ${host_code:-000} über http://${ct_ip}:${UI_PORT})."
            info "Prüfe CT-Firewall (pct config $ct_id | grep -E 'net0|firewall') und Bridge-Setup."
        fi
    fi
}

# ── Zusammenfassung ────────────────────────────────────────────────────────
print_summary() {
    header "🎙️  Voicebox ist bereit!"

    local ct_ip=""
    ct_ip=$(get_ct_ip "$CT_ID")
    if [[ -z "$ct_ip" ]]; then
        ct_ip="<IP-ADRESSE>"
    fi

    local gpu_resolved gpu_label
    gpu_resolved=$(resolve_gpu_mode)
    if [[ "$gpu_resolved" == "nvidia" ]]; then
        gpu_label="NVIDIA (CUDA) – Selbsttest siehe Log"
    else
        gpu_label="CPU-only (langsam; LuxTTS/Kokoro sind die schnellen Engines)"
    fi

    echo ""
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo -e "  ${GREEN}  🌐 Web-UI:    http://${ct_ip}:${UI_PORT}${NC}"
    echo -e "  ${GREEN}  🐚 Terminal:  pct enter ${CT_ID}${NC}"
    if [[ -n "$CT_PASSWORD" ]]; then
        echo -e "  ${GREEN}  🔑 Root-PW:   ${CT_PASSWORD}${NC}"
    fi
    echo -e "  ${GREEN}  🔧 Installer: v${INSTALLER_VERSION} (upstream ${UPSTREAM_OWNER}/${UPSTREAM_REPO})${NC}"
    echo -e "  ${GREEN}  📦 Git-Pin:   ${VERSION_PIN}${NC}"
    echo -e "  ${GREEN}  🎮 GPU:       ${gpu_label}${NC}"
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo ""
    echo -e "  ${CYAN}Erste Schritte:${NC}"
    echo "  1. http://${ct_ip}:${UI_PORT} im Browser öffnen"
    echo "  2. Voice-Profil anlegen (kurze Referenz-Aufnahme hochladen) oder"
    echo "     eine der 50+ Preset-Stimmen wählen"
    echo "  3. Text eingeben, Engine wählen, generieren"
    echo ""
    echo -e "  ${CYAN}Engines (Auswahl nach Hardware):${NC}"
    if [[ "$gpu_resolved" == "nvidia" ]]; then
        echo "  Mit GPU sind alle 9 Engines nutzbar; Qwen3-TTS (0.6B) ist ein guter"
        echo "  Allrounder, LuxTTS/Kokoro sind extrem schnell."
    else
        echo "  Auf CPU zuerst LuxTTS (~150× Echtzeit, ~1 GB) und Kokoro (82M)"
        echo "  probieren. Qwen3-TTS/Chatterbox/TADA sind CPU-only zäh."
    fi
    echo ""
    echo -e "  ${CYAN}API & MCP (der eigentliche Server-Mehrwert):${NC}"
    echo "  OpenAI-kompatibel:  POST http://${ct_ip}:${UI_PORT}/v1/audio/speech"
    echo "                      GET  http://${ct_ip}:${UI_PORT}/v1/models"
    echo "  MCP-Server:         http://${ct_ip}:${UI_PORT}/mcp"
    echo "  (Damit können Claude Code, Cursor, Cline & Co. in geklonten"
    echo "   Stimmen sprechen – Tool: voicebox_speak)"
    echo ""
    echo -e "  ${CYAN}Nützliche Befehle (exakt kopierbar):${NC}"
    echo "  Status:    ${ONE_LINER} --status"
    echo "  Update:    ${ONE_LINER} --update"
    echo "  Deinstall: ${ONE_LINER} --uninstall"
    echo "  Logs:      pct exec ${CT_ID} -- docker compose --project-directory ${APP_DIR} logs -f"
    echo "  Build-Log: pct exec ${CT_ID} -- tail -n 100 /var/log/voicebox-build.log"
    echo ""
    warn "Die API hat KEINE Authentifizierung – nur ins vertrauenswürdige LAN"
    warn "hängen. Hinter einem Reverse-Proxy zusätzlich --allowed-hosts setzen,"
    warn "sonst antwortet der Server mit 403 (Host-Check ab v0.7)."
    warn "Daten (Profile, DB, generierte Audios) liegen in ${DATA_DIR} im CT –"
    warn "ein --update erhält sie, pct destroy löscht sie. Backups: vzdump."
    if [[ "$CT_IP" == "dhcp" ]]; then
        warn "CT hat DHCP – für eine dauerhaft stabile URL eine DHCP-Reservierung"
        warn "im Router anlegen (die IP kann sich sonst ändern)."
    fi
    if [[ "$gpu_resolved" == "nvidia" ]]; then
        warn "NVIDIA-in-LXC bleibt Fummelei: nach Host-Treiber-Updates kann der"
        warn "Selbsttest kippen. Dauerhaft robust: VM mit PCIe-Passthrough."
    fi
}

# ── Install ────────────────────────────────────────────────────────────────
do_install() {
    header "🎙️  Installiere Voicebox (LXC)"
    info "Installer-Version: v${INSTALLER_VERSION}"

    if [[ $EUID -ne 0 ]]; then
        die "Bitte als root ausführen (auf dem Proxmox-Host)."
    fi
    if ! command -v pct >/dev/null 2>&1; then
        die "pct nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
    fi

    # Bereits vorhanden?
    local existing
    existing=$(find_ct_id_by_hostname || true)
    if [[ -n "$existing" ]]; then
        if $FORCE_RECREATE; then
            warn "Container $existing ($CT_HOSTNAME) existiert – --force: lösche und lege neu an."
            pct stop "$existing" || true
            pct destroy "$existing" --purge
        else
            die "Container $existing mit Hostname '$CT_HOSTNAME' existiert bereits.\n  Update:  ${ONE_LINER} --update\n  Neu aufsetzen:  ${ONE_LINER} --force"
        fi
    fi

    # Debian-Template sicherstellen (13 bevorzugt – Docker unterstützt trixie;
    # rV-Sortierung nimmt 13 vor 12, Fallback bleibt).
    # WICHTIG: Arch-Filter! Auf einem Host können Templates FREMDER Architektur
    # im Cache liegen (Live-Grube: arm64-Template mit NEUERER Versionsnummer
    # als das passende amd64 → Spawn-Fehler). Deshalb zuerst auf die
    # Host-Architektur filtern, dann versionssortieren.
    header "🧱 Container-Template"
    local arch template="" t_arch
    arch=$(host_arch)
    if [[ -z "$arch" ]]; then
        die "Host-Architektur $(uname -m) wird nicht unterstützt (amd64/arm64 erwartet)."
    fi
    info "Host-Architektur: $(uname -m) → Template-Suffix '${arch}'"

    template=$(pveam list local 2>/dev/null | awk '{print $1}' \
        | grep -o "debian-1[23]-standard[^ ]*_${arch}\\.tar[^ ]*" | sort -rV | head -1 || true)
    if [[ -z "$template" ]]; then
        info "Kein passendes Debian-12/13-Template (${arch}) vorhanden – lade es herunter ..."
        pveam update
        template=$(pveam available --section system 2>/dev/null \
            | grep -o "debian-1[23]-standard[^ ]*_${arch}\\.tar[^ ]*" | sort -rV | head -1 || true)
        if [[ -z "$template" ]]; then
            die "Kein debian-12/13-standard-Template für ${arch} gefunden (pveam available leer?)."
        fi
        pveam download local "$template"
    fi
    ok "Template: $template"

    # Gegenprobe: geladenes Template muss zur Host-Architektur passen – falls
    # pveam (unerwartet) ein Fremd-Arch-Template liefert, hier hart abbrechen
    # statt später mit kryptischem Spawn-Fehler.
    # (Nicht mit tr -d '_.tar' arbeiten – das löscht die Zeichen einzeln!)
    t_arch="${template%.tar*}"      # debian-13-standard_13.6-1_amd64
    t_arch="${t_arch##*_}"          # amd64
    if [[ "$t_arch" != "$arch" ]]; then
        die "Template '${template}' passt nicht zur Host-Architektur ($(uname -m) → ${arch}).\n  Bitte ein ${arch}-Template bereitstellen: pveam available --section system | grep ${arch}"
    fi

    # ID & Passwort
    if [[ -z "$CT_ID" ]]; then
        CT_ID=$(find_free_id)
        info "Nächste freie CT-ID: $CT_ID"
    fi
    if [[ -z "$CT_PASSWORD" ]]; then
        CT_PASSWORD=$(openssl rand -base64 12 2>/dev/null || true)
        if [[ -z "$CT_PASSWORD" ]]; then
            CT_PASSWORD="voicebox-$(date +%s)"
        fi
    fi

    # Container anlegen
    header "🚀 Erzeuge Container $CT_ID ($CT_HOSTNAME)"
    local net0="name=eth0,bridge=${CT_BRIDGE},ip=${CT_IP}"
    if [[ -n "$CT_GATEWAY" ]]; then
        net0+=",gateway=${CT_GATEWAY}"
    fi
    net0+=",firewall=0"
    local ssh_keys_args=()
    if [[ -n "$CT_SSHKEY" ]]; then
        if [[ "$CT_SSHKEY" == http://* || "$CT_SSHKEY" == https://* ]]; then
            info "Lade SSH-Public-Key herunter ..."
            wget -q --tries=3 -O "$TMP_DIR/sshkey.pub" "$CT_SSHKEY" || die "SSH-Key-URL nicht ladbar: $CT_SSHKEY"
        elif [[ -f "$CT_SSHKEY" ]]; then
            cp "$CT_SSHKEY" "$TMP_DIR/sshkey.pub"
        else
            die "SSH-Key-Datei nicht gefunden: $CT_SSHKEY"
        fi
        if [[ ! -s "$TMP_DIR/sshkey.pub" ]]; then
            die "SSH-Key-Datei ist leer: $CT_SSHKEY"
        fi
        SSH_KEY_FILE="$TMP_DIR/sshkey.pub"
        ok "SSH-Public-Key wird in den Container installiert (ssh-key-Login als root)"
        ssh_keys_args=(--ssh-public-keys "$SSH_KEY_FILE")
    fi
    pct create "$CT_ID" "local:vztmpl/${template}" \
        --hostname "$CT_HOSTNAME" \
        --cores "$CT_CORES" \
        --memory "$CT_MEMORY" \
        --swap "$CT_SWAP" \
        --rootfs "${CT_STORAGE}:${CT_ROOTFS}" \
        --net0 "$net0" \
        --unprivileged 1 \
        --features nesting=1,keyctl=1 \
        --onboot 1 \
        --start 1 \
        --password "$CT_PASSWORD" \
        "${ssh_keys_args[@]}"
    # pct create kann trotz intern fehlgeschlagenem Start Exit 0 liefern –
    # deshalb der explizite Status-Check mit Fehlerausgabe.
    verify_ct_started "$CT_ID"

    wait_for_ct_network "$CT_ID"
    verify_ct_dns "$CT_ID"

    # GPU-Passthrough VOR dem inneren Setup: der Toolkit-Install im CT und der
    # Docker-Build brauchen die Geräte schon. setup_lxc_gpu startet den CT neu.
    if [[ "$(resolve_gpu_mode)" == "nvidia" ]]; then
        setup_lxc_gpu "$CT_ID"
        verify_ct_dns "$CT_ID"
    elif [[ "$GPU_MODE" == "nvidia" ]]; then
        warn "--gpu nvidia erzwungen, aber der Host hat keine NVIDIA-Geräte – fahre CPU-only fort."
    fi

    run_inner_setup "$CT_ID"
    verify_installation "$CT_ID"
    print_summary
}

# ── Update ─────────────────────────────────────────────────────────────────
do_update() {
    header "🔄 Update Voicebox (Git-Pin ${VERSION_PIN}, Daten bleiben erhalten)"

    local ct_id
    ct_id=$(find_ct_id_by_hostname || true)
    if [[ -z "$ct_id" ]]; then
        die "Kein Container mit Hostname '$CT_HOSTNAME' gefunden.\n  Erst installieren:  ${ONE_LINER}"
    fi
    CT_ID="$ct_id"

    ensure_ct_running "$ct_id"
    verify_ct_dns "$ct_id"

    # GPU-Modus aus der bestehenden Installation übernehmen (nicht raten):
    # existiert das GPU-Overlay, war NVIDIA aktiv.
    if [[ -f "/etc/pve/lxc/${ct_id}.conf" ]] && \
       grep -qF "voicebox-nvidia" "/etc/pve/lxc/${ct_id}.conf" 2>/dev/null; then
        info "NVIDIA-Passthrough in der LXC-Config erkannt – GPU-Modus bleibt aktiv."
    fi

    run_inner_setup "$ct_id"
    verify_installation "$ct_id"

    ok "Update abgeschlossen – Profile, DB und generierte Audios blieben erhalten."
    print_summary
}

# ── Uninstall ──────────────────────────────────────────────────────────────
do_uninstall() {
    header "🗑️  Deinstalliere Voicebox"

    local ct_id
    ct_id=$(find_ct_id_by_hostname || true)
    if [[ -z "$ct_id" ]]; then
        warn "Kein Container mit Hostname '$CT_HOSTNAME' gefunden – nichts zu tun."
        return 0
    fi
    CT_ID="$ct_id"

    warn "Container $ct_id ($CT_HOSTNAME) wird GESTOPPT und GELÖSCHT."
    warn "ALLE Daten gehen verloren: Voice-Profile, Datenbank, generierte Audios, Modelle."
    if ! $ASSUME_YES; then
        local answer=""
        if ! read -r -t 60 -p "Wirklich löschen? (ja/NEIN): " answer; then
            die "Keine Bestätigung erhalten (nicht-interaktiv?) – nichts gelöscht.\n  Erzwingen:  ${ONE_LINER} --uninstall --yes"
        fi
        if [[ "$answer" != "ja" ]]; then
            info "Abgebrochen – nichts gelöscht."
            return 0
        fi
    fi
    pct stop "$ct_id" || true
    pct destroy "$ct_id" --purge
    ok "Container $ct_id entfernt."
}

# ── Status ─────────────────────────────────────────────────────────────────
do_status() {
    header "📊 Status Voicebox"
    info "Installer-Version: v${INSTALLER_VERSION} | Git-Pin: ${VERSION_PIN}"

    local ct_id
    ct_id=$(find_ct_id_by_hostname || true)
    if [[ -z "$ct_id" ]]; then
        warn "Kein Container mit Hostname '$CT_HOSTNAME' gefunden."
        info "Installieren:  ${ONE_LINER}"
        return 0
    fi
    CT_ID="$ct_id"

    pct list 2>/dev/null | awk -v id="$ct_id" '$1==id {print "Container:  " $1 " (" $2 ") – " $NF}'

    # Gestoppten CT nicht als "Service läuft nicht" fehldeklarieren
    local state
    state=$(pct status "$ct_id" 2>/dev/null | awk '{print $2}' || true)
    if [[ "$state" != "running" ]]; then
        warn "Container $ct_id ist nicht gestartet (${state:-unbekannt}) – Service/Stack/Web-UI ohne Start nicht prüfbar."
        info "Starten:    pct start $ct_id"
        return 0
    fi

    if pct exec "$ct_id" -- systemctl is-active --quiet voicebox 2>/dev/null; then
        ok "Service:   voicebox läuft (systemctl is-active)"
    else
        err "Service:   voicebox läuft NICHT"
        info "Logs:      pct exec $ct_id -- journalctl -u voicebox -e"
    fi

    local ps_out=""
    ps_out=$(pct exec "$ct_id" -- docker compose --project-directory "$APP_DIR" ps --format '{{.Service}} {{.State}}' 2>/dev/null || true)
    if [[ -n "$ps_out" ]]; then
        info "Stack:     $(echo "$ps_out" | tr '\n' ' ' | sed 's/ $//')"
    else
        warn "Stack:     docker compose ps lieferte nichts (Stack noch nie gestartet?)"
    fi

    # GPU-Status: Compose-Overlay vorhanden? Dann NVIDIA konfiguriert.
    if pct exec "$ct_id" -- test -f "${APP_DIR}/docker-compose.gpu.yml" 2>/dev/null; then
        local gpu_line=""
        gpu_line=$(pct exec "$ct_id" -- docker compose --project-directory "$APP_DIR" \
                   -f "${APP_DIR}/docker-compose.yml" -f "${APP_DIR}/docker-compose.gpu.yml" \
                   exec -T voicebox python -c 'import torch;print("cuda" if torch.cuda.is_available() else "cpu")' 2>/dev/null | tail -1 || true)
        if [[ "$gpu_line" == "cuda" ]]; then
            ok "GPU:       NVIDIA aktiv (torch sieht die Karte)"
        else
            warn "GPU:       NVIDIA konfiguriert, aber torch nutzt CPU (Treiber/Devices prüfen)"
        fi
    else
        info "GPU:       CPU-only konfiguriert"
    fi

    # HTTP-Check (ohne Secrets auszugeben)
    local code=""
    code=$(pct exec "$ct_id" -- curl -s -o /dev/null --max-time 4 -w '%{http_code}' \
           "http://127.0.0.1:${UI_PORT}/health" 2>/dev/null || true)
    if [[ "$code" =~ ^2[0-9][0-9]$ ]]; then
        ok "Health:    HTTP ${code}"
    else
        warn "Health:    HTTP ${code:-000} (Stack gestartet? Modell lädt noch?)"
    fi

    local ct_ip
    ct_ip=$(get_ct_ip "$ct_id")
    info "Web-UI:    http://${ct_ip:-<IP>}:${UI_PORT}"
    info "Daten:     ${DATA_DIR} (Profile, DB, Audios)"
    local usage=""
    usage=$(pct exec "$ct_id" -- sh -c "du -sh ${DATA_DIR} /var/lib/docker 2>/dev/null | awk '{print \$2\": \"\$1}' | tr '\n' ' '" 2>/dev/null || true)
    if [[ -n "$usage" ]]; then
        info "Belegung:  ${usage}"
    fi
}

# ── Main ───────────────────────────────────────────────────────────────────
main() {
    parse_args "$@"
    TMP_DIR=$(mktemp -d /tmp/voicebox-installer.XXXXXX)

    if $STATUS_CHECK; then
        do_status
    elif $UNINSTALL; then
        do_uninstall
    elif $UPDATE; then
        do_update
    else
        do_install
    fi
}

# VOICEBOX_LIB_MODE=1 lädt das Script nur als Bibliothek (Funktionen einzeln
# testbar) und startet die Installation nicht – der Harness nutzt das für die
# Direkt-Tests von host_arch/resolve_gpu_mode.
if [[ "${VOICEBOX_LIB_MODE:-}" != "1" ]]; then
    main "$@"
fi
