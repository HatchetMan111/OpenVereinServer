# 🤝 OpenVerein-Proxmox

**OpenVerein – die Open-Source-Vereinsverwaltung für eingetragene Vereine (e.V.) – als One-Click-LXC für Proxmox VE.**

[OpenVerein](https://github.com/KI-Klub-Werder-e-V/openverein) (AGPL-3.0) verwaltet Mitglieder, Gruppen, Beiträge & Rechnungen, SEPA-Lastschrift, EÜR-/GoBD-Buchhaltung, XRechnung, Spenden & Zuwendungsbestätigungen, Termine, Mail, Dokumente und ein Mitgliederportal. Alles selbst gehostet, vollständig exportierbar, komplette REST-API (`/api/v1`) mit OpenAPI-Doku und MCP-Anbindung für KI-Agenten.

| | |
|---|---|
| **Container** | Debian 13 (Fallback 12), unprivileged, 2 vCPU · 2048 MB RAM · 1024 MB Swap · 8 GB Disk (Default) |
| **Stack** | Node.js 24 (TypeScript per Type-Stripping) + Fastify, PostgreSQL 18 (PGDG) + contrib, React/Vite-Frontend |
| **Dienst** | systemd-Service `openverein`, Web-UI/API auf Port **3300** |
| **Daten** | PostgreSQL-Datenbank `openverein` + Dateien unter `/var/lib/openverein/files` (bleiben bei `--update` erhalten) |
| **Konfiguration** | `/opt/openverein/.env` (Modus 600, enthält `DATA_KEY`, DB-Passwort, SMTP) |
| **Modi** | Install / `--update` / `--status` / `--uninstall` / `--debug` / `--non-interactive` |

---

## Schnellstart

Auf dem Proxmox-VE-Host als root (Proxmox 8/9, x86_64 oder arm64):

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenVereinServer/main/install/openverein.sh)"
```

Das Script prüft die Umgebung, wählt automatisch Storage (Thin-Pool bevorzugt, aber nur mit Reserve – sonst `dir`/`lvm`) und ein zur Host-Architektur passendes Debian-13/12-Template, legt den LXC-Container an, installiert Node.js 24 und PostgreSQL 18, baut das Frontend, richtet den systemd-Service ein und verifiziert Health-Check und Erreichbarkeit vom Host.

Ohne Rückfragen (Automation):

```bash
CTID=125 CPU=2 RAM=2048 DISK=8 \
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenVereinServer/main/install/openverein.sh)" -- --non-interactive
```

> **Hinweis:** `--update`/`--status`/`--uninstall` hängen hinter dem schließenden Anführungszeichen, z. B. `... " --update`.

---

## Was der Container bekommt

- **Node.js 24** (NodeSource; Fallback auf das offizielle nodejs.org-Tarball v24.24.0) – OpenVerein nutzt TypeScript-Type-Stripping direkt unter Node 24, kein Kompilieren nötig.
- **PostgreSQL 18** aus dem offiziellen PGDG-Repo inkl. `postgresql-contrib` (`unaccent` für die Suche). Eigene Rolle `openverein` + Datenbank `openverein` (UTF-8), zufälliges Passwort.
- **OpenVerein `main`** von GitHub (Tar-Archiv, kein Git nötig): `npm ci`, `vite build` nach `dist/web`, danach `npm prune --omit=dev`.
- **Dienstbenutzer `openverein`** (Systemuser, kein Login), gehärtete systemd-Unit (`ProtectSystem=strict`, `ReadWritePaths=/var/lib/openverein`, `AF_NETLINK` erlaubt).
- **Persistente Daten**: PostgreSQL-Cluster im Container + `/var/lib/openverein/files`. `--update` ersetzt nur Code/Frontend und lässt Daten, `.env` und `DATA_KEY` unangetastet.
- **Automatische Migrationen**: Die App wendet beim Start alle `migrations/*.sql` an – auch nach Updates.
- **Mobile-Fix im Build**: Nach `vite build` wird ein kleines `<style id="openverein-mobile-fix">` in `dist/web/index.html` eingebettet (Upstream nutzt 15-px-Inputs und kein `overflow-x: clip`): `html, body { overflow-x: clip; overscroll-behavior-x: none }`, innere Scroller mit `overscroll-behavior-x: contain`, Eingabefelder ≥ 16 px (iOS-Zoom-Schutz) und Touch-Ziele ≥ 40 px auf groben Zeigern. Wird bei jedem `--update` neu angewandt.
- **Health-Pfad**: `GET /api/v1/health` → `{"ok":true}` (HTTP 200).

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

## Optionen

