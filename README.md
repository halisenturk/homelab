# homelab — a small production environment on an old laptop

An old Dell laptop that runs 24/7 at home and hosts everything I build: Docker apps, my own web apps,
automations, AI assistant sessions and the monitoring and backups around them.
The goal was to make all of it **visible, manageable and rebuildable from scratch**, and to learn
system administration properly along the way. Every step is documented as *what / why / how it works*.

> **Built with Claude Code.** I worked step by step with an AI assistant (Claude Code): it diagnosed problems
> and drafted commands and scripts. I reviewed and approved every system change and ran every `sudo` step myself.
> The assistant has no password-less sudo on purpose.

![status](https://img.shields.io/badge/status-maintenance%20mode-brightgreen) ![containers](https://img.shields.io/badge/containers-19-blue) ![backups](https://img.shields.io/badge/backups-3--2--1%20%2B%20restore%20tested-success)

## At a glance

| Layer | What runs there |
|---|---|
| 5. Own apps | job-search dashboard, news-site pipeline, learning app, phone → server upload page, TV maintenance, [24/7 Claude Code sessions](https://github.com/halisenturk/claude-code-autopilot) |
| 4. Off-the-shelf apps | n8n (automation), Paperless-ngx (documents + OCR), Samba (file shares) |
| 3. Eyes (monitoring) | Uptime Kuma, Prometheus + Grafana, Dozzle, What's Up Docker, healthchecks.io (from outside) |
| 2. Management + door | Cockpit, Portainer, Homepage, Caddy (reverse proxy + HTTPS) |
| 1. Base | Ubuntu 26.04, Docker Compose, Tailscale, ufw, SSH (keys only), Syncthing, restic |

**Hardware:** Intel i7-8850H (6 cores / 12 threads), 31 GB RAM, 1 TB NVMe (system) + 1 TB SATA (backups).
A laptop is a nice server: the battery works as a small UPS (charging limited to 50–80% to keep it healthy).

## Architecture

```mermaid
flowchart LR
  subgraph Internet
    V[Visitor]
    HC[healthchecks.io]
    B2[(Backblaze B2<br/>encrypted, off-site)]
  end
  subgraph Tailnet["Tailscale (WireGuard) private network"]
    P[Phone / laptop]
  end
  subgraph Server["Home server (no port forwarding on the router)"]
    F[Tailscale Funnel] --> UP[Upload page<br/>locked-down container]
    C[Caddy on its own tailnet node<br/>*.lab wildcard cert, DNS-01] --> UIs[Grafana · Kuma · Portainer · n8n<br/>Paperless · Homepage · Cockpit …]
    MON[Prometheus · Grafana alerts · Kuma] --> TG[Telegram]
    BK[Nightly backup 03:30] --> D2[(1 TB backup disk)]
  end
  V -- HTTPS --> F
  P -- HTTPS --> C
  BK -- restic --> B2
  Server -- heartbeat every 5 min --> HC
  HC -- silent for 15 min --> TG
```

- **Nothing is port-forwarded.** All remote access goes through Tailscale. Only two small, authenticated apps are
  deliberately public, through Tailscale Funnel.
- **Every web UI has a name and a valid certificate** (`https://grafana.lab.example.com`), but the names only resolve
  to a tailnet IP, so they open only from my own devices. See [`stacks/caddy`](stacks/caddy).
- **Firewall (ufw): default deny inbound.** Rules are as narrow as possible (interface + source subnet + port).
  Docker bridges that need to reach the host have **fixed names and subnets** so the rules stay valid.

## Monitoring and alerting: four layers

| Question | Tool | Alert |
|---|---|---|
| Is each service answering? | Uptime Kuma (18 monitors, HTTP/keyword/push) | Telegram |
| Is the machine healthy? | Prometheus + Grafana, [6 alert rules as code](stacks/monitoring/grafana/provisioning/alerting/rules.yml) (disk, RAM, CPU temp, NVMe temp, scrape targets, CPU stuck high) | Telegram |
| Did a scheduled job fail? | systemd `OnFailure=` → [`notify-failure@`](scripts/alerting) | Telegram |
| Is the whole server gone? | [heartbeat](scripts/heartbeat) every 5 min → healthchecks.io (a "dead man's switch" outside the house) | Telegram |
| Is there a new image version? | What's Up Docker, once a day, **never auto-updates** | Telegram |

Each layer exists because the previous one missed something real (see [lessons learned](docs/lessons-learned.md)).

## Backups: 3-2-1, and actually restored

```mermaid
flowchart LR
  T[systemd timer 03:30] --> L[backup-local.sh<br/>volumes · pg_dump · n8n JSON · SQLite API · configs]
  L --> B[backup-b2.sh<br/>restic → B2, encrypted]
  L --> D[backup-disk.sh<br/>restic → 1 TB disk, --network none]
  L -.->|Syncthing send-only| LP[Laptop copy]
  B --> K[Kuma push] 
  L & B & D -->|any failure| N[Telegram]
```

- **Local** nightly copy (7 kept) + **laptop** copy (Syncthing) + **off-site** encrypted copy (restic → Backblaze B2,
  7 daily / 4 weekly / 2 monthly) + **second disk** (restic, 7 / 5 / 12, also takes the big archives that don't fit the free cloud tier).
- **One failure does not cancel the night.** Every step runs even if another one failed; the job still ends with an error, so the
  message goes out *and* the copies leave the house.
- Live services are not stopped: databases are dumped (`pg_dump`, SQLite backup API), volumes are read through a
  throw-away read-only container.
- **Restore is tested, not assumed:** a full disaster-recovery drill rebuilt the server from backups into an empty VM
  (≈3 h 15 min, 12 gaps found and fixed in the runbook). Later, a full restore from B2 was compared file by file with
  the source: identical; every archive opened, the database dump listed all tables.
- **Every archive is opened after it is written,** and the SQLite files copied from running apps get an integrity check.
- Sundays restic also downloads and verifies 5% of the data.

## Small systems with a story

- [From an iPhone to the editing computer](docs/iphone-video-drop.md): why the phone silently converts videos, and a public page built to be attacked
- [Even the television is maintained](docs/television.md): a slow Android TV, a diagnosis and three small scripts
- [Virtual machines](docs/virtual-machines.md): a place to break things, and three breakdowns worth remembering

## How things are run

- **Everything is a Compose file in Git**, every image is **pinned** (no `latest`), secrets live in `.env` files (mode 600,
  never committed; `.env.example` shows the shape).
- **Maintenance with a way back:** [`server-care`](scripts/maintenance/server-care.sh) reports, and changes nothing without a typed "yes".
  See [below](#maintenance-that-cannot-surprise-me). Security updates are automatic (Ubuntu does that itself).
- **A service counts as installed when four things are done:** Compose file with a pinned version, a name with HTTPS, a monitor in Uptime Kuma,
  and a line in the backup script followed by a restore test.
- **Risky changes are tried in a [throw-away virtual machine](docs/virtual-machines.md)** first (KVM, libvirt).
- **Container hardening where it matters:** the internet-facing [upload page](stacks/upload-page) runs read-only,
  with all capabilities dropped, `no-new-privileges`, memory/PID limits and a single writable folder. Its code and its tests are here too.
- **Log size limits** for every container (`daemon.json`: 20 MB × 3), so logs can't fill the disk.
- **Maintenance mode:** monthly update check, a mini disaster drill every 3 months.

## Maintenance that cannot surprise me

Many things run on this machine day and night, so an update script that "just updates" would be a risk. [`server-care.sh`](scripts/maintenance/server-care.sh)
works the other way round:

```mermaid
flowchart LR
  P[Plan<br/>what, and what I will notice] --> Y{"I type<br/>yes"}
  Y --> W[Wait<br/>backup, jobs, containers]
  W --> R[Restore point<br/>old packages + /etc]
  R --> U[Update<br/>as a systemd unit]
  U --> C{Everything that<br/>ran before runs?}
  C -->|yes| OK[Done]
  C -->|no| N[Telegram<br/>+ rollback command]
```

- **The default is a report:** what is waiting for me comes last, in one list. A weekly timer sends one sentence, only if there is something to do.
- **A lost connection cannot cut it in half.** Updating Docker or the VPN closes my own terminal; the work belongs to systemd, not to the terminal.
- **Rollback on ext4, without snapshots:** the old version of every package is saved first. When the mirror no longer has it, it comes from
  snapshot.ubuntu.com, as the archive was on the day the package was installed.
- **One container stack at a time:** its data is copied, the new version is watched, and if it does not start properly the old version *and the old data* return.
- **Tested where it may break:** [a script](scripts/maintenance/test/vm.sh) creates an empty Ubuntu virtual machine and runs the
  [scenarios](scripts/maintenance/test/scenarios.sh): a real Docker update and its rollback, a container version that destroys its data, a service that does not come back.

## Repository layout

```
stacks/            one folder per Compose stack (+ .env.example)
  caddy/           reverse proxy + Tailscale sidecar + wildcard certificate
  monitoring/      Prometheus, Grafana (alert rules + Telegram contact point as code), node-exporter, cAdvisor
  uptime-kuma/ dozzle/ wud/ portainer/ homepage/ n8n/ paperless/ upload-page/
scripts/
  backup/          backup-all → local → B2 + disk (restic in pinned Docker images)
  alerting/        notify-failure@.service: any failed systemd job → Telegram
  heartbeat/       external dead man's switch
  maintenance/     server-care: report, update, rollback, container upgrades (+ tests in a virtual machine)
firewall/          ufw: default deny, narrow allows
extras/            small things (e.g. pre-compiling apps on a slow Android TV over adb)
systemd/           timers and services that tie it together
docs/              lessons learned (incident write-ups), virtual machines, iPhone video drop, television
```

Addresses, IPs and names are placeholders (`lab.example.com`, `100.64.0.10`). The real configs live in a private repository: these are generalised
copies. Compose files, the Caddyfile and the Prometheus configuration pass their own validators and the shell scripts pass ShellCheck. `server-care`
and the upload page were tested in this exact form; the backup scripts were not. Read them before you use them.

## Lessons learned (short)

1. The firewall looked "active" but wasn't filtering → *verify, don't assume.*
2. The monitoring tool went silent together with the server for 22 h → *watch from outside.*
3. A nightly job failed silently for two weeks → *alert on failure, not only on "down".*
4. An OS upgrade disabled the package sources → updates "ran" but nothing came in.
5. A CPU frequency limit crashed its own daemon 17,000+ times → *test a fix under the condition that breaks it.*
6. The reverse proxy and Funnel both wanted port 443 → *sidecar container with its own network identity.*
7. One small error could have cancelled the whole backup → *independent steps must fail independently.*

Full write-ups: [docs/lessons-learned.md](docs/lessons-learned.md).

## En français

Un vieux portable Dell, allumé jour et nuit, qui héberge tout ce que je construis. Chaque interface a un nom et un certificat HTTPS, mais ne
s'ouvre que depuis mon réseau privé (Tailscale) ; aucun port n'est ouvert sur la box. Quatre niveaux de surveillance m'écrivent sur Telegram,
dont un depuis l'extérieur de la maison. Trois copies de sauvegarde chaque nuit, et une vraie restauration : le 6 décembre 2026, tout le serveur a été
reconstruit sur une machine vide en 3 h 15, avec douze manques trouvés et corrigés. La maintenance suit la même idée : un script montre son plan, attend
mon « oui », garde les anciennes versions, puis vérifie que tout ce qui tournait avant tourne encore.

## License
MIT. Use any of it for your own homelab.
