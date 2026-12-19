# Image tags

Checked on 19 Dec 2026. Media services use floating `:latest` so `sudo ./update.sh` can compare registry digests and pull new releases. Recyclarr is the exception: major tag `:9` so v9 bugfixes land without a surprise v10 config-schema break.

`update.sh` records the **outgoing** running-container digest (and OCI version label) in `/var/log/media-stack/image-digest-history.log` **before** each pull. It never runs `docker image prune` / `docker system prune`.

| Service | Image | Tag | Notes |
|---|---|---|---|
| Plex | `lscr.io/linuxserver/plex` | `latest` | LinuxServer documented registry. https://docs.linuxserver.io/images/docker-plex/ |
| SABnzbd | `lscr.io/linuxserver/sabnzbd` | `latest` | Do not follow `unstable` (RCs). https://hub.docker.com/r/linuxserver/sabnzbd/tags |
| Prowlarr | `lscr.io/linuxserver/prowlarr` | `latest` | Stay on the stable `latest` channel, not develop/nightly tags. |
| Sonarr | `lscr.io/linuxserver/sonarr` | `latest` | `5.0.0-develop` is not stable. |
| Radarr | `lscr.io/linuxserver/radarr` | `latest` | |
| Bazarr | `lscr.io/linuxserver/bazarr` | `latest` | Development tags (e.g. `1.6.3-development`) are not used. |
| FileFlows | `revenz/fileflows` | `latest` | Official image https://hub.docker.com/r/revenz/fileflows |
| Recyclarr | `ghcr.io/recyclarr/recyclarr` | `9` | Major pin. v9 is a breaking server-mode release; upgrade notes: https://recyclarr.dev/guide/upgrade-guide/v9.0/ . Do not float to `:latest` (that would take v10 unattended). |
| Seerr | `ghcr.io/seerr-team/seerr` | `latest` | Official GHCR image per https://docs.seerr.dev/getting-started/docker/ |
| cloudflared (optional `tunnel` profile) | `cloudflare/cloudflared` | `latest` | Official image https://hub.docker.com/r/cloudflare/cloudflared . Not started unless `--profile tunnel`. `update.sh` only includes it when the container is already running or you name `cloudflared` on the command line. |
| GPU test (setup only) | `nvidia/cuda` | `12.8.1-base-ubuntu24.04` | Used by `setup.sh` nvidia phase for `nvidia-smi` inside a container. Not part of the compose stack. |

LinuxServer images are pulled from `lscr.io` (their documented registry). `lscr.io` redirects to `ghcr.io`; `update.sh` follows that redirect and completes GHCR Bearer auth so digest checks work.