Hinter das schließende Anführungszeichen anhängen, z. B. `... " --id 125`:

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
--password PW        Root-Passwort des CTs (Default: generiert)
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
--update             Code + Frontend aktualisieren (Daten & .env bleiben)
--status             Status anzeigen
--uninstall          Container stoppen und löschen (alle Daten weg)
--debug              Vollständiges bash -x-Trace (auch im Container)
```

Umgebungsvariablen: `CTID CPU RAM DISK SWAP UNPRIV BRIDGE STATIC_IP GATEWAY STORAGE CT_PASSWORD SSHKEY PORT TZ_NAME SOURCE_TARBALL_URL PUBLIC_URL SMTP_URL MAIL_FROM`.

---

## Erste Schritte nach der Installation

1. **Web-UI öffnen:** `http://<CT-IP>:3300`
2. **Einrichtung:** Auf der Startseite Verein anlegen und das erste Admin-Konto registrieren.
3. **Mail konfigurieren:** In `/opt/openverein/.env` `SMTP_URL` und `MAIL_FROM` eintragen, danach im CT:
   ```bash
   pct exec <CTID> -- systemctl restart openverein
   ```
   Ohne SMTP werden Einladungen/Passwort-Mails nicht versendet (die App läuft weiter).
4. **`DATA_KEY` sichern:** Der Schlüssel in `/opt/openverein/.env` verschlüsselt Bankdaten (IBANs, SEPA-Dateien). Ohne ihn sind diese Felder in Backups nicht lesbar. Getrennt von den Backups aufbewahren (z. B. Passwortmanager).
5. **API-Doku:** `http://<CT-IP>:3300/api/docs`, OpenAPI unter `/api/v1/openapi.json`.

---

## Update, Status, Deinstallieren

```bash
# Aktualisieren (Code/Frontend neu bauen, Migrationen laufen beim Start; Daten + .env bleiben)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenVereinServer/main/install/openverein.sh)" -- --update

# Status (Service, Version, Health, Dateigröße)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenVereinServer/main/install/openverein.sh)" -- --status

# Deinstallieren (löscht Container inkl. Datenbank, Dateien und DATA_KEY)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenVereinServer/main/install/openverein.sh)" -- --uninstall
```

---

## Sicherheit & Backup

- **Backup:** Datenbank und Dateien liegen im Container. Regelmäßig sichern, z. B.:
  ```bash
  pct exec <CTID> -- su - postgres -c "pg_dump -Fc openverein" > openverein-db.dump
  pct exec <CTID> -- tar -C /var/lib/openverein -czf - files > openverein-files.tar.gz
  ```
  Die `.env` mit `DATA_KEY` gehört zum Backup-Konzept (aber getrennt von den Backups aufbewahren).
- **HTTPS/Internet:** Der Installer richtet HTTP im LAN ein (`COOKIE_SECURE=false`, `PUBLIC_URL=http://<IP>:3300`). Für Zugriff aus dem Internet einen Reverse Proxy mit TLS davor setzen und in `/opt/openverein/.env` `PUBLIC_URL=https://…`, `COOKIE_SECURE=true` sowie ggf. `TRUST_PROXY` anpassen; danach `systemctl restart openverein`. Siehe Upstream-Doku `docs/operations.md`.
- **Port nicht pauschal ins Internet öffnen** – nur im LAN oder über den TLS-Proxy.
- **`DATA_KEY` nicht in Chats/Logs teilen.** Der Installer zeigt nur das CT-Root-Passwort einmal an (bitte ändern).

---

## Architektur im Container

```
Browser ──► Fastify (Node 24, Port 3300) ──┬─ /api/v1 + /api/docs, /mcp
                                           ├─ / ─► dist/web (React/Vite-SPA)
                                           └─ PostgreSQL 18 (127.0.0.1:5432)
                                                /var/lib/openverein/files (Uploads, Exporte)
systemd: openverein.service (User openverein, Restart=always, ProtectSystem=strict)
```

Bewusst **nativ statt Docker**: Node 24 führt die TypeScript-Quellen direkt aus, PostgreSQL läuft als Systemdienst – spart RAM und vermeidet Docker-in-LXC-Fallstricke (`nesting`/`keyctl` sind trotzdem gesetzt).

---

## Bekannte Stolpersteine

