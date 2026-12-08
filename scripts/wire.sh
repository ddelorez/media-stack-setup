# shellcheck shell=bash
# API wiring helpers. Sourced from setup.sh after lib.sh and load_env.

arr_get() {
  local base="$1" key="$2" path="$3"
  curl -fsS -H "X-Api-Key: ${key}" "${base}${path}"
}

arr_post() {
  local base="$1" key="$2" path="$3" body="$4"
  curl -fsS -X POST -H "X-Api-Key: ${key}" -H "Content-Type: application/json" \
    -d "${body}" "${base}${path}"
}

json_has_name() {
  local json="$1" name="$2"
  python3 -c 'import json,sys
name=sys.argv[1]
data=json.loads(sys.argv[2])
items=data if isinstance(data, list) else []
raise SystemExit(0 if any(str(i.get("name",""))==name for i in items) else 1)
' "${name}" "${json}"
}

read_sab_key() {
  local ini="${CONFIG_ROOT}/sabnzbd/sabnzbd.ini"
  if [[ ! -f "${ini}" ]]; then
    return 1
  fi
  awk -F' = ' '/^api_key = /{print $2; exit}' "${ini}"
}

read_bazarr_key() {
  local cfg="${CONFIG_ROOT}/bazarr/config/config.yaml"
  if [[ ! -f "${cfg}" ]]; then
    cfg="${CONFIG_ROOT}/bazarr/config/config.ini"
  fi
  if [[ ! -f "${cfg}" ]]; then
    return 1
  fi
  awk -F"['\"]" '/apikey:/{print $2; exit}' "${cfg}" 2>/dev/null || \
    awk -F' = ' '/^apikey = /{print $2; exit}' "${cfg}"
}

read_seerr_key() {
  local cfg="${CONFIG_ROOT}/seerr/settings.json"
  if [[ ! -f "${cfg}" ]]; then
    return 1
  fi
  python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("main",{}).get("apiKey",""))' "${cfg}" 2>/dev/null
}

wire_sabnzbd() {
  local key host
  key="$(read_sab_key || true)"
  if [[ -z "${key}" ]]; then
    warn "SABnzbd API key not in config yet"
    return 1
  fi
  host="http://127.0.0.1:8080"
  info "Configuring SABnzbd folders and (optional) Usenet server"
  if ((DRY_RUN)); then
    return 0
  fi
  curl -fsS "${host}/api?mode=set_config&section=misc&keyword=complete_dir&value=/data/usenet/complete&apikey=${key}" >/dev/null
  curl -fsS "${host}/api?mode=set_config&section=misc&keyword=download_dir&value=/incomplete&apikey=${key}" >/dev/null
  curl -fsS "${host}/api?mode=set_config&section=misc&keyword=nzb_backup_dir&value=/data/usenet/watch&apikey=${key}" >/dev/null || true
  curl -fsS "${host}/api?mode=set_config&section=misc&keyword=permissions&value=775&apikey=${key}" >/dev/null || true
  if [[ -n "${SAB_SERVER_HOST:-}" ]]; then
    curl -fsS -G "${host}/api" \
      --data-urlencode "mode=set_config" \
      --data-urlencode "section=servers" \
      --data-urlencode "name=${SAB_SERVER_NAME:-news}" \
      --data-urlencode "keyword=host" \
      --data-urlencode "value=${SAB_SERVER_HOST}" \
      --data-urlencode "apikey=${key}" >/dev/null
    curl -fsS -G "${host}/api" \
      --data-urlencode "mode=set_config" \
      --data-urlencode "section=servers" \
      --data-urlencode "name=${SAB_SERVER_NAME:-news}" \
      --data-urlencode "keyword=port" \
      --data-urlencode "value=${SAB_SERVER_PORT:-563}" \
      --data-urlencode "apikey=${key}" >/dev/null
    curl -fsS -G "${host}/api" \
      --data-urlencode "mode=set_config" \
      --data-urlencode "section=servers" \
      --data-urlencode "name=${SAB_SERVER_NAME:-news}" \
      --data-urlencode "keyword=username" \
      --data-urlencode "value=${SAB_SERVER_USERNAME:-}" \
      --data-urlencode "apikey=${key}" >/dev/null
    curl -fsS -G "${host}/api" \
      --data-urlencode "mode=set_config" \
      --data-urlencode "section=servers" \
      --data-urlencode "name=${SAB_SERVER_NAME:-news}" \
      --data-urlencode "keyword=password" \
      --data-urlencode "value=${SAB_SERVER_PASSWORD:-}" \
      --data-urlencode "apikey=${key}" >/dev/null
    curl -fsS -G "${host}/api" \
      --data-urlencode "mode=set_config" \
      --data-urlencode "section=servers" \
      --data-urlencode "name=${SAB_SERVER_NAME:-news}" \
      --data-urlencode "keyword=connections" \
      --data-urlencode "value=${SAB_SERVER_CONNECTIONS:-20}" \
      --data-urlencode "apikey=${key}" >/dev/null
    curl -fsS -G "${host}/api" \
      --data-urlencode "mode=set_config" \
      --data-urlencode "section=servers" \
      --data-urlencode "name=${SAB_SERVER_NAME:-news}" \
      --data-urlencode "keyword=ssl" \
      --data-urlencode "value=${SAB_SERVER_SSL:-1}" \
      --data-urlencode "apikey=${key}" >/dev/null
    curl -fsS -G "${host}/api" \
      --data-urlencode "mode=set_config" \
      --data-urlencode "section=servers" \
      --data-urlencode "name=${SAB_SERVER_NAME:-news}" \
      --data-urlencode "keyword=enable" \
      --data-urlencode "value=1" \
      --data-urlencode "apikey=${key}" >/dev/null
    ok "Usenet server written to SABnzbd (password not logged)"
  else
    warn "No SAB_SERVER_HOST set; add the provider in the SABnzbd UI"
  fi
}

