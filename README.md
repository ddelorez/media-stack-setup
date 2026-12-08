# Usenet media stack (plain Docker Compose)

LAN-only Usenet stack for a fresh Ubuntu 26.04 server (HP Omen, GTX 1660 Ti, Synology DS1813+ for bulk storage). No torrents, no VPN, no reverse proxy, no public exposure.

Apps in one `compose.yaml`: **Plex**, **SABnzbd**, **Prowlarr**, **Sonarr**, **Radarr**, **Bazarr**, **FileFlows**, **Recyclarr**, **Seerr**.

Seerr is the current merged successor to Jellyseerr/Overseerr (official image `ghcr.io/seerr-team/seerr`). Image pins and where they came from: [`docs/images.md`](docs/images.md).

## Hardware layout

| Tier | Disks | Mount | Role |
|---|---|---|---|
| Root | 512 GB NVMe | `/` | OS, Docker, `./config` |
| Scratch 1 | 500 GB SATA SSD | `/mnt/scratch-incomplete` | SABnzbd incomplete |
| Scratch 2 | 500 GB SATA SSD | `/mnt/scratch-temp` | FileFlows `/temp`, Plex `/transcode` |
| Library | Synology NFS (`vers=4.0`) | `/mnt/media` | movies, tv, usenet/complete |

Scratch mounts are **not** `nofail`. Docker is given a systemd drop-in so it does not start if those mounts are missing. Compose uses `bind.create_host_path: false` so an unmounted path cannot silently become a directory on the NVMe. Healthchecks also look for a sentinel file written only after a real mount.

## Folder tree (lowercase, one library root)

Containers that import (SABnzbd, Sonarr, Radarr, Bazarr) get **one** bind: `/mnt/media` → `/data`. Complete downloads and libraries are therefore the same filesystem view, so imports can hardlink. Two binds of the same NFS export still look like two devices (`EXDEV`) and *arr copies instead.

```text
/mnt/media                    NFS  (Synology)
  movies/
  tv/
  usenet/complete/            SABnzbd complete
  usenet/watch/
  .recycle/

/mnt/scratch-incomplete       SATA SSD 1
  (SABnzbd /incomplete)

/mnt/scratch-temp             SATA SSD 2
  plex-transcode/             Plex /transcode
  fileflows/                  FileFlows /temp

./config/<app>/               NVMe, app settings
```

Inside Sonarr/Radarr/SABnzbd:

- complete = `/data/usenet/complete`
- TV root = `/data/tv`
- movie root = `/data/movies`

## Ownership

One `PUID`/`PGID` for every linuxserver-style container, Recyclarr, Seerr, and the files on the share.

Synology treats UIDs **0–1023 as system accounts** (custom permissions ignored). Do not use `1000:1000` against this NAS. Defaults are `1026:65536` (typical extra DSM user + first local group). **Confirm with `id media` on the NAS** and put the real numbers in `.env`. Checklist: [`docs/synology-setup.md`](docs/synology-setup.md).

## Quick start

On the Synology, finish [`docs/synology-setup.md`](docs/synology-setup.md) first (share, NFS v4 + domain, AUTH_SYS / no mapping, user IDs, LACP).

On the Omen:

```bash
sudo apt-get update
sudo apt-get install -y git ca-certificates
git clone <this-repo> /opt/media-stack
cd /opt/media-stack
sudo ./setup.sh
```

The script is interactive. Each phase prints a pass/fail check, then offers the next. Run one phase:

```bash
sudo ./setup.sh --phase preflight
sudo ./setup.sh --phase nvidia    # reboot if it tells you to, then run again
sudo ./setup.sh --phase docker
sudo ./setup.sh --phase scratch   # type ERASE-SCRATCH-DISKS before mkfs
sudo ./setup.sh --phase nfs       # NAS IP has no default
sudo ./setup.sh --phase folders
sudo ./setup.sh --phase secrets   # hidden prompts (read -s); .env mode 600
sudo ./setup.sh --phase containers
sudo ./setup.sh --phase summary
```