| Thema | Verhalten / Lösung |
|---|---|
| Node 24 nötig | OpenVerein verlangt `>=24` (Type-Stripping). Debian-Paket ist zu alt → NodeSource, Fallback nodejs.org-Tarball. |
| PostgreSQL 18 | Debian 13 liefert PG 17 → PGDG-Repo (`apt.postgresql.org`). `unaccent` kommt aus `postgresql-contrib`. |
| Storage voll | Thin-Pool wird nur gewählt, wenn nach der Disk min. 25 % / 5 GB frei bleiben; sonst `dir`/`lvm` mit genug Platz. |
| `AF_NETLINK` | In der Unit ausdrücklich erlaubt – sonst schlagen Netzwerk-/Interface-Abfragen fehl (400/Fehler). |
| Port 3300 | Upstream-Standard. Über `--port` änderbar; der Installer erkennt ihn bei `--update` aus `.env`. |
| Mail | Ohne SMTP läuft die App, Mails bleiben aber liegen/werden nicht zugestellt → `SMTP_URL`/`MAIL_FROM` setzen. |
| HTTP-Cookies | LAN-Modus `COOKIE_SECURE=false`; hinter HTTPS-Proxy auf `true` umstellen. |
| Große Vereine | Für den Speicher-Bau des Komplettexports (`FULL_EXPORT_MAX_MB=500`) ggf. RAM erhöhen (`--memory 4096`). |

---

## Dateien

```
install/openverein.sh          Host-Installer (Proxmox) + eingebettetes In-Container-Setup
deploy/openverein.service      systemd-Unit (Referenz; wird vom Installer identisch erzeugt)
harness/run.sh                 Mock-Harness (Fake-PVE via unshare, 49 Cases)
harness/ui_check.py            Playwright-Mobile-Check (320–430 px, Login + Seiten)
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

Getestet werden u. a.: `--help`, alle Argument-Validierungen, Storage-Auswahl inkl. Thin-Reserve-Grenzen, arch-bewusste Template-Wahl, `pct create`-Argumente, In-Container-Setup-Env (`PORT`, `PUBLIC_URL`, `SMTP_URL`, `MAIL_FROM`), Idempotenz/`--force`, belegte CT-/VM-IDs, DNS-Fallback, Fehlerkette, Health-/SPA-Verifikation, `--update` (Port-Erhalt, gestoppter CT, `--id`), `--status`, `--uninstall` und `--debug`.

**Real über den veröffentlichten One-Liner auf Proxmox VE 9.1.1 getestet (2026-12-21, ProxSmartHome 10.120.1.11):**

- **Frischer Install über den GitHub-Raw-One-Liner** (`raw.githubusercontent.com/HatchetMan111/OpenVereinServer/main/install/openverein.sh`, Raw HTTP 200, SHA-256 identisch zu Commit `2912693`) → **Exit 0**
- Storage-Auto-Wahl: `local-lvm` (92 % belegt, Thin-Reserve 25 %/5 GB verletzt) → `local`, 8 GB Disk; Template `debian-13-standard_13.6-1_amd64.tar.zst` (vorhanden, amd64)
- CT **114** `openverein` @ **`10.120.1.184:3300`**, `unprivileged: 1`, `onboot: 1`, `features: nesting=1,keyctl=1`, 2 vCPU / 2048 MB RAM / 1024 MB Swap, 8 GB Disk
- Node.js **v24.24.0**, PostgreSQL **18.7** (PGDG), 123 Migrationen, Extensions `unaccent`, `pg_trgm`, `btree_gist`; `.env` Modus 600 `openverein:openverein`
- `systemctl is-active openverein` = `active`; `GET /api/v1/health` = 200 `{"ok":true}`; `GET /` = 200 (SPA); `GET /api/docs` = 200; `GET /api/v1/setup` = 200
- **Reboot-Test** (`pct reboot 114`): Service + PostgreSQL wieder `active`, Health + `/` wieder 200, IP unverändert `10.120.1.184`, `onboot: 1`
- **Update-Test** über denselben veröffentlichten One-Liner (`--update`): **Exit 0**, `.env`-SHA256 vorher/nachher identisch (`18d129e3…` – `DATA_KEY` + DB-Passwort erhalten), Service + HTTP grün, 123 Migrationen
- **`--status`** über den veröffentlichten One-Liner: Exit 0, Service `active`, Version `v0.2.0`, Health 200
- **UI-Mobile-Check** (Playwright/Chromium, 320/360/375/390/414/430 px, Mobile-Emulation): Einrichtungsseite, Login sowie angemeldet Dashboard, Mitglieder, Gruppen, Termine, Buchhaltung – **0 Probleme** (kein horizontales Scrollen, Inputs ≥ 16 px, `html overflow-x: clip`, `overscroll-behavior-x: none`, Touch-Ziele ≥ 40 px). Testverein danach entfernt (DB frisch → Einrichtungsseite aktiv). CT 114 bleibt als Live-Instanz stehen.

---

## Lizenz

Der Installer ist MIT-lizenziert (siehe `LICENSE`). OpenVerein selbst steht unter **AGPL-3.0** – Lizenz und Copyright des Upstream-Projekts bleiben unberührt.