wire_download_client() {
  local app_base="$1" app_key="$2" sab_key="$3"
  local existing body
  existing="$(arr_get "${app_base}" "${app_key}" "/api/v3/downloadclient" || echo '[]')"
  if json_has_name "${existing}" "SABnzbd"; then
    ok "SABnzbd already a download client on ${app_base}"
    return 0
  fi
  body="$(python3 -c 'import json,sys
key=sys.argv[1]
print(json.dumps({
  "enable": True,
  "protocol": "usenet",
  "priority": 1,
  "name": "SABnzbd",
  "implementation": "Sabnzbd",
  "configContract": "SabnzbdSettings",
  "fields": [
    {"name":"host","value":"sabnzbd"},
    {"name":"port","value":8080},
    {"name":"useSsl","value":False},
    {"name":"apiKey","value":key},
    {"name":"category","value":""},
  ]
}))
' "${sab_key}")"
  arr_post "${app_base}" "${app_key}" "/api/v3/downloadclient?forceSave=true" "${body}" >/dev/null
}

wire_root_folder() {
  local app_base="$1" app_key="$2" path="$3"
  local existing
  existing="$(arr_get "${app_base}" "${app_key}" "/api/v3/rootfolder" || echo '[]')"
  if python3 -c 'import json,sys
path=sys.argv[1]
data=json.loads(sys.argv[2])
raise SystemExit(0 if any(i.get("path","").rstrip("/")==path.rstrip("/") for i in data) else 1)
' "${path}" "${existing}"
  then
    ok "Root folder ${path} already on ${app_base}"
    return 0
  fi
  arr_post "${app_base}" "${app_key}" "/api/v3/rootfolder" "{\"path\":\"${path}\"}" >/dev/null
}

