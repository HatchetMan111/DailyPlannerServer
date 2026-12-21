# 🗓️ Daily Planner – Proxmox VE Installer

Ein-Klick-Installer (LXC, Community-Scripts-Stil) für **[Daily Planner](https://github.com/bemorin/planner)** von Ben Morin – einen ruhigen, local-first Tages-, Wochen- und Jahresplaner (Vanilla-JS-PWA, MIT, v1.40.2).

Der Planer läuft komplett ohne Account und ohne Cloud: Deine Pläne werden im Browser (`localStorage`) gespeichert. Das Upstream-Projekt bringt einen eigenen, abhängigkeitsfreien Node-Server (`scripts/serve.mjs`) mit, der die Produktionsdateien inklusive CSP/Sicherheits-Headern und Redirects ausliefert – genau dieser Server läuft im Container als systemd-Service.

## Installation (One-Liner)

Auf dem **Proxmox-VE-Host als root** (Proxmox-Shell oder `sudo -i`):

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DailyPlannerServer/main/install/dailyplanner.sh)"
```

Mit Optionen (direkt hinter dem schließenden Anführungszeichen oder mit `--`):

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DailyPlannerServer/main/install/dailyplanner.sh)" -- --non-interactive --id 150
```

**Was das Script tut:** prüft Storage/Template → legt einen unprivilegierten Debian-13-LXC (Fallback Debian 12; Hostname `daily-planner`) an → installiert Node.js 22 (NodeSource) → klont `bemorin/planner` nach `/opt/daily-planner` → baut `dist/` mit `node scripts/build.mjs` (keine npm-Abhängigkeiten) → ergänzt die Mobile-Härtung (siehe unten) → schreibt und startet den systemd-Service `daily-planner` → verifiziert Service und HTTP-UI.

### Ressourcen

| Lastprofil | vCPU | RAM | Disk | Hinweis |
|---|---|---|---|---|
| Standard (empfohlen) | 1 | 512 MB | 4 GB | Node-Server + statische Dateien; Debian + Node 22 + Repo ≈ 250 MB |
| Mehrere Nutzer/mehr Traffic | 1–2 | 1024 MB | 4–8 GB | der Server ist rein statisch, kaum CPU/RAM-Bedarf |

Default: **1 vCPU, 512 MB RAM, 512 MB Swap, 4 GB Disk**, unprivileged, `onboot: 1`, DHCP, Port **8080**. Storage: automatisch (Thin-Pool zuerst, aber nur mit 25 %/min. 5 GB Reserve; sonst `dir`/`lvm` mit genug Platz).

### Optionen

```
--update                Vorhandene Installation aktualisieren (git fetch + Build + Restart)
--status                Status der Installation anzeigen (Exit 1, wenn Service/HTTP nicht grün)
--uninstall [--yes]     Container stoppen und löschen (Daten im Browser bleiben unberührt)
--non-interactive       Keine Rückfragen; Defaults / Umgebungsvariablen verwenden
--debug                 Bash-Trace (set -x) für die Fehlersuche
-h, --help              Hilfe

--id <CTID>             Container-ID (Default: pvesh get /cluster/nextid)
--hostname <name>       Container-Hostname (Default: daily-planner)
--ip <CIDR>             Statische IP, z. B. 10.120.1.50/24 (Default: DHCP)
--gateway <IP>          Gateway für statische IP
--port <n>              Web-Port (Default: 8080, 1024–65535)
--cores <n>             vCPU-Kerne (Default: 1)
--memory <MB>           RAM in MB (Default: 512)
--swap <MB>             Swap in MB (Default: 512)
--disk <GB>             Root-Disk in GB (Default: 4)
--storage <name>        Ziel-Storage (Default: automatisch)
--bridge <name>         Netzwerk-Bridge (Default: vmbr0)
--password <pw>         Root-Passwort im Container (Default: generiert)
--version <ref>         Upstream-Branch/-Tag (Default: main), z. B. v1.40.2
```