Dry run (no changes):

```bash
sudo ./setup.sh --dry-run
```

Logs: `logs/setup.log` (secret values are stripped). `.env` is gitignored.

Plex claim tokens expire in about four minutes. Either paste one in the secrets phase immediately before containers, or leave it blank, get a token from https://plex.tv/claim, put `PLEX_CLAIM` in `.env`, and run `docker compose up -d --force-recreate plex`.

## Ports (LAN)

| App | URL |
|---|---|
| Plex | `http://<host>:32400/web` (host network) |
| SABnzbd | `http://<host>:8080` |
| Prowlarr | `http://<host>:9696` |
| Sonarr | `http://<host>:8989` |
| Radarr | `http://<host>:7878` |
| Bazarr | `http://<host>:6767` |
| FileFlows | `http://<host>:19200` |
| Seerr | `http://<host>:5055` |

Set `LAN_BIND` in `.env` if you need to restrict the bind address. Nothing here is intended to face the internet.

Plex and FileFlows get the GPU (`gpus: all` plus a compose device reservation). Plex Pass is required for hardware transcode.

## What the containers phase wires automatically

- SABnzbd complete/incomplete paths; Usenet server if you entered it
- Sonarr/Radarr root folders and SABnzbd as download client
- Prowlarr applications → Sonarr and Radarr (full sync). **Indexers are manual** (your API keys)
- Bazarr → Sonarr and Radarr
- Recyclarr `secrets.yml` from the *arr API keys (HD Bluray+WEB / WEB-1080p templates)
- Seerr → Sonarr/Radarr **if** Seerr already has an API key (usually after the wizard)

## Manual leftover

- Plex claim, libraries, transcode dir `/transcode`, NVENC checkbox
- Prowlarr indexers
- Seerr wizard (admin user + Plex sign-in)
- FileFlows libraries/flows (and a FileFlows license if you want logins/API)
- Bazarr languages/providers

## Recovering from a failed phase

Phases are idempotent. Re-run the failed name:

```bash
sudo ./setup.sh --phase <name>
```

| Symptom | What to do |
|---|---|
| NVIDIA phase asks for reboot | Reboot, then `--phase nvidia` again (needs a working `nvidia-smi`, then a GPU test container) |
| Scratch format aborted | Safe. Nothing is wiped until you type `ERASE-SCRATCH-DISKS` |
| Boot disk filling | Scratch vanished. Check `findmnt /mnt/scratch-*`, `lsblk`, and that fstab has **no** `nofail` on those lines. Docker should refuse to start without the mounts |
| NFS permission denied / nobody:nogroup | NFSv4 domain mismatch or UID not in DSM 1024–20000. Match `idmapd` Domain to DSM Advanced Settings; match `PUID`/`PGID` to `id media` on the NAS |
| *arr copies instead of hardlinking | Complete dir and library are not the same mount. Keep a **single** `/data` bind. Confirm `ln` works on `/mnt/media` (`--phase nfs` tests this) |
| Container unhealthy | `docker logs <name>`; confirm sentinels `.media-stack-disk` exist on scratch |
| Plex unclaimed | New `PLEX_CLAIM`, recreate plex only |
| Recyclarr will not start | `RECYCLARR_API_KEY` must be ≥ 32 characters (v9 server). Check `docker logs recyclarr` |
| Wrong include templates on Recyclarr v9 | `docker exec recyclarr recyclarr config list templates` then `config create` |

Tear down containers without touching disks:

```bash
cd /opt/media-stack
docker compose down
```

Configs live in `./config/` on the NVMe. Media on the NAS is untouched.

## Docs

- [`docs/synology-setup.md`](docs/synology-setup.md) — DSM 7.1 NFS, user IDs, LACP (with KB URLs)
- [`docs/network.md`](docs/network.md) — 5G NIC and 2x1G bond limits
- [`docs/images.md`](docs/images.md) — image tag provenance
