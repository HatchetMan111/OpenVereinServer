# 🤝 OpenVerein-Proxmox

**OpenVerein – die Open-Source-Vereinsverwaltung für eingetragene Vereine (e.V.) – als One-Click-LXC für Proxmox VE.**

[OpenVerein](https://github.com/KI-Klub-Werder-e-V/openverein) (AGPL-3.0) verwaltet Mitglieder, Gruppen, Beiträge & Rechnungen, SEPA-Lastschrift, EÜR-/GoBD-Buchhaltung, XRechnung, Spenden & Zuwendungsbestätigungen, Termine, Mail, Dokumente und ein Mitgliederportal. Alles selbst gehostet, vollständig exportierbar, komplette REST-API (`/api/v1`) mit OpenAPI-Doku und MCP-Anbindung für KI-Agenten.

![Vorschaubild der OpenVerein-Web-UI (Desktop, Demo-Verein)](docs/preview.png)

<p align="center">
  <img src="docs/preview-mobile.png" alt="OpenVerein auf dem Smartphone (390 px, Demo-Verein)" width="260">
</p>

| | |
|---|---|
| **Container** | Debian 13 (Fallback 12), unprivileged, 2 vCPU · 2048 MB RAM · 1024 MB Swap · 8 GB Disk (Default) |
| **Stack** | Node.js 24 (TypeScript per Type-Stripping) + Fastify, PostgreSQL 18 (PGDG), React/Vite-Frontend |
| **Dienst** | systemd-Service `openverein`, Web-UI/API auf Port **3300** |
| **Daten** | PostgreSQL-Datenbank `openverein` + Dateien unter `/var/lib/openverein/files` (bleiben bei `--update` erhalten) |
| **Konfiguration** | `/opt/openverein/.env` (Modus 600, Besitzer `openverein`, enthält `DATA_KEY`, DB-Passwort, SMTP) |
| **PWA** | Manifest, Icons (192/512/maskable + apple-touch 180), Service Worker, Offline-Banner – online-only, Details unten |
| **Modi** | Install / `--update` / `--status` / `--uninstall` / `--debug` / `--non-interactive` |

---

## Schnellstart

Auf dem Proxmox-VE-Host als root (Proxmox 8/9, x86_64 oder arm64):

```bash
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenVereinServer/main/install/openverein.sh)"
```

Das Script prüft die Umgebung, wählt automatisch Storage (Thin-Pool bevorzugt, aber nur mit Reserve – sonst `dir`/`lvm`) und ein zur Host-Architektur passendes Debian-13/12-Template, legt den LXC-Container an, installiert Node.js 24 und PostgreSQL 18, baut das Frontend, richtet den systemd-Service ein und verifiziert Health-Check, SPA/JS-Asset, PWA-Dateien und Erreichbarkeit vom Host.

Ohne Rückfragen (Automation):

```bash
CTID=126 CPU=2 RAM=2048 DISK=8 \
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenVereinServer/main/install/openverein.sh)" -- --non-interactive
```

> **Hinweis zu Optionen:** Optionen hängen hinter dem schließenden Anführungszeichen, z. B. `... " -- --update` oder `... " -- --id 126`. Der Installer akzeptiert beide Formen (`... " --update` und `... " -- --update`) und toleriert Copy-Paste-Überschuss wie einzelne Anführungszeichen.
>
> **Storage auf vollen Hosts:** Reicht der freie Platz auf keinem Storage für 8 GB (bzw. verletzt ein Thin-Pool die 25 %/5 GB-Reserve), bricht die Auto-Wahl mit klarer Meldung ab. Dann entweder aufräumen oder explizit wählen, z. B. `-- --non-interactive --storage local-lvm --rootfs 8` (Thin-Pool; der Installer prüft die Reserve bei explizit angegebenem Storage nicht – bitte selbst auf genug freien Platz achten).

---

## Was der Container bekommt

- **Node.js 24** (NodeSource; Fallback auf das offizielle nodejs.org-Tarball v24.24.0) – OpenVerein nutzt TypeScript-Type-Stripping direkt unter Node 24, kein Kompilieren nötig.
- **PostgreSQL 18** aus dem offiziellen PGDG-Repo inkl. `postgresql-contrib` (`unaccent` für die Suche). Eigene Rolle `openverein` + Datenbank `openverein` (UTF-8), zufälliges Passwort.
- **OpenVerein `main`** von GitHub (Tar-Archiv, kein Git nötig): `npm ci`, `vite build` nach `dist/web`, danach `npm prune --omit=dev`.
- **Atomarer Build mit Rollback:** Der neue Stand wird nach `/opt/openverein/app.new` gebaut, während der laufende Dienst erreichbar bleibt. Beim Swap wird der alte Stand zu `app.old`; schlägt der Healthcheck nach dem Neustart fehl, wird `app.old` automatisch zurückgerollt (`Vorheriger Stand wurde wiederhergestellt`).
- **Dienstbenutzer `openverein`** (Systemuser, kein Login), gehärtete systemd-Unit (`ProtectSystem=strict`, `ReadWritePaths=/var/lib/openverein`, `AF_NETLINK` erlaubt).
- **Persistente Daten**: PostgreSQL-Cluster im Container + `/var/lib/openverein/files`. `--update` ersetzt nur Code/Frontend und lässt Daten, `.env` und `DATA_KEY` unangetastet. Eine automatisch aus der CT-IP erzeugte `PUBLIC_URL` wird bei IP-Wechsel nachgezogen (eine eigene Domain in `.env` nie ohne `--public-url`).
- **Automatische Migrationen**: Die App wendet beim Start alle `migrations/*.sql` an – auch nach Updates.
- **Mobile-Fix im Build**: Nach `vite build` wird `<style id="openverein-mobile-fix">` in `dist/web/index.html` eingebettet (Upstream-UI hat u. a. 15-px-Inputs): `html, body { overflow-x: clip; overscroll-behavior-x: none }`, innere Scroller mit `overscroll-behavior-x: contain`, Eingabefelder ≥ 16 px (iOS-Zoom-Schutz), Touch-Ziele ≥ 40 px auf groben Zeigern.
- **PWA-Bausteine im Build** (kein CDN, keine externen Downloads):
  - `manifest.webmanifest` (Name „OpenVerein – Vereinsverwaltung“, `display: standalone`, Theme `#12355b`, Icons 192/512/maskable)
  - Icons `/icons/icon-192.png`, `/icons/icon-512.png`, `/icons/icon-maskable-512.png`, `/icons/apple-touch-icon-180.png` (aus dem Upstream-Favicon abgeleitet, in den Installer eingebettet)
  - `sw.js`: App-Shell-Precache mit Build-ID, Netzwerk-first für Navigationen mit Fallback auf gecachtes `index.html`, **nie** `/api`, `/mcp`, `/oauth` oder Non-GET im Cache; alte `openverein-shell-*`-Caches werden beim Aktivieren gelöscht
  - Meta-Tags, Offline-Banner („Keine Verbindung zum Server …“ + „Erneut versuchen“) und SW-Registrierung in `index.html`
- **Health-Pfad**: `GET /api/v1/health` → `{"ok":true}` (HTTP 200).
- **Strikte Verifikation nach Install/Update**: SPA-HTML (`id="root"`), JS-Asset (HTTP 200 + JavaScript-Content-Type), alle PWA-Pfade, Manifest-Erreichbarkeit vom Host, Host-Health und Web-UI-Content-Type.
- **Root-Passwort**: Interaktiv verdeckt abgefragt (Wiederholung, leer = automatisch generieren) und per `chpasswd`-stdin gesetzt – **nicht** als `pct create --password`-Argument in `ps` und **nicht** in der Installer-Logdatei (`/tmp/openverein-install.log`, Modus 600). Anzeige einmal in der Zusammenfassung.
- **Fehlerkette**: ERR-Trap mit Exit-Code, Zeile, Befehl, Phase, CTID, Container-Diagnose (`systemctl status`, `journalctl -n 100`, Inner-Setup-Log) und letzten 40 Zeilen der Logdatei; Logdatei wird per FIFO+`tee` vollständig geflusht. `--debug` liefert den vollständigen `bash -x`-Trace.

---

## Funktionen (Upstream-Überblick)

| Bereich | Highlights |
|---|---|
| **Mitglieder** | Gruppenmitgliedschaften, Haushalte mit Familienrabatt, eigene Felder, Dubletten, Massenaktionen, Ehrungen, Listen als PDF/vCard |
| **Geld** | Beiträge mit Altersstaffeln, Angebote & Rechnungen, Mahnwesen, SEPA-Lastschrift, CAMT-Import, XRechnung (UBL/CII/ZUGFeRD), Briefe als Duplex-PDF |
| **Bücher** | EÜR auf GoBD-Journal, Belege & Kassenbuch, DATEV-Export, Soll-Ist, Spenden & Zuwendungsbestätigungen nach BMF-Muster |
| **Vereinsleben** | Termine mit Zu-/Absagen, Wartelisten, ICS-Feed & öffentliches Kalender-Widget, Mail mit Vorlagen, Dokumente mit Ordnerrechten, Inventar & Verleih, Umfragen, Aufgaben, Protokolle |
| **Portal** | Selbstbedienung für Mitglieder: Datenänderungen, Rechnungen mit GiroCode, Dokumente, Termine, Umfragen, Auslagenerstattung |
| **Plattform** | Rollen mit Feldbeschränkungen, TOTP/Passkey für Finanzen, API-Tokens, OpenAPI, signierte Webhooks, Komplettexport, DSGVO-Werkzeuge, MCP-Server für KI-Agenten |

---

## Produktiv nutzen – Schritt für Schritt

1. **Vorbereiten & sichern:** Vor der Installation Snapshot/Backup des Proxmox-Hosts bzw. der bestehenden CTs/VMs anlegen (`vzdump`), genug Storage-Platz prüfen (`pvesm status --content rootdir`) und eine feste IP oder DHCP-Reservierung für den Container einplanen. Optional statische IP direkt mitgeben: `-- --ip 10.120.1.91/24 --gateway 10.120.1.1`.
2. **Installieren:** Den One-Liner oben als root auf dem Proxmox-Host ausführen. Interaktiv werden CT-ID, CPU/RAM/Disk, unprivileged (Standard: ja), optionale statische IP und das Root-Passwort (verdeckt, leer = generieren) abgefragt. Zusammenfassung mit URL, CT-ID, Root-Passwort und echten Ressourcen aus `pct config` notieren; das Root-Passwort erscheint **einmal** und wird nicht in die Logdatei geschrieben.
3. **Erster Login & Zugänge:** `http://<CT-IP>:3300` öffnen und auf der Einrichtungsseite Verein sowie das erste Admin-Konto anlegen (das Admin-Passwort für OpenVerein wählst du dort selbst; der Installer legt bewusst kein Standardkonto an). Danach in der App unter Einstellungen weitere Rollen/Zugänge einladen, für Finanzen TOTP/Passkey aktivieren und das CT-Root-Passwort bei Bedarf ändern (`pct exec <CTID> -- passwd`).
4. **Netzwerk & Absicherung:** Port 3300 nur im LAN/VPN erreichbar lassen. Proxmox-Firewall (Datacenter/Node/CT) aktivieren und nur `3300/tcp` aus dem LAN erlauben; SSH nur über `pct enter <CTID>`. Für Zugriff aus dem Internet einen TLS-Reverse-Proxy (Caddy/nginx) oder Tailscale davor setzen – Port 3300 nicht direkt ins Internet freigeben.
5. **App konfigurieren:** In `/opt/openverein/.env` (Modus 600, Besitzer `openverein`) `SMTP_URL`, `MAIL_FROM`, ggf. `PUBLIC_URL`/`COOKIE_SECURE`/`TRUST_PROXY` eintragen und danach neu starten:
   ```bash
   pct exec <CTID> -- sed -i 's|^SMTP_URL=.*|SMTP_URL=smtps://benutzer:passwort@smtp.example.org:465|' /opt/openverein/.env
   pct exec <CTID> -- sed -i 's|^MAIL_FROM=.*|MAIL_FROM="TSV Muster <vorstand@example.org>"|' /opt/openverein/.env
   pct exec <CTID> -- systemctl restart openverein
   ```
   Zeitzone ist bereits `Europe/Berlin`; Organisation, Logo, Beitragsarten, Rollen und eigene Felder richtest du in der Web-UI ein. `DATA_KEY` aus `.env` sicher und **getrennt von den Backups** aufbewahren (verschlüsselt Bankdaten/IBANs).
6. **HTTPS für PWA & Offline:** Im LAN (HTTP) funktionieren Manifest, Icons und iOS-Web-Clip; Service Worker, Offline-Modus und der Chrome-Install-Prompt brauchen **HTTPS** (Secure Context). Dafür z. B. Caddy auf dem Host/CT davor setzen:
   ```bash
   # Beispiel /etc/caddy/Caddyfile auf einem Reverse-Proxy im LAN
   verein.example.org {
     reverse_proxy <CT-IP>:3300
   }
   ```
   Danach in `/opt/openverein/.env` `PUBLIC_URL=https://verein.example.org`, `COOKIE_SECURE=true` und – falls der Proxy auf demselben Host läuft – `TRUST_PROXY=loopback` setzen und `systemctl restart openverein` ausführen. Ein Zertifikat einer internen CA muss auf den Mobilgeräten vertraut sein.
7. **Backup einrichten & testen:** Regelmäßig sicherstellen, dass Container-Backups laufen (z. B. nächtlicher `vzdump`-Job auf ein zweites Ziel) **und** app-konsistent gesichert wird:
   ```bash
   pct exec <CTID> -- su - postgres -c "pg_dump -Fc openverein" > openverein-db.dump
   pct exec <CTID> -- tar -C /var/lib/openverein -czf - files > openverein-files.tar.gz
   pct exec <CTID> -- cat /opt/openverein/.env > openverein-env.backup
   ```
   `.env`/`DATA_KEY` getrennt von den Backups aufbewahren. **Einmal eine Wiederherstellung proben** (z. B. `pg_restore`/`createdb` in einem Test-CT oder temporären Container) und die 3-2-1-Regel beachten (3 Kopien, 2 Medien, 1 offline/unveränderlich).
8. **Updates:** Vorher Backup; dann denselben veröffentlichten One-Liner mit `-- --update` ausführen. Der Build läuft atomar in `app.new`; scheitert der Healthcheck, wird automatisch der vorherige Stand zurückgerollt. Datenbank-Migrationen laufen beim Start automatisch. Nach jedem Update `-- --status` ausführen und den Login in der Web-UI prüfen.
9. **Betrieb & Monitoring:** `-- --status` (Service, Version, Health, Datengröße), `pct status <CTID>`, `systemctl status openverein`, `journalctl -u openverein -f`, Disk-Auslastung (`pct exec <CTID> -- df -h /`). Einmal `pct reboot <CTID>` testen: Der Container startet wegen `onboot: 1` automatisch und die Web-UI ist wieder erreichbar.
10. **Sicherheit regelmäßig prüfen:** Systemupdates im Container (`pct exec <CTID> -- bash -c 'apt-get update && apt-get upgrade -y'`), App-Update per `--update`, starke individuelle Passwörter, Rollen nach Least Privilege, API-Tokens nur bei Bedarf, Root-Passwort ändern, Backups gegen Ransomware schützen (unveränderliches/offline Ziel). Logs enthalten keine Secrets; `.env` bleibt Modus 600.
11. **Deinstallation / Datenlöschung:** `-- --uninstall --yes` stoppt und löscht den Container inklusive Datenbank, Dateien und `DATA_KEY`. Eigene Backups/Kopien separat löschen und Aufbewahrungsfristen (z. B. GoBD/DSGVO) beachten. Für öffentliche oder gewerbliche Bereitstellung vorher die rechtlichen Pflichten (Impressum, Datenschutzerklärung, AVV) prüfen.

---

## Offline-Verhalten & PWA

OpenVerein ist eine **online-only** Vereinsverwaltung (Multi-User, Datenbank, Geld/Buchhaltung). Es gibt bewusst kein Fake-Offline:

- **Mit HTTPS (oder `http://localhost`):** Der Service Worker precacht die App-Shell (HTML, JS/CSS, Icons, Manifest, Fonts – alle lokalen Build-Dateien) und fängt Navigationen netzwerk-first mit Fallback auf das gecachte `index.html` ab. Fällt der Server aus, lädt die Oberfläche trotzdem (auch Deep-Links wie `/mitglieder`), zeigt aber ein deutliches Banner **„Keine Verbindung zum Server. OpenVerein braucht die Verbindung – Änderungen sind erst online wieder möglich.“** mit „Erneut versuchen“. API-Antworten, `/mcp`, `/oauth` und schreibende Requests werden **nie** gecacht; ohne Server gibt es keine erfundenen oder zwischengespeicherten Mitglieds-/Finanzdaten.
- **Im LAN über HTTP (`http://<CT-IP>:3300`):** Manifest, Icons und `apple-touch-icon` werden ausgeliefert; iOS „Zum Home-Bildschirm“ legt einen Web-Clip an. Service Worker, Offline-Modus und der Chrome-Install-Prompt sind ohne HTTPS nicht verfügbar (Secure-Context-Regel der Browser).
- **Cache-Aktualisierung:** Jeder Build erhält eine neue Cache-Version (`openverein-shell-<Zeitstempel>-<Version>`); alte `openverein-shell-*`-Caches werden beim Aktivieren gelöscht. `sw.js` und `manifest.webmanifest` werden netzwerk-first ausgeliefert. Es gibt keinen automatischen harten Reload mitten in Formularen – der neue Stand greift beim nächsten Öffnen/Reload.
- **Mitgliederportal:** Das Portal bringt upstream eine eigene kleine Offline-Seite (`portal-offline.html`, Scope `/portal`) mit; das Admin-Frontend bleibt davon unberührt.
- **Status:** Auf HTTP im LAN ist die PWA **eingeschränkt** (Manifest/Icons/Web-Clip, kein SW/Offline); über HTTPS ist sie **installierbar + offline App-Shell mit Banner** (online-only, keine Offline-Daten). Details und Test siehe Live-Nachweis.

---

## Optionen

Hinter das schließende Anführungszeichen anhängen, z. B. `... " -- --id 126`:

```
--id ID              Container-ID (Default: nächste freie ab pvesh nextid)
--hostname NAME      Container-Hostname (Default: openverein)
--storage NAME       Storage fürs rootfs (Default: automatisch, Thin-Pool nur mit Reserve)
--rootfs GB          Disk-Größe (Default: 8)
--cores N            vCPUs (Default: 2)
--memory MB          RAM (Default: 2048)
--swap MB            Swap (Default: 1024)
--bridge BR          Bridge (Default: vmbr0)
--ip CIDR            Statische IP statt DHCP (+ --gateway)
--gateway GW         Gateway für statische IP
--password PW        Root-Passwort des CTs (Default: interaktiv verdeckt abgefragt bzw. generiert)
--sshkey PFAD|URL    Public-Key für SSH-Login als root
--privileged         Privileged Container (nicht empfohlen)
--force              Vorhandenen CT gleichen Hostnamens löschen und neu anlegen
--tz ZONE            Zeitzone (Default: Europe/Berlin)
--port PORT          Web-UI/API-Port (Default: 3300, min. 1024)
--public-url URL     Öffentliche Adresse für Mail-Links (Default: http://<CT-IP>:<PORT>)
--smtp-url URL       Ausgehender Mailserver (Default: smtp://localhost:25)
--mail-from TEXT     Absender (Default: OpenVerein <verein@example.org>)
--yes / -y           Rückfragen überspringen
--non-interactive    Defaults + Umgebungsvariablen verwenden
--update             Code + Frontend aktualisieren (Daten & .env bleiben, Rollback bei Health-Fehler)
--status             Status anzeigen
--uninstall          Container stoppen und löschen (alle Daten weg)
--debug              Vollständiges bash -x-Trace (auch im Container)
```

Umgebungsvariablen: `CTID CPU RAM DISK SWAP UNPRIV BRIDGE STATIC_IP GATEWAY STORAGE CT_PASSWORD SSHKEY PORT TZ_NAME SOURCE_TARBALL_URL PUBLIC_URL SMTP_URL MAIL_FROM LOG_FILE`.
`--non-interactive` setzt `--yes` implizit; ein bestehender Container wird dabei **nicht** automatisch aktualisiert (Abbruch mit Hinweis auf `-- --update`/`-- --force`). Interaktiv wird bei vorhandenem Container ein Update angeboten.

---

## Update, Status, Deinstallieren

```bash
# Aktualisieren (Code/Frontend atomar neu bauen, Migrationen beim Start; Daten + .env bleiben)
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenVereinServer/main/install/openverein.sh)" -- --update

# Status (Service, Version, Health, Erreichbarkeit, Dateigröße)
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenVereinServer/main/install/openverein.sh)" -- --status

# Deinstallieren (löscht Container inkl. Datenbank, Dateien und DATA_KEY)
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenVereinServer/main/install/openverein.sh)" -- --uninstall
```

---

## Sicherheit & Backup

- **Backup:** Datenbank und Dateien liegen im Container. Regelmäßig sichern, z. B.:
  ```bash
  pct exec <CTID> -- su - postgres -c "pg_dump -Fc openverein" > openverein-db.dump
  pct exec <CTID> -- tar -C /var/lib/openverein -czf - files > openverein-files.tar.gz
  pct exec <CTID> -- cat /opt/openverein/.env > openverein-env.backup
  ```
  Die `.env` mit `DATA_KEY` gehört zum Backup-Konzept (aber getrennt von den Backups aufbewahren).
- **HTTPS/Internet:** Der Installer richtet HTTP im LAN ein (`COOKIE_SECURE=false`, `PUBLIC_URL=http://<IP>:3300`). Für Zugriff aus dem Internet einen Reverse Proxy mit TLS davor setzen und in `/opt/openverein/.env` `PUBLIC_URL=https://…`, `COOKIE_SECURE=true` sowie ggf. `TRUST_PROXY` anpassen; danach `systemctl restart openverein`. Siehe Upstream-Doku `docs/operations.md`.
- **Port nicht pauschal ins Internet öffnen** – nur im LAN oder über den TLS-Proxy.
- **`DATA_KEY` nicht in Chats/Logs teilen.** Der Installer zeigt das CT-Root-Passwort nur einmal an und schreibt es nicht in die Logdatei (bitte nach dem ersten Login ändern).
- **Updates:** Der Installer baut atomar (`app.new`/`app.old`) und rollt bei Health-Fehler automatisch zurück. Vor Updates trotzdem ein Backup/Snapshot anlegen.

---

## Architektur im Container

```
Browser ──► Fastify (Node 24, Port 3300) ──┬─ /api/v1 + /api/docs, /mcp
                                           ├─ / ─► dist/web (React/Vite-SPA + PWA: manifest.webmanifest, sw.js, icons/)
                                           └─ PostgreSQL 18 (127.0.0.1:5432)
                                                /var/lib/openverein/files (Uploads, Exporte)
systemd: openverein.service (User openverein, Restart=always, ProtectSystem=strict)
```

Bewusst **nativ statt Docker**: Node 24 führt die TypeScript-Quellen direkt aus, PostgreSQL läuft als Systemdienst – spart RAM und vermeidet Docker-in-LXC-Fallstricke (`nesting`/`keyctl` sind trotzdem gesetzt). Der Build im Inner-Setup läuft nach `/opt/openverein/app.new`, wird nach `npm prune --omit=dev` und PWA-Injektion atomar nach `/opt/openverein/app` getauscht (`app.old` für Rollback).

---

## Bekannte Stolpersteine

| Thema | Verhalten / Lösung |
|---|---|
| Node 24 nötig | OpenVerein verlangt `>=24` (Type-Stripping). Debian-Paket ist zu alt → NodeSource, Fallback nodejs.org-Tarball v24.24.0. |
| PostgreSQL 18 | Debian 13 liefert PG 17 → PGDG-Repo (`apt.postgresql.org`). `unaccent` kommt aus `postgresql-contrib` (im PGDG-Paket `postgresql-18` enthalten). |
| Storage voll | Thin-Pool wird nur gewählt, wenn nach der Disk min. 25 % / 5 GB frei bleiben; sonst `dir`/`lvm` mit genug Platz. Bei explizitem `--storage` wird keine Reserveprüfung vorgenommen. |
| `AF_NETLINK` | In der Unit ausdrücklich erlaubt – sonst schlagen Netzwerk-/Interface-Abfragen fehl (400/Fehler). |
| Port 3300 | Upstream-Standard. Über `--port` änderbar; der Installer erkennt ihn bei `--update` aus `.env`. |
| Mail | Ohne SMTP läuft die App, Mails bleiben aber liegen/werden nicht zugestellt → `SMTP_URL`/`MAIL_FROM` setzen und Service neu starten. |
| HTTP-Cookies | LAN-Modus `COOKIE_SECURE=false`; hinter HTTPS-Proxy auf `true` umstellen. |
| PWA/Offline | Service Worker und Install-Prompt nur über HTTPS oder `localhost`; im LAN-HTTP gibt es Manifest/Icons/iOS-Web-Clip. Details im Abschnitt „Offline-Verhalten & PWA“. |
| SW-Cache & Updates | Neuer Build = neuer Cache-Name; `sw.js`/`manifest.webmanifest` network-first; alte `openverein-shell-*`-Caches werden beim Aktivieren entfernt. |
| PUBLIC_URL bei IP-Wechsel | Automatisch aus CT-IP erzeugte `PUBLIC_URL` wird bei `--update` aktualisiert; eine eigene Domain in `.env` bleibt ohne `--public-url` erhalten. |
| Große Vereine | Für den Speicher-Bau des Komplettexports (`FULL_EXPORT_MAX_MB=500`) ggf. RAM erhöhen (`--memory 4096`). |
| Bestehender Container | Interaktiv wird ein Update angeboten; nicht-interaktiv bricht der Install ab → `-- --update` oder `-- --force`. |

---

## Aufbau & Erweiterung

**Projektstruktur (Installer-Repo):**

```
install/openverein.sh          Host-Installer (Proxmox) + eingebettetes In-Container-Setup (Heredoc)
deploy/openverein.service      systemd-Unit (Referenz; wird vom Installer identisch erzeugt)
harness/run.sh                 Mock-Harness (Fake-PVE via unshare, 57 Cases / 295 Assertions)
harness/ui_check.py            Playwright UI-/PWA-/Offline-Check (Mobil 320–430 px, Desktop 768–1920 px)
harness/capture_preview.py     Erzeugt docs/preview*.png aus der laufenden Demo-Instanz
docs/preview.png               Vorschaubild Desktop (1440×900, Demo-Verein)
docs/preview-mobile.png        Vorschaubild Mobil (390×844, Demo-Verein)
README.md                      Diese Anleitung
LICENSE                        MIT (Installer); OpenVerein selbst: AGPL-3.0
```

**Tests & Build ausführen:**

```bash
# Statische Prüfungen (Outer-Script)
bash -n install/openverein.sh && shellcheck -S warning install/openverein.sh

# Mock-Harness (ohne Proxmox, testet Argumente, Storage/Template, Container, Inner-Env,
# Verifikation, Fehlerkette, --force, --update, --status, --uninstall, PWA-Injektion,
# Inner-Script bash -n + shellcheck)
bash harness/run.sh

# UI-/PWA-/Offline-Check gegen eine laufende Instanz (Demo-Login)
BASE_URL=http://<CT-IP>:3300 \
AUTH_ROUTES=/,/mitglieder,/gruppen,/termine,/buchhaltung \
OV_EMAIL=demo@openverein.example OV_PASSWORD=verein-demo-2026 \
SHOTS_DIR=/tmp/ov-shots python3 harness/ui_check.py
```

Für den Service-Worker-/Offline-Test (Secure Context) einen SSH-Tunnel auf `localhost` legen und `OFFLINE_URL` setzen:

```bash
ssh -f -N -L 13300:<CT-IP>:3300 root@10.120.1.11
BASE_URL=http://<CT-IP>:3300 OFFLINE_URL=http://localhost:13300 \
OV_EMAIL=demo@openverein.example OV_PASSWORD=verein-demo-2026 \
AUTH_ROUTES=/,/mitglieder python3 harness/ui_check.py
```

**Aufbau des Installers:** `install/openverein.sh` läuft auf dem Proxmox-Host (Argumente, Storage-/Template-Wahl, `pct create`, Root-Passwort per `chpasswd`, Verifikation, Summary). Das In-Container-Setup steht als single-quoted Heredoc (`write_inner_script`) im Script und wird via `pct push` + `pct exec -- env …` gestartet; Änderungen dort immer mit `bash -n` und `shellcheck` prüfen (Harness-Case N5 extrahiert das Inner-Script automatisch). Dynamische Werte kommen ausschließlich als Env-Variablen in den Container (keine Heredoc-Expansion).

**Wie erweitere ich die App/UI?** Der Installer verändert den Upstream-Code nicht, sondern ergänzt nach `npm run build` nur `inject_enhancements()` im Inner-Script (Mobile-Fix-CSS, PWA-Dateien, Meta-Tags, Offline-Banner, SW-Registrierung). Eigene UI-Features gehören ins Upstream-Projekt (`src/web`, React/Vite) oder als zusätzliche Injektion in `inject_enhancements()` – dabei gilt: idempotent (Marker prüfen), keine API-Daten cachen, keine Secrets ins Frontend, Tests/Build in `harness/run.sh` + `harness/ui_check.py` erweitern. Für neue Installer-Optionen: `parse_args`, `validate_args`, `usage`, Doku und Harness-Case ergänzen; für neue Systemdienste/Schritte: Inner-Script + `verify_installation`.

**Konventionen:** Atomarer Build mit Rollback, keine Passwörter in `ps`/Logs, `.env` 600 beim Dienstuser, `set -Eeuo pipefail`, SIGPIPE-sichere Prüfungen (kein `cmd | grep -q`), ASCII-only in Proxmox-Metadaten, Logdatei `/tmp/openverein-install.log` mit Fehlerkette, alle Änderungen mit Harness + ShellCheck + Live-Test belegen.

---

## Dateien

```
install/openverein.sh          Host-Installer (Proxmox) + eingebettetes In-Container-Setup
deploy/openverein.service      systemd-Unit (Referenz; wird vom Installer identisch erzeugt)
harness/run.sh                 Mock-Harness (Fake-PVE via unshare, 57 Cases / 295 Assertions)
harness/ui_check.py            Playwright UI-/PWA-/Offline-Check (Mobil + Desktop + Modal + Fokus)
harness/capture_preview.py     Vorschaubilder erzeugen (Demo-Verein, 1440×900 + 390×844)
docs/preview.png               Vorschaubild Desktop (1440×900)
docs/preview-mobile.png        Vorschaubild Mobil (390×844)
README.md                      Diese Anleitung
LICENSE                        MIT (Installer); OpenVerein selbst: AGPL-3.0
```

---

## Tests & Verifikation

**Mock-Harness (ohne Proxmox):**

```bash
bash -n install/openverein.sh && shellcheck -S warning install/openverein.sh
bash harness/run.sh
```

Getestet werden u. a.: `--help`, alle Argument-Validierungen (inkl. Copy-Paste-Quoten, `--opt=Wert`, Zeilenumbruch im Passwort), Storage-Auswahl inkl. Thin-Reserve-Grenzen, arch-bewusste Template-Wahl, `pct create`-Argumente (ohne `--password`), explizites `pct set --onboot 1` + Verify, Root-Passwort per `chpasswd`-stdin und **nicht** in der Logdatei, ASCII-Description, In-Container-Setup-Env (`PORT`, `PUBLIC_URL`, `PUBLIC_URL_EXPLICIT`, `SMTP_URL`, `MAIL_FROM`), Idempotenz/`--force`, belegte CT-/VM-IDs, DNS-Fallback, Fehlerkette inkl. Log-Tail, Health-/SPA-/PWA-Verifikation, `--update` (Port-Erhalt, gestoppter CT, `--id`, explizite `--public-url`), `--status`, `--uninstall`, `--debug`, `bash -c`-`$0`-Fall und PWA-Injektion (single-/multiline-HTML, Icons, Manifest, SW-Syntax, Idempotenz). Das eingebettete Inner-Script wird zusätzlich mit `bash -n` und `shellcheck -S warning` geprüft.

**Live-Test über den veröffentlichten One-Liner auf Proxmox VE 9.1.1 (2027-01-01, ProxSmartHome 10.120.1.11):**

- **Getesteter Installer:** Commit `2382441` (**v1.1.1**, Raw-URL HTTP 200, SHA-256 `3d680c1a…`); die Basis-Installation lief mit Commit `258c73d` (v1.1.0), danach Live-Update auf `2382441`.
- **Frischer Install über den GitHub-Raw-One-Liner** (exakt: `bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenVereinServer/main/install/openverein.sh)" -- --non-interactive --force --id 126 --storage local-lvm --rootfs 8`) → **Exit 0**. `--storage local-lvm` explizit, weil der Host zu dem Zeitpunkt auf `local` nur ~3,5 GiB frei hatte (Auto-Wahl bricht dort bewusst ab; Thin-Reserve 25 %/5 GB wird bei explizitem Storage nicht geprüft – vorher `pvesm status` ansehen).
- **Container:** CT **126** `openverein` @ **`10.120.1.91:3300`** (DHCP), `unprivileged: 1`, `onboot: 1` (explizit gesetzt + aus `pct config` verifiziert), `features: nesting=1,keyctl=1`, 2 vCPU / 2048 MB RAM / 1024 MB Swap / 8 GiB Disk auf `local-lvm`, ASCII-Description `openverein - OpenVerein Vereinsverwaltung`; Template `debian-13-standard_13.6-1_amd64.tar.zst` (vorhanden, kein Download).
- **Laufzeit:** Node.js **v24.24.0**, npm 11.21.3, PostgreSQL **18.7** (PGDG, `psql (PostgreSQL) 18.7 (Debian 18.7-1.pgdg13+5)`), **127 Migrationen**, `.env` Modus `600` `openverein:openverein`, `/var/lib/openverein` Modus `750`; Installer-Log `/tmp/openverein-install.log` Modus `600` (Root-Passwort **nicht** enthalten, per `chpasswd`-stdin gesetzt). Root-Passwort einmal in der Zusammenfassung, nicht in Logs/Git/README (im Test auf dem Host in `/root/openverein-live.log`, Modus 600).
- **Verifikation (Installer):** Service `active`; `GET /api/v1/health` = 200 `{"ok":true}`; SPA + JS-Asset 200 `application/javascript` (im Container geprüft); alle PWA-Pfade 200; vom Host: Health 200, `/` 200 `text/html; charset=utf-8`, Manifest 200. Header: `/manifest.webmanifest` → `application/manifest+json`, `/sw.js` → `application/javascript; charset=utf-8`, `Cache-Control: public, max-age=0` (revalidiert bei jedem Abruf).
- **Update-Test** über denselben veröffentlichten One-Liner (`--update --yes --id 126`, Update von v1.1.0 auf v1.1.1) → **Exit 0**, Verifikation grün, `Update abgeschlossen – Daten, Konfiguration (inkl. DATA_KEY) und Dateien blieben erhalten.`; `.env`-SHA256 vorher/nachher identisch (`45ce2e17…`), neuer SW-Cache `openverein-shell-20270101122732-0` (vorher `…20270101113204-0`), neue Injektion (`ansicht=liste`, `preferTermineList`) aktiv, `app.old`/`app.new` nach Erfolg aufgeräumt.
- **Reboot-Test** (`pct reboot 126`): nach **31 s** wieder Health 200 (gesamt 41 s bis Service/IP geprüft), IP unverändert `10.120.1.91`, `systemctl is-active openverein` = `active`, `onboot: 1`, `/` und `/sw.js` wieder 200.
- **`--status`** über den veröffentlichten One-Liner (v1.1.1) → **Exit 0**: Container 126 running, Service läuft (Port 3300), Version `v0.2.0`, `http://10.120.1.91:3300 (Health HTTP 200)`, `/var/lib/openverein (8.0K)`.
- **UI-/PWA-/Offline-Check** (Playwright/Chromium, `harness/ui_check.py`):
  - **Frische Einrichtungsseite** (vor Demo-Seed): 320/360/375/390/414/430 px + 768/1024/1280/1440/1920 px, PWA-Bausteine und Offline-Test → **0 Probleme**.
  - **Demo-Verein** (fiktiv: „SV Lindenhof 1921 e.V.“, 150 Mitglieder, Login `demo@openverein.example`), 10 Routen (`/`, `/mitglieder`, `/termine`, `/gruppen`, `/buchhaltung`, `/beitraege`, `/rechnungen`, `/bank`, `/dokumente`, `/einstellungen`): Mobil 6 Breiten + Desktop 5 Breiten → **0 Probleme** (130 OK-Prüfungen): kein horizontales Scrollen, `overflow-x: clip`, `overscroll-behavior-x: none`, Inputs ≥ 16 px, Touch-Ziele ≥ 40 px, Desktop-Layout intakt. **Termine** startet auf ≤ 760 px nun standardmäßig in der lesbaren Listenansicht (Monatsraster bleibt umschaltbar; die Upstream-Monatsbalken sind nur 4 px hoch).
  - **Modal/Sheet** „Mitglied anlegen“: 390 px, 320 px und 1440 px vollständig im Viewport, interner Scroll, Schließen-Button erreichbar (Touch ≥ 40 px), schließt sauber.
  - **Fokus:** 10 sichtbare `:focus-visible`-Fokusringe bei Tab-Navigation (Desktop).
  - **PWA:** Manifest `HTTP 200 application/manifest+json` (`name`, `short_name`, `start_url`, `scope`, `display: standalone`, Theme `#12355b`, Background `#f3f4f1`); Icons 192×192, 512×512, maskable 512×512, apple-touch 180×180 alle HTTP 200 mit passenden naturalWidth/Height + Favicon; Meta `viewport-fit=cover`, `theme-color`, `description`, `apple-mobile-web-app-*`, `mobile-web-app-capable` vorhanden.
  - **Service Worker + Offline** über SSH-Tunnel `http://localhost:13300` (Secure Context): `navigator.serviceWorker.ready` aktiv, Cache `openverein-shell-20270101122732-0` mit **37 Dateien**, **keine `/api`-Einträge**; `context.set_offline(True)` → Reload zeigt App-Shell + Banner „Keine Verbindung …“ (kein weißer Bildschirm), Deep-Link `/mitglieder` offline ebenfalls mit Banner + Shell; nach `set_offline(False)` verschwindet das Banner. Login mit Demo-Passwort über die echte UI verifiziert.
  - **Vorschaubilder:** `docs/preview.png` (1440×900) und `docs/preview-mobile.png` (390×844 @2x) mit dem fiktiven Demo-Verein aufgenommen (keine echten Daten/Tokens).
- **Aufräumen:** Demo-Daten nach den Tests entfernt (`dropdb`/`createdb`, Dateiverzeichnis geleert, Service neu gestartet) → `GET /api/v1/setup` liefert `{"needsSetup":true}`, `/` 200, Service `active`. CT 126 bleibt als frische Live-Instanz für Phils eigenes Setup stehen.

---

## Rechtliches

- **Lizenz:** Der Installer ist **MIT**-lizenziert – siehe [LICENSE](LICENSE). Upstream [OpenVerein](https://github.com/KI-Klub-Werder-e-V/openverein) steht unter **AGPL-3.0-only**; Lizenz und Copyright des Upstream-Projekts bleiben unberührt. Wer OpenVerein über ein Netzwerk bereitstellt, muss den Quellcode inklusive eigener Änderungen unter AGPL-3.0 anbieten (AGPL §13) – der Installer klont den Upstream-Code unverändert aus dem öffentlichen Repo.
- **Drittkomponenten:** Es werden keine fremden Binaries gebündelt; der Container bezieht/installiert aus offiziellen Quellen (NodeSource/nodejs.org, PGDG `apt.postgresql.org`, Debian-Repos, Upstream-Tarball von GitHub). Wesentliche Laufzeitkomponenten und Lizenzen (jeweils in den Paketmetadaten des Upstream-Projekts):
  | Komponente | Lizenz |
  |---|---|
  | Node.js 24 | MIT |
  | PostgreSQL 18 | PostgreSQL License |
  | Fastify, @fastify/*, React, React Router, Vite, Zod, Kysely, pdf-lib, pdfkit, html-to-text, sanitize-html | MIT |
  | nodemailer | MIT-0 |
  | @tanstack/react-query, @tiptap/* | MIT |
  | lucide-react (Icons) | ISC |
  | @fontsource `source-sans-3`, `barlow-semi-condensed`, `source-sans` (lokal gebündelte Fonts) | SIL Open Font License 1.1 |
  | sharp (Bildverarbeitung) | Apache-2.0 |
  | @node-rs/argon2 | MIT |
  | @simplewebauthn/server, @simplewebauthn/browser | MIT |
  | openid-client | MIT |
  | @modelcontextprotocol/sdk | MIT |
  | libxml2-wasm | MIT |
  | fast-xml-parser, lean-qr | MIT |
  | @capacitor/* (Mobile-Hüllen, im Web-Betrieb ungenutzt) | MIT |
  | PWA-Icons in `dist/web/icons/` | abgeleitet vom Upstream-Favicon, AGPL-3.0 |
  Versionen/Lizenzen können sich mit Upstream-Updates ändern; verbindlich sind `package.json`/`LICENSE` im Upstream-Repo.
- **Datenschutz (Kurzfassung):** Die Anwendung läuft vollständig lokal im Container. **Keine Telemetrie, kein Analytics, keine Tracker, keine externen CDNs oder Fonts** – alle Assets (auch Schriften) werden lokal ausgeliefert; ausgehende Verbindungen entstehen nur durch den von dir konfigurierten SMTP-Server, ggf. aktivierte Integrationen (z. B. PayPal/OIDC/Webhooks) und die Update-/Installationsdownloads von GitHub, NodeSource, PGDG und Debian. Cookies werden nur technisch notwendig für die Session/Portal-Anmeldung und Step-up verwendet (kein Consent-Banner nötig, solange keine nicht-essentiellen Cookies/Tracker eingebunden werden). Gespeicherte personenbezogene Daten: Mitglieds-, Kontakt-, Bank-, Buchhaltungs-, Mail- und Dokumentdaten in PostgreSQL (`openverein`) und `/var/lib/openverein/files`; Zugriff nur über die App-Rollen bzw. `pct enter`. Löschung über `--uninstall` entfernt Container und Daten; eigene Backups/externe Kopien müssen separat gelöscht werden. Demo-Daten (`seed:demo`) sind fiktiv (SV Lindenhof 1921 e.V., Erika Mustermann) und gehören nicht in einen Produktivverein.
- **Betrieb:** Nur im eigenen Netz/VPN betreiben. Öffentliche oder gewerbliche Bereitstellung (Impressum/Anbieterkennzeichnung, Datenschutzerklärung, ggf. AVV/TOM, Aufbewahrungsfristen für Buchhaltungsdaten wie GoBD) liegt in der Verantwortung des Betreibers. Bei Verarbeitung sensibler Daten (z. B. Bankdaten, Gesundheits-/Sozialdaten) vorher rechtlich prüfen.
- **Haftung:** Die Software wird **ohne Gewähr** bereitgestellt; Nutzung auf eigene Verantwortung. Es handelt sich um keine Rechtsberatung. Sicherheitslücken bitte an die Maintainer des Upstream-Projekts bzw. das Installer-Repo melden (keine Exploit-/Angriffswerkzeuge).
- **Lizenz des Gesamtprojekts:** Installer MIT; im Container läuft OpenVerein unter AGPL-3.0.

---

## Lizenz

Der Installer ist MIT-lizenziert (siehe `LICENSE`). OpenVerein selbst steht unter **AGPL-3.0** – Lizenz und Copyright des Upstream-Projekts bleiben unberührt.
