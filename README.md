# 🎙️ VoiceBoxServer – Proxmox-Installer (KI-Stimmstudio)

Ein-Klick-Installer für [Voicebox](https://github.com/jamiepine/voicebox) (MIT) auf
Proxmox VE – im Stil der [Proxmox VE Community Scripts](https://community-scripts.github.io/ProxmoxVE/).

Voicebox ist das Open-Source-KI-Stimmstudio: **Voice-Cloning** aus wenigen Sekunden
Audio, **TTS in 23 Sprachen** über 9 Engines, **Stories-Editor**, Audio-Effekte,
eine **OpenAI-kompatible API** und ein eingebauter **MCP-Server** – eine
kostenlose Alternative zu ElevenLabs (Stimme ausgeben) **und** WisprFlow (Diktat)
in einer App.

> **Das ist die Server-Variante.** Die Tauri-Desktop-App wird hier nicht
> installiert. Stattdessen läuft das FastAPI-Backend mit der kompletten Web-UI als
> Docker-Container im LXC – kein Xvfb, kein noVNC, kein Desktop.

---

## 1. Installation

Auf dem **Proxmox-Host als root**:

```bash
bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/VoiceBoxServer/main/install/voicebox.sh)"
```

Das Script legt einen unprivilegierten LXC-Container an (nächste freie ID ab 200,
Hostname `voicebox`, 6 vCPU / 8 GB RAM / 64 GB Disk, `onboot: 1`), installiert
Docker und **baut das Voicebox-Image im Container**. Ein fertiges Image auf
ghcr.io gibt es (Stand v0.7.2) nicht; der Build dauert je nach Host **5–20
Minuten**. Danach ist die Web-UI unter `http://<CT-IP>:17493` erreichbar.

### Optionen

Direkt hinter dem schließenden Anführungszeichen anhängen:

```bash
bash -c "$(wget ... -qLO - https://raw.githubusercontent.com/HatchetMan111/VoiceBoxServer/main/install/voicebox.sh)" --id 210 --memory 16384 --gpu auto
```

| Option | Default | Bedeutung |
| --- | --- | --- |
| `--id` | nächste freie | Container-ID |
| `--hostname` | `voicebox` | CT-Hostname |
| `--storage` | `local-lvm` | Storage für rootfs |
| `--rootfs` | `64` | Disk in GB (Build-Layer + Images + Modell-Cache) |
| `--cores` | `6` | vCPUs – CPU-Inferenz skaliert mit Kernen |
| `--memory` | `8192` | RAM in MB (Minimum für EINE Engine; 16384 für mehrere) |
| `--swap` | `4096` | Swap (Puffer für Modell-Lade-Spitzen) |
| `--bridge` | `vmbr0` | Netzwerk-Bridge |
| `--ip` / `--gateway` | DHCP | Statische IP, z. B. `--ip 192.168.1.50/24 --gateway 192.168.1.1` |
| `--password` | generiert | Root-Passwort (wird in der Summary ausgegeben) |
| `--sshkey` | – | Public-Key-Datei oder URL |
| `--port` | `17493` | Web-UI-Port (Upstream-Default) |
| `--bind` | `0.0.0.0` | `127.0.0.1` = nur im Container erreichbar |
| `--gpu` | `auto` | `auto` / `nvidia` / `none` |
| `--allowed-hosts` | – | `VOICEBOX_ALLOWED_HOSTS` – **nur** für Reverse-Proxy |
| `--version` | `v0.7.2` | Git-Tag des Upstream |
| `--force` | – | Vorhandenen CT löschen und neu anlegen |
| `--yes` / `-y` | – | Rückfragen überspringen |
| `--update` | – | Im Container aktualisieren (Daten bleiben) |
| `--uninstall` | – | Container löschen (**alle Daten weg**) |
| `--status` | – | Status anzeigen |
| `--debug` | – | Vollständiges `bash -x`-Trace |

---

## 2. Hardware-Realität (bitte vorher lesen)

### CPU-only ist möglich, aber langsam

Voicebox läuft ohne GPU. Die Upstream-Docs nennen **5–50× langsamer** als
GPU-Betrieb. Schnell auf CPU:

- **LuxTTS** – ~1 GB, 48 kHz, **~150× Echtzeit** auf CPU
- **Kokoro** – 82M-Parameter-Modell, 54 Preset-Stimmen, sehr schnell

Zäh auf CPU: Qwen3-TTS (0.6B/1.7B), Chatterbox (Multilingual/Turbo),
HumeAI TADA, OmniVoice.

> **Empfehlung:** Ohne GPU mit **LuxTTS** oder **Kokoro** starten. Erst wenn das
> zu langsam ist, über GPU nachdenken.

### RAM

8 GB sind das Minimum für **eine** geladene Engine. Sollen mehrere Engines
gleichzeitig im Speicher bleiben (schnelles Umschalten), sind **16 GB+** sinnvoll.
Der Installer setzt bewusst **kein** Compose-Speicherlimit – die CT-Grenze ist der
echte Deckel, ein zusätzliches Limit führt bei Modell-Lade-Spitzen zu OOM-Kills
mitten im Betrieb.

### GPU

| Host | In LXC | Empfehlung |
| --- | --- | --- |
| **NVIDIA** | möglich, aber fummelig (Devices + Treiber-Libs + Toolkit mit `--no-cgroups`) | LXC ok zum Testen, **VM mit PCIe-Passthrough für Dauerbetrieb** |
| **AMD (ROCm)** | `/dev/kfd` + `/dev/dri` durchreichen | machbar, aber nicht im Installer |
| **Intel iGPU** | **nicht unterstützt** (XPU nur per Selbstbau aus den Quellen) | CPU-only |
| **Apple Silicon** | nicht möglich (kein Proxmox-Host) | – |

Der Installer richtet den NVIDIA-Pfad automatisch ein, wenn `/dev/nvidiactl` und
`/dev/nvidia0` auf dem Host existieren:

1. `pct set -devN path=/dev/nvidia*` (Proxmox-Device-Passthrough)
2. Treiber-Libs (realpath von `libcuda.so.1` & Co.) als read-only
   `lxc.mount.entry` in `/etc/pve/lxc/<id>.conf`
3. Im CT: `nvidia-container-toolkit` + `no-cgroups = true` (Pflicht im
   unprivilegierten LXC)
4. **Selbsttest** per `docker compose exec voicebox python -c 'torch.cuda.is_available()'`

Schlägt der Selbsttest fehl, läuft Voicebox **weiter auf CPU** (Auto-Detection im
Backend) und der Installer warnt laut – die Installation bricht nicht ab. Sobald
der Host-Treiber nachgezogen ist, greift die Karte ohne Neuinstallation.

**Bekannte Grenze:** Nach einem Host-Treiber-Update kann der Selbsttest kippen,
weil die gemounteten Lib-Versionen nicht mehr zum Treiber passen. Dann `--update`
(schreibt die Mounts neu) oder den Block in `/etc/pve/lxc/<id>.conf` prüfen.

---

## 3. Was im Server-Modus fehlt

Die Web-UI kann fast alles. **Nicht** verfügbar (Desktop-only):

- Globaler Diktat-Hotkey mit Auto-Paste in fremde Apps
- System-Audio-Capture („was der Rechner abspielt" aufnehmen)
- Natives Audio-Routing auf Ausgabegeräte

Verfügbar bleiben: Voice-Cloning, alle 9 Engines, 23 Sprachen, Stories-Editor,
Effekte, Generation-History, Presets, OpenAI-API, MCP.

Wer die Desktop-Features braucht: Desktop-App lokal installieren und in
**Settings → Server → Remote Mode** auf `http://<CT-IP>:17493` zeigen lassen.
Dann rechnet der Server, die App liefert nur die Oberfläche.

---

## 4. API und MCP – der eigentliche Server-Mehrwert

### OpenAI-kompatibel

```bash
curl -X POST http://<CT-IP>:17493/v1/audio/speech \
  -H 'Content-Type: application/json' \
  -d '{"model":"kokoro","input":"Hallo aus dem Homelab.","voice":"af_heart"}' \
  --output hallo.mp3
```

`GET /v1/models` listet die verfügbaren Modelle. Jeder OpenAI-TTS-Client
funktioniert durch Ändern der Base-URL.

### MCP-Server

```text
http://<CT-IP>:17493/mcp
```

Damit können Claude Code, Cursor, Cline & Co. über den Tool-Call `voicebox_speak`
in geklonten Stimmen sprechen. Das ist im Homelab der spannendste Teil: Agenten
bekommen eine Stimme, die dir gehört.

---

## 5. Sicherheit

**Die API hat keine Authentifizierung.** Das ist Upstream-Design (lokale
Single-User-App), keine Lücke des Installers.

- Nur ins **vertrauenswürdige LAN** hängen – nicht ins Internet
- Für Fernzugriff: VPN (WireGuard/Tailscale) statt Portfreigabe
- Wer einen Reverse-Proxy davor setzt: **`--allowed-hosts voicebox.example.com`**
  setzen, sonst antwortet der Server mit **403**. Ab v0.7 prüft Voicebox den
  `Host`-Header (DNS-Rebinding-Schutz) und die `Origin` der Browser-Requests.

Der Direktzugriff per `http://<CT-IP>:17493` im Browser funktioniert **ohne**
Extra-Konfiguration: Der `Origin` ist dann die eigene Adresse des Servers und wird
akzeptiert. Nur ein Proxy, der einen *fremden* Hostnamen weiterreicht, braucht
`--allowed-hosts`.

---

## 6. Daten, Backup, Update

| Pfad im CT | Inhalt |
| --- | --- |
| `/opt/voicebox/data` | Voice-Profile, SQLite-DB, generierte Audios |
| `/opt/voicebox/src` | flacher Repo-Klon (Build-Kontext) |
| Docker-Volume `voicebox-hf` | HuggingFace-Modell-Cache (überlebt Rebuilds) |

`/opt/voicebox/data` ist ein **Bind-Mount** – die Audios liegen direkt im
Container-Dateisystem und sind per `pct pull` oder SSH sofort greifbar.

- **Update:** `... " --update` (zieht den gepinnten Tag, baut neu, Daten bleiben)
- **Backup:** `vzdump <CT-ID>` wie bei jedem Container
- **Aufräumen:** `... " --uninstall`
- **Logs:** `pct exec <CT-ID> -- docker compose --project-directory /opt/voicebox logs -f`
- **Build-Log:** `pct exec <CT-ID> -- tail -n 100 /var/log/voicebox-build.log`

---

## 7. Bekannte Gruben (im Installer behandelt)

| Problem | Behandlung |
| --- | --- |
| Kein Prebuilt-Image | Build im CT, Log unter `/var/log/voicebox-build.log`, Fehlerkette mit Ursachen |
| `install -d` fehlt in Minimal-Templates | `mkdir -p` statt `install` |
| `/etc/apt/sources.list.d` fehlt | explizit angelegt (sonst scheitert der Toolkit-Repo-`sed`) |
| `/etc/os-release` fehlt | Codename-Fallback `bookworm` statt Abbruch unter `set -e` |
| DNS im CT nach Stunden tot | 3 Erfolge in Folge verlangt, sonst Fallback-Nameserver + dhclient-Hook |
| `curl -w %{http_code}` liefert `000` | nie zusätzlich `\|\| echo 000` (sonst falsch-positiv) |
| `pct create --start 1` mit Exit 0 trotz Spawn-Fehler | expliziter Status-Check mit voller Fehlerausgabe |
| Fremd-Arch-Template im Cache (arm64 auf x86) | Arch-Filter **vor** Versionssortierung |
| UI zeigt JSON statt App | Frontend-Check auf HTML; bei Fehlschlag Warnung mit `build --no-cache` |
| Service `restarting` (Crash-Loop) | Status-Prüfung statt bloßem Namens-Match → klare Fehlermeldung |
| `git clone` scheitert mit Exit 128 | abgefangen, Meldung mit Tag-/DNS-/Proxy-Hinweisen |
| Unvollständiger Repo-Klon | Vorabprüfung aller COPY-Quellen des Dockerfiles |
| Nginx-/Proxy-`Host`-Check → 403 | `--allowed-hosts` |
| NVIDIA im unprivilegierten LXC | `no-cgroups = true` + Device- + Lib-Passthrough + Selbsttest |
| Voicebox braucht GPL-3.0-Hinweis | Lizenzen bleiben im Image (`/app/legal`) |

---

## 8. Lizenz

Voicebox-Quellcode ist **MIT**, gebündelte Binaries sind **GPL-3.0** (wegen
GPL-Komponenten), einzelne Modell-Gewichte haben eigene Lizenzen –
**OmniVoice ist CC-BY-NC** (nicht kommerziell). Für kommerzielle Nutzung die
Lizenzdateien im Upstream-Repo prüfen.

Dieser Installer selbst steht unter MIT (siehe [`LICENSE`](LICENSE)).

---

## 9. Tests

```bash
bash harness/run.sh        # Mock-Harness, 206 Assertions
bash harness/run.sh -v     # mit Log-Dumps bei Fehlschlägen
shellcheck -S warning install/voicebox.sh harness/run.sh
```

Der Harness mockt Proxmox, Docker, systemd, curl, git und die NVIDIA-Toolchain und
fährt den Installer **end-to-end** durch – inklusive Bootstrap auf nacktem Debian,
GPU-Passthrough, Update-, Uninstall- und Status-Pfaden.

**Verifiziert:** `bash -n` ✓ · `shellcheck -S warning` ✓ · Harness 206/206 ✓ ·
Upstream-Tag `v0.7.2` geklont und alle COPY-Quellen des Dockerfiles geprüft ✓

**Noch offen:** Live-Lauf auf einem Proxmox-Host (Docker-Build, NVIDIA-Toolkit und
torch-Selbsttest sind bislang nur gemockt) sowie Reboot-Test.

---

## 10. Struktur

```text
VoiceBoxServer/
├── install/
│   └── voicebox.sh      # Ein-Klick-Installer (LXC + Docker-in-LXC)
├── harness/
│   └── run.sh           # Mock-Harness (206 Assertions)
├── README.md
└── LICENSE
```