wire_prowlarr_app() {
  local prow_key="$1" name="$2" impl="$3" contract="$4" base_url="$5" api_key="$6" cats="$7"
  local existing body
  existing="$(arr_get "http://127.0.0.1:9696" "${prow_key}" "/api/v1/applications" || echo '[]')"
  if json_has_name "${existing}" "${name}"; then
    ok "Prowlarr already has application ${name}"
    return 0
  fi
  body="$(python3 -c 'import json,sys
name,impl,contract,base,key,cats=sys.argv[1:7]
cats_list=[int(x) for x in cats.split(",") if x]
print(json.dumps({
  "syncLevel": "fullSync",
  "name": name,
  "implementation": impl,
  "configContract": contract,
  "fields": [
    {"name":"prowlarrUrl","value":"http://prowlarr:9696"},
    {"name":"baseUrl","value":base},
    {"name":"apiKey","value":key},
    {"name":"syncCategories","value":cats_list},
  ]
}))
' "${name}" "${impl}" "${contract}" "${base_url}" "${api_key}" "${cats}")"
  arr_post "http://127.0.0.1:9696" "${prow_key}" "/api/v1/applications?forceSave=true" "${body}" >/dev/null
}

wire_bazarr() {
  local baz_key="$1" sonarr_key="$2" radarr_key="$3"
  if [[ -z "${baz_key}" ]]; then
    warn "Bazarr API key not found; configure Sonarr/Radarr in the Bazarr UI"
    return 1
  fi
  if ((DRY_RUN)); then
    return 0
  fi
  curl -fsS -X POST "http://127.0.0.1:6767/api/system/settings?apikey=${baz_key}" \
    -H "Content-Type: application/x-www-form-urlencoded" \
    --data-urlencode "settings-general-use_sonarr=true" \
    --data-urlencode "settings-sonarr-ip=sonarr" \
    --data-urlencode "settings-sonarr-port=8989" \
    --data-urlencode "settings-sonarr-base_url=" \
    --data-urlencode "settings-sonarr-ssl=false" \
    --data-urlencode "settings-sonarr-apikey=${sonarr_key}" >/dev/null
  curl -fsS -X POST "http://127.0.0.1:6767/api/system/settings?apikey=${baz_key}" \
    -H "Content-Type: application/x-www-form-urlencoded" \
    --data-urlencode "settings-general-use_radarr=true" \
    --data-urlencode "settings-radarr-ip=radarr" \
    --data-urlencode "settings-radarr-port=7878" \
    --data-urlencode "settings-radarr-base_url=" \
    --data-urlencode "settings-radarr-ssl=false" \
    --data-urlencode "settings-radarr-apikey=${radarr_key}" >/dev/null
}

write_recyclarr_secrets() {
  local sonarr_key="$1" radarr_key="$2"
  local dest="${CONFIG_ROOT}/recyclarr/secrets.yml"
  if ((DRY_RUN)); then
    info "[dry-run] write recyclarr secrets.yml"
    return 0
  fi
  umask 077
  cat >"${dest}" <<EOF
sonarr_api_key: ${sonarr_key}
radarr_api_key: ${radarr_key}
EOF
  chmod 600 "${dest}"
  chown "${PUID}:${PGID}" "${dest}"
}

