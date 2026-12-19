# Usenet media stack (plain Docker Compose)

Usenet stack for a fresh Ubuntu 26.04 server (HP Omen, GTX 1660 Ti, Synology DS1813+ for bulk storage). *arrs stay on the LAN; Plex Remote Access is a **manual** router forward (see below). No torrents, no VPN, no reverse proxy.

Apps in one `compose.yaml`: **Plex**, **SABnzbd**, **Prowlarr**, **Sonarr**, **Radarr**, **Bazarr**, **FileFlows**, **Recyclarr**, **Seerr**.

Seerr is the current merged successor to Jellyseerr/Overseerr (official image `ghcr.io/seerr-team/seerr`). Most apps track `:latest`; Recyclarr stays on major tag `:9`. Tag policy and provenance: [`docs/images.md`](docs/images.md). After the stack is up, use `sudo ./update.sh` to check registry digests and pull new images (see **Updating containers** below).

## Hardware layout

| Tier | Disks | Mount | Role |
|---|---|---|---|
| Root | 512 GB NVMe | `/` | OS, Docker, `./config` |
| Scratch 1 | 500 GB SATA SSD | `/mnt/scratch-incomplete` | SABnzbd incomplete |
| Scratch 2 | 500 GB SATA SSD | `/mnt/scratch-temp` | FileFlows `/temp`, Plex `/transcode` |
| Library | Synology NFS (`vers=4.0`) | `/mnt/media` | movies, tv, usenet/complete |

Scratch mounts are **not** `nofail`. Docker is given a systemd drop-in (`RequiresMountsFor=` on `/mnt/scratch-incomplete`, `/mnt/scratch-temp`, and `/mnt/media`) so it does not start if those mounts are missing. Do not list hand-written `.mount` unit names: systemd encodes `/` as `-`, so `mnt-scratch-incomplete.mount` would mean `/mnt/scratch/incomplete` and `docker.service` would fail to start. Compose uses `bind.create_host_path: false` so an unmounted path cannot silently become a directory on the NVMe. Healthchecks also look for a sentinel file written only after a real mount. `sudo ./setup.sh --phase containers` re-installs that drop-in and starts Docker if it is down.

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

Synology treats UIDs **0–1023 as system accounts** (custom permissions ignored). Do not use `1000:1000` against this NAS. Defaults are `1026:65536` (typical extra DSM user + first local group). On the NAS run `id <media user>` and enter those UID/GID values when `setup.sh --phase folders` prompts; it writes `.env` for you. Checklist: [`docs/synology-setup.md`](docs/synology-setup.md).

## Quick start

**Step 0.** Fresh Ubuntu Server **26.04** on the Omen (NVMe only; leave the SATA SSDs blank unless you already formatted them): [`docs/ubuntu-install.md`](docs/ubuntu-install.md). That covers ISO checksum, HP BIOS/UEFI and Secure Boot vs NVIDIA, installer choices, first-boot `apt`/SSH, and the 5G USB-C NIC. `setup.sh` does not do those steps. If Docker Engine is already installed, the user is already in the `docker` group, or the SATA SSDs already have a filesystem, the matching phases detect that and reuse it instead of wiping or reinstalling.

On the Synology, finish [`docs/synology-setup.md`](docs/synology-setup.md) (share, NFS v4 + domain, AUTH_SYS / no mapping, user IDs, LACP).

Then on the Omen:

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
sudo ./setup.sh --phase nvidia    # if it asks you to reboot, that is normal — then run this same line again
sudo ./setup.sh --phase docker    # skips reinstall if Engine + Compose already work
sudo ./setup.sh --phase scratch   # reuse existing FS, or type ERASE-SCRATCH-DISKS to mkfs
sudo ./setup.sh --phase nfs       # NAS IP has no default
sudo ./setup.sh --phase folders   # enter PUID/PGID from NAS `id <user>`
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
| SABnzbd | `http://<host>:8085` (override with `SAB_PORT`; container-internal remains `8080`) |
| Prowlarr | `http://<host>:9696` |
| Sonarr | `http://<host>:8989` |
| Radarr | `http://<host>:7878` |
| Bazarr | `http://<host>:6767` |
| FileFlows | `http://<host>:19200` |
| Seerr | `http://<host>:5055` |

Published ports stay on `0.0.0.0` so the *arrs, SABnzbd, FileFlows, and Seerr are reachable on the LAN. Plex uses host networking (`32400`). Firewalling is handled **upstream (Ubiquiti)**; this stack does not install or change ufw. If ufw is already active, preflight warns and leaves it alone.

Plex and FileFlows get the GPU (`gpus: all` plus a compose device reservation). Plex Pass is required for hardware transcode.