Umgebungsvariablen: `CTID CPU CORES RAM MEMORY SWAP DISK ROOTFS STORAGE BRIDGE STATIC_IP GATEWAY CT_PASSWORD PORT HOST_PORT TZ UNPRIV`

### Update / Status / Deinstallieren

```bash
# Update (überschreibt den CT nicht; holt Upstream, baut neu, startet Service neu)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DailyPlannerServer/main/install/dailyplanner.sh)" -- --update --id 150

# Status (CT-Zustand, IP, Service, HTTP, Version)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DailyPlannerServer/main/install/dailyplanner.sh)" -- --status --id 150

# Deinstallieren (stoppt und löscht den Container)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DailyPlannerServer/main/install/dailyplanner.sh)" -- --uninstall --id 150 --yes
```

Ohne `--id` findet `--update`/`--status`/`--uninstall` den Container über den Hostnamen `daily-planner`. Ein erneuter Installations-Lauf auf einen vorhandenen eigenen Container startet automatisch das Update.

## Nach dem Einrichten

1. Im Browser öffnen: `http://<CT-IP>:8080/` (URL steht in der Zusammenfassung am Ende der Installation).
2. **Erster Besuch:** `/` leitet einen frischen Browser auf `/welcome/` (Tour) um; „Open the planner“ öffnet den Planer (`/?start`). Danach merkt sich der Browser den Planer.
3. Pflicht: **Backup/Snapshot** des Proxmox-Hosts bzw. der bestehenden CTs/VMs vor der Installation; das Script fährt fremde CTs/VMs nicht an.
4. Root-Passwort wird einmal in der Zusammenfassung angezeigt – danach ändern (`pct enter <CTID>` → `passwd`).

## Architektur im Container

```
/opt/daily-planner/          Git-Clone von github.com/bemorin/planner (keine npm-Abhängigkeiten)
  └── dist/                  Produktions-Build (index.html, app.js, styles.css, welcome/, legal/, …)
/usr/bin/node                Node.js 22 (NodeSource)
systemd: daily-planner.service
  User=daily-planner (Systemuser, nicht root)
  ExecStart=/usr/bin/node /opt/daily-planner/scripts/serve.mjs --dist --lan --port 8080
  Restart=always, NoNewPrivileges, ProtectSystem=strict, ProtectHome, PrivateTmp
```

* Kein Docker, kein nginx, keine Datenbank. `scripts/serve.mjs` liefert `dist/` inklusive der Upstream-`_headers` (CSP, X-Frame-Options, Permissions-Policy, …) und `_redirects` aus.
* Der Service lauscht mit `--lan` auf `0.0.0.0:<PORT>` (Zugriff nur im LAN/VPN vorsehen, keine pauschale Internet-Freigabe).
* **Mobile-Härtung durch den Installer:** Nach jedem Build hängt das Script an `dist/styles.css`, `dist/welcome/landing.css`, `dist/contact/contact.css` und `dist/legal/legal.css` wenige Zeilen an (`html, body { overflow-x: clip; overscroll-behavior-x: none; }`, `.rp { overflow-x: clip; }`, Touch-Eingabefelder `font-size: 16px !important`). Grund: Upstream nutzt für Textareas 13,76 px (iOS-Safari zoomt beim Fokus automatisch hinein) und schützt `html/body` nicht explizit; die Deko-Animation der Welcome-Seite ragte bei 320 px um 1 px heraus. Das geschieht nur in `dist/` (generiert), nicht im Git-Checkout – `--update` baut `dist/` neu und wendet den Patch erneut an.

## Bekannte Stolpersteine