wire_seerr_arrs() {
  local seerr_key="$1" sonarr_key="$2" radarr_key="$3"
  local profiles folders body
  if [[ -z "${seerr_key}" ]]; then
    warn "Seerr API key not ready (finish the setup wizard, then re-run --phase containers)"
    return 1
  fi
  if ((DRY_RUN)); then
    return 0
  fi
  profiles="$(arr_get "http://127.0.0.1:8989" "${sonarr_key}" "/api/v3/qualityprofile")"
  folders="$(arr_get "http://127.0.0.1:8989" "${sonarr_key}" "/api/v3/rootfolder")"
  body="$(python3 -c 'import json,sys
key=sys.argv[1]
profiles=json.loads(sys.argv[2])
folders=json.loads(sys.argv[3])
if not profiles or not folders:
    raise SystemExit("missing sonarr profiles or folders")
p=next((x for x in profiles if "1080" in str(x.get("name",""))), profiles[0])
print(json.dumps({
  "name": "Sonarr",
  "hostname": "sonarr",
  "port": 8989,
  "apiKey": key,
  "useSsl": False,
  "baseUrl": "",
  "activeProfileId": p["id"],
  "activeProfileName": p["name"],
  "activeDirectory": folders[0]["path"],
  "is4k": False,
  "enableSeasonFolders": True,
  "isDefault": True,
  "syncEnabled": True,
  "preventSearch": False
}))
' "${sonarr_key}" "${profiles}" "${folders}")" || { warn "Could not build Seerr Sonarr payload"; return 1; }
  curl -fsS -X POST "http://127.0.0.1:5055/api/v1/settings/sonarr" \
    -H "X-Api-Key: ${seerr_key}" -H "Content-Type: application/json" \
    -d "${body}" >/dev/null || warn "Seerr Sonarr POST failed (wizard may still be required)"

  profiles="$(arr_get "http://127.0.0.1:7878" "${radarr_key}" "/api/v3/qualityprofile")"
  folders="$(arr_get "http://127.0.0.1:7878" "${radarr_key}" "/api/v3/rootfolder")"
  body="$(python3 -c 'import json,sys
key=sys.argv[1]
profiles=json.loads(sys.argv[2])
folders=json.loads(sys.argv[3])
if not profiles or not folders:
    raise SystemExit("missing radarr profiles or folders")
p=next((x for x in profiles if "1080" in str(x.get("name","")) or "HD" in str(x.get("name",""))), profiles[0])
print(json.dumps({
  "name": "Radarr",
  "hostname": "radarr",
  "port": 7878,
  "apiKey": key,
  "useSsl": False,
  "baseUrl": "",
  "activeProfileId": p["id"],
  "activeProfileName": p["name"],
  "activeDirectory": folders[0]["path"],
  "is4k": False,
  "minimumAvailability": "Released",
  "isDefault": True,
  "syncEnabled": True,
  "preventSearch": False
}))
' "${radarr_key}" "${profiles}" "${folders}")" || { warn "Could not build Seerr Radarr payload"; return 1; }
  curl -fsS -X POST "http://127.0.0.1:5055/api/v1/settings/radarr" \
    -H "X-Api-Key: ${seerr_key}" -H "Content-Type: application/json" \
    -d "${body}" >/dev/null || warn "Seerr Radarr POST failed (wizard may still be required)"
}

print_manual_steps() {
  local ip
  ip="$(host_ip)"
  cat <<EOF

${C_BOLD}Manual steps remaining${C_RESET}
  Plex
    - Open http://${ip}:32400/web and finish the claim (token expires in ~4 minutes).
    - Add libraries: Movies -> /data/movies , TV -> /data/tv
    - Settings -> Transcoder: set transcode directory to /transcode
    - Enable hardware acceleration (NVIDIA NVENC). Plex Pass is required.
    - Remote Access is not automated: Ubiquiti port-forward to 32400, then
      Settings > Server > Remote Access → Manually specify public port
      (see README / docs/network.md).

  Prowlarr
    - Add Usenet indexers (API keys are yours; not stored in this repo).
    - Sync Apps after adding indexers.

  Seerr
    - Open http://${ip}:5055 and complete the wizard (admin user + Plex sign-in).
    - If Sonarr/Radarr were not accepted before the wizard, re-run:
        sudo ./setup.sh --phase containers

  FileFlows
    - Open http://${ip}:19200
    - Point libraries at /data/movies and /data/tv; temp is already /temp on scratch disk 2.
    - Install NVIDIA DockerMods / FFmpeg NVENC nodes as needed.
    - Logins are a licensed FileFlows feature.

  Bazarr
    - Pick subtitle languages and providers in Settings.

  Recyclarr
    - First sync: docker exec recyclarr recyclarr sync
    - If include templates fail on v9, run:
        docker exec recyclarr recyclarr config list templates
        docker exec recyclarr recyclarr config list quality-profiles
        docker exec recyclarr recyclarr config create -t uhd-bluray-web
        docker exec recyclarr recyclarr config create -t web-2160p
EOF
}