## 4K library (default Recyclarr profiles)

Default Recyclarr config is TRaSH **4K encodes**, not remux:

- Movies: [UHD Bluray + WEB](https://trash-guides.info/Radarr/radarr-setup-quality-profiles/#uhd-bluray-web) — TRaSH describes this as high-quality UHD **encodes** (Bluray-2160p), typically **20–60 GB** per movie. Remux is a different profile (`Remux + WEB 2160p`); this stack does not enable it.
- TV: WEB-2160p (WEB-DL / WEBRip 2160p only).

1080p TRaSH profiles (HD Bluray + WEB / WEB-1080p) are synced on the same instances so you can pick them per title. To drop 4K entirely, copy `templates/recyclarr/recyclarr-hd-only.yml` over `config/recyclarr/recyclarr.yml` and restart Recyclarr.

**Storage.** 4K encodes are several times a 1080p WEB file. Plan NAS space around tens of GB per movie, not a few GB. The DS1813+ 2x1G bond still caps **one** NFS copy at about 1 Gbps.

**Direct Play first.** Point 4K/HDR clients at a player and display that can Direct Play HEVC + HDR (or Dolby Vision with HDR10 fallback). That avoids a transcode.

**If Plex must transcode 4K/HDR** (phone, browser, SDR TV):

- Hardware transcode on Linux uses **NVDEC** (decode) and **NVENC** (encode) when “Use hardware acceleration when available” is on. Plex documents NVIDIA on Linux from driver **450.66+** (PMS 1.20.2+) and notes GeForce cards can cap concurrent NVENC sessions. Source: [Using Hardware-Accelerated Streaming](https://support.plex.tv/articles/115002178853-using-hardware-accelerated-streaming/) (last modified 27 Oct 2026).
- **HDR → SDR tone mapping** on Linux + NVIDIA is a Plex Pass feature. Plex requires PMS **v1.29.2+** and NVIDIA driver **470.141.03+**. It covers HDR10 and HDR10-compatible formats (including HDR10+ and DoVi with fallback). Source: [HDR to SDR Tone Mapping](https://support.plex.tv/articles/hdr-to-sdr-tone-mapping/) (last modified 22 Aug 2024).
- A GTX **1660 Ti** (Turing) meets those driver/GPU bars for NVDEC/NVENC and for Plex’s documented Linux NVIDIA tone mapping. Prefer Direct Play anyway: 4K HDR transcodes are still heavy, burn-in subtitles add CPU, and GeForce session limits apply.

## Plex Remote Access (manual)

This is not automated. Dave’s pattern is a **manual port forward on the upstream router** plus Plex Remote Access with a **manually specified public port**. Plex’s own write-up:

- Overview: [Remote Streaming (Setting Up Remote Access)](https://support.plex.tv/articles/200289506-remote-access/)
- Manual forward and Plex UI: [Troubleshooting Remote Access](https://support.plex.tv/articles/200931138-troubleshooting-remote-access/)

On the router (Ubiquiti), give the Omen a **DHCP reservation or static LAN IP**, then forward an external TCP port of your choice to **that LAN IP, internal port 32400**. Plex: the LAN/internal port must always be 32400; the WAN/external port can be 32400 or another available port (they often suggest 20000–50000).

Then in Plex Web App ([Troubleshooting Remote Access](https://support.plex.tv/articles/200931138-troubleshooting-remote-access/)):

1. Sign in on the server under **Settings > Server > General**.
2. Go to **Settings > Server > Remote Access**.
3. If needed, use the **Show Advanced** button.
4. Enable the **Manually specify public port** checkbox.
5. Enter the WAN/external port from the router forward.
6. Use the **Retry** or **Apply** button.

Plex: if you forward a port in the router, you **must** enable **Manually specify public port**, or the server keeps trying automatic mapping and will almost certainly fail. If Remote Access is disabled, [the Remote Access article](https://support.plex.tv/articles/200289506-remote-access/) says to use the **Enable Remote Access** button first, then the manual public port if you already forwarded.

Remote *playback* (not just browsing) still needs Plex Pass or Remote Watch Pass as Plex documents on that same page.

## Optional: Remote access via Cloudflare Tunnel (`cloudflared`)

This is **opt-in**. A normal `docker compose up -d` and `setup.sh --phase containers` do **not** start `cloudflared`. Use it if you want a public hostname (typically Seerr) without opening extra inbound ports.

1. In [Cloudflare Zero Trust](https://one.dash.cloudflare.com/) create a **Cloudflared** tunnel (Networks → Tunnels). Choose Docker as the connector and copy the token from the install command (`--token …`).
2. Put that token in `.env` as `CLOUDFLARE_TUNNEL_TOKEN=…` (mode 600). The token is only required when you enable the `tunnel` profile.
3. Start the connector:

```bash
sudo docker compose --profile tunnel up -d cloudflared
```

4. In the tunnel’s public hostname, point the origin at a **container name on the Docker network**, for example `http://seerr:5055`. Put Cloudflare Access in front of any `*arr` or SABnzbd admin UI you expose.

**Do not** send Plex video streaming through this tunnel. Keep Plex on its direct forwarded port (see above). Cloudflare’s proxy is the wrong path for large media streams, and Plex Remote Access already has its own port-forward setup.

## What the containers phase wires automatically

- SABnzbd complete/incomplete paths; Usenet server if you entered it
- Sonarr/Radarr root folders and SABnzbd as download client
- Prowlarr applications → Sonarr and Radarr (full sync). **Indexers are manual** (your API keys)
- Bazarr → Sonarr and Radarr
- Recyclarr `secrets.yml` from the *arr API keys (UHD Bluray+WEB / WEB-2160p, plus HD profiles)
- Seerr → Sonarr/Radarr **if** Seerr already has an API key (usually after the wizard)

## Manual leftover

- Plex claim, libraries, transcode dir `/transcode`, NVENC checkbox, Remote Access (see above)
- Prowlarr indexers
- Seerr wizard (admin user + Plex sign-in)
- FileFlows libraries/flows (and a FileFlows license if you want logins/API)
- Bazarr languages/providers

## Updating containers

Images are not version-pinned (except Recyclarr `:9`). On the Omen, from this repo:

```bash
sudo ./update.sh --check              # report only; never pulls
sudo ./update.sh                      # check, then ask before pull + up -d
sudo ./update.sh -y                   # check, then pull + recreate without asking
sudo ./update.sh -y sonarr radarr     # only those two services
```

What it does, in order:

1. **Check.** Compare each service’s local image digest to the registry’s current digest for the compose tag (`:latest`, or `:9` for Recyclarr). Also flags a running container that is still on an older image than the local tag. Prints a table: `current`, `UPDATE AVAILABLE`, or `REGISTRY-UNREACHABLE`.
2. **Update** (unless `--check`, or you answer `n` at the prompt). For each outdated service it appends a rollback line to `/var/log/media-stack/image-digest-history.log`, then `docker compose pull` (up to 3 tries) and `docker compose up -d` for that service. One failure does not skip the rest. **It never prunes images.**
3. **Verify.** Waits a few seconds, then looks at `media-stack` containers for anything not cleanly `Up`, or `unhealthy` / `Restarting`.

`cloudflared` is on the optional `tunnel` profile. A plain `sudo ./update.sh` includes it only if that container is already running. Name it explicitly (`sudo ./update.sh -y cloudflared`) to update it when it is stopped; that will pass `--profile tunnel` and can start it.

Rollback is manual: read the last line for that service in `/var/log/media-stack/image-digest-history.log` (tab-separated: timestamp, service, image, digest, OCI version). Example:

```bash
sudo docker pull lscr.io/linuxserver/sonarr@sha256:<digest-from-the-log>
sudo docker compose up -d sonarr
```

The first run after switching compose from pinned tags (e.g. `sonarr:4.0.20`) to `:latest` is supposed to show **UPDATE AVAILABLE** for every service that has not pulled `:latest` yet, even though the old pinned image is still running.

## Recovering from a failed phase

Phases are idempotent. Re-run the failed name:

```bash
sudo ./setup.sh --phase <name>
```

| Symptom | What to do |
|---|---|
| NVIDIA phase asks for reboot | Reboot, then `--phase nvidia` again (needs a working `nvidia-smi`, then a GPU test container) |
| Scratch format aborted | Safe. Nothing is wiped until you type `ERASE-SCRATCH-DISKS`. Existing filesystems can be reused (default) |
| Docker already installed / user already in `docker` group | Phase skips reinstall and `usermod` if they already apply. Snap Docker is refused (bind mounts + GPU) |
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

- [`docs/ubuntu-install.md`](docs/ubuntu-install.md) — step 0: Ubuntu 26.04 on the Omen (ISO, BIOS, installer, 5G NIC)
- [`docs/synology-setup.md`](docs/synology-setup.md) — DSM 7.1 NFS, user IDs, LACP (with KB URLs)
- [`docs/network.md`](docs/network.md) — 5G NIC and 2x1G bond limits; Plex Remote Access
- [`docs/images.md`](docs/images.md) — image tag policy (`:latest`, Recyclarr `:9`)
- [`update.sh`](update.sh) — check registry digests and pull new images (never prunes)