* **PWA/Offline & „Install app“ brauchen HTTPS:** Über `http://<CT-IP>:8080` funktioniert der Planer vollständig, aber Browser erlauben Service Worker und Installation nur in einem *secure context* (HTTPS oder localhost). Für Offline-Cache/Installierbarkeit einen Reverse Proxy mit TLS (Caddy/nginx) davor setzen.
* **Daten liegen im Browser, nicht im Container:** `localStorage` ist an Origin (Host **und** Port) gebunden. Andere IP/Port = leerer Planer. Umzug/Backup über die im Planer eingebaute Backup-Datei (Full backup export/import); Container löschen löscht keine Browserdaten, aber Wechsel der Adresse lässt sie unsichtbar werden.
* **Erster Besuch landet auf `/welcome/`:** Das ist Upstream-Verhalten (First-Visit-Weiterleitung ohne `daily-planner:`-Key im localStorage). „Open the planner“ bzw. `/?start` öffnet den Planer direkt.
* **Optionale Owner-API nicht enthalten:** Feedback/Waitlist/Admin-Dashboard laufen bei Upstream über Cloudflare Pages Functions + D1 und werden hier nicht aktiviert – ohne Konfiguration sendet der Planer nichts an Server.
* **Personal Sync nicht vorkonfiguriert:** Google-Drive-/Dropbox-Sync braucht eigene OAuth-Client-IDs (Build-Variablen) und HTTPS-Redirect-URIs (siehe Upstream `docs/PERSONAL_SYNC.md`).
* **Name/Logo:** Der Code ist MIT-lizenziert, der Name „Daily Planner by Ben Morin“ und das Logo aber nicht. Für eine öffentliche eigene Kopie anderen Namen/Logo verwenden (siehe `TRADEMARKS.md` im Upstream).
* **NodeSource:** Node.js 22 kommt vom offiziellen NodeSource-Repo (`setup_22.x`), da Debian 13 nur ein älteres Node mitbringt.

## Dateien in diesem Repo

```
install/dailyplanner.sh        Host-Installer = Ziel des One-Liners
deploy/dailyplanner.service    systemd-Unit (Quelle der Wahrheit; Installer schreibt identische Unit)
harness/run.sh                 Mock-Harness (40 Fälle, 221 Assertions) gegen gemockte Proxmox-/CT-Umgebung
harness/ui_check.py            Playwright-Mobile-Check (320–430 px, alle Ansichten/Modals)
README.md                      diese Datei
LICENSE                        MIT (Installer)
```

## Tests & Verifikation

### Mock-Harness (lokal)

```bash
bash harness/run.sh
# Ergebnis: 221 bestanden, 0 fehlgeschlagen (40 Fälle)
```

Abgedeckt: Argument-/Eingabevalidierung (`--id`, `--port`, `--cores`, `--memory`, `--disk`, `--hostname`, `--ip`, `--version`, unbekannte Optionen), Storage-Auswahl (Thin-Pool mit Reserve, `local`-Fallback, kein Platz, explizit), Template-Auswahl (Debian 13/12-Fallback, Download, Download-Fehler), `pct create`-Argumente (Netz, Rootfs, Features, onboot, tags), NodeSource-/apt-/git-Clone-/Build-Ablauf, systemd-Unit (Vergleich mit `deploy/dailyplanner.service`), Mobile-CSS-Patch in allen vier Stylesheets, Health-Check, Status (auch Port-Erkennung aus Unit), Update (fetch/reset/Build/Restart, gestoppter CT, fehlendes Ziel), Idempotenz, `--uninstall` (mit/ohne `--yes`), `bash -c`-Aufrufmuster (`$0`-Fallback), interaktive Abfragen und Fehlerketten (create/build/health/clone/template).

`bash -n install/dailyplanner.sh` und `shellcheck -S warning install/dailyplanner.sh` sind sauber.

### Live-Test

_Ausstehend – wird nach dem Test über den veröffentlichten GitHub-One-Liner auf ProxSmartHome hier mit Datum, CT-ID, IP, Exit-Codes, Reboot-, Update- und Mobile-Ergebnis ergänzt._

## Lizenz

Installer-Code: MIT (siehe [LICENSE](./LICENSE)). Daily Planner: MIT, Copyright (c) 2026 Ben Morin – siehe [bemorin/planner](https://github.com/bemorin/planner).
