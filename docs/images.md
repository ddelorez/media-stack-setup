# Pinned image tags

Checked on 8 Dec 2026. Tags are version pins, not `:latest`. Re-check before upgrading.

| Service | Image | Tag | Source |
|---|---|---|---|
| Plex | `lscr.io/linuxserver/plex` | `1.43.6` | Docker Hub `linuxserver/plex` tags; same digest family as `latest` and `version-1.43.6.11212-fa660d0cd` on 7 Dec 2026. Docs: https://docs.linuxserver.io/images/docker-plex/ |
| SABnzbd | `lscr.io/linuxserver/sabnzbd` | `5.1.3` | Docker Hub; `latest` pointed at 5.1.3 on 4 Dec 2026. Do not use `unstable` (5.2.0 RC). https://hub.docker.com/r/linuxserver/sabnzbd/tags |
| Prowlarr | `lscr.io/linuxserver/prowlarr` | `3.1.0` | Docker Hub stable tag `3.1.0` / `version-3.1.0.5799` on 3 Dec 2026. `3.2.0-*` is develop/nightly. |
| Sonarr | `lscr.io/linuxserver/sonarr` | `4.0.20` | Docker Hub; `latest` = `4.0.20` / `version-4.0.20.3014` on 5 Dec 2026. `5.0.0-develop` is not stable. |
| Radarr | `lscr.io/linuxserver/radarr` | `7.0.3` | Docker Hub; `latest` = `7.0.3` / `version-7.0.3.10918` on 6 Dec 2026. |
| Bazarr | `lscr.io/linuxserver/bazarr` | `1.6.2` | Docker Hub; `latest` = `1.6.2` / `version-v1.6.2` on 2 Dec 2026. `1.6.3-development` is beta. |
| FileFlows | `revenz/fileflows` | `26.10` | Official image https://hub.docker.com/r/revenz/fileflows . On 8 Dec 2026 the `stable` tag and `26.10` shared amd64 digest `11784b7a1e98`. FileFlows documents Stable as the monthly tested release (versions ending `.9`, e.g. 26.10.9): https://fileflows.com/docs/webconsole/config/settings/updates . `26.11` is the newer Latest channel, not used here. |
| Recyclarr | `ghcr.io/recyclarr/recyclarr` | `9.0.0` | https://github.com/recyclarr/recyclarr/releases/tag/v9.0.0 (27 Nov 2026) and Docker Hub `recyclarr/recyclarr:9.0.0`. v9 is a breaking server-mode release; upgrade notes: https://recyclarr.dev/guide/upgrade-guide/v9.0/ |
| Seerr | `ghcr.io/seerr-team/seerr` | `v3.5.2` | Official GHCR image per https://docs.seerr.dev/getting-started/docker/ . Latest GitHub release 12 Nov 2026: https://github.com/seerr-team/seerr/releases . Docker Hub mirror `seerr/seerr:v3.5.2`. |
| cloudflared (optional `tunnel` profile) | `cloudflare/cloudflared` | `2026.12.2` | Official image https://hub.docker.com/r/cloudflare/cloudflared . GitHub release 17 Dec 2026: https://github.com/cloudflare/cloudflared/releases/tag/2026.12.2 . Same digest family as `latest` on that date. Not started unless `--profile tunnel`. |
| GPU test (setup only) | `nvidia/cuda` | `12.8.1-base-ubuntu24.04` | Docker Hub; used by `setup.sh` nvidia phase for `nvidia-smi` inside a container. Not part of the compose stack. |

LinuxServer images are pulled from `lscr.io` (their documented registry), which serves the same tags as Docker Hub `linuxserver/*`.
