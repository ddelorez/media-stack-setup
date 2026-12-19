# shellcheck shell=bash
# API wiring helpers. Sourced from setup.sh after lib.sh and load_env.

WIRE_PAYLOADS="${ROOT}/scripts/wire_payloads.py"

# Replace known secrets in diagnostic text. Never print API keys from *arr bodies.
arr_redact() {
  local text="$1"
  shift
  python3 -c 'import sys
text = sys.argv[1]
for secret in sys.argv[2:]:
    if secret and len(secret) >= 8:
        text = text.replace(secret, "[redacted]")
sys.stdout.write(text)
' "${text}" "$@"
}

# curl without -f so a 4xx still yields status + body. Prints the response body
# to stdout on 2xx; on error prints status + truncated body to stderr and returns 1.
arr_request() {
  local method="$1" base="$2" key="$3" path="$4" body="${5:-}"
  local tmp code snippet secrets=()
  tmp="$(mktemp)"
  local -a curl_args=(-sS -o "${tmp}" -w "%{http_code}" --max-time 30
    -H "X-Api-Key: ${key}" -H "Content-Type: application/json")
  if [[ "${method}" != "GET" ]]; then
    curl_args+=(-X "${method}" -d "${body}")
  fi
  code="$(curl "${curl_args[@]}" "${base}${path}" || true)"
  if [[ "${code}" =~ ^2[0-9][0-9]$ ]]; then
    cat "${tmp}"
    rm -f "${tmp}"
    return 0
  fi
  snippet="$(python3 -c 'import sys
p=sys.argv[1]
try:
    data=open(p,"rb").read(800)
except OSError:
    data=b""
text=data.decode("utf-8","replace").replace("\n"," ").replace("\r"," ")
print(text[:500])
' "${tmp}")"
  secrets+=("${key}")
  local sk
  for sk in "${SECRET_ENV_KEYS[@]}"; do
    secrets+=("${!sk:-}")
  done
  snippet="$(arr_redact "${snippet}" "${secrets[@]}")"
  snippet="$(log_sanitize "${snippet}")"
  printf '%s\n' "HTTP ${code:-000} ${method} ${path}: ${snippet}" >&2
  rm -f "${tmp}"
  return 1
}

arr_get() {
  arr_request GET "$1" "$2" "$3"
}

arr_post() {
  arr_request POST "$1" "$2" "$3" "$4"
}

# Run a wire helper; log a UI fallback and never trip set -e for the caller.
try_wire() {
  local label="$1"
  local hint="$2"
  shift 2
  if ((DRY_RUN)); then
    info "[dry-run] ${label}"
    return 0
  fi
  if "$@"; then
    ok "${label}"
    return 0
  fi
  warn "${label} failed (setup continues). ${hint}"
  return 0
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

read_sab_host_whitelist() {
  local ini="${CONFIG_ROOT}/sabnzbd/sabnzbd.ini"
  if [[ ! -f "${ini}" ]]; then
    return 0
  fi
  awk -F' = ' '/^host_whitelist = /{print $2; exit}' "${ini}"
}

# Merge comma/space-separated host lists; skip empties; first occurrence wins (case-insensitive).
merge_host_whitelist() {
  python3 -c '
import sys
seen = set()
out = []
for raw in sys.argv[1:]:
    for part in raw.replace(";", ",").replace(" ", ",").split(","):
        host = part.strip()
        if not host:
            continue
        key = host.lower()
        if key in seen:
            continue
        seen.add(key)
        out.append(host)
print(",".join(out))
' "$@"
}

seerr_servers_configured() {
  local json="$1"
  python3 -c 'import json,sys
raw=sys.argv[1].strip()
if not raw:
    raise SystemExit(1)
try:
    data=json.loads(raw)
except json.JSONDecodeError:
    raise SystemExit(1)
if isinstance(data, list):
    raise SystemExit(0 if data else 1)
if isinstance(data, dict):
    for key in ("sonarr", "radarr", "servers"):
        val=data.get(key)
        if isinstance(val, list) and val:
            raise SystemExit(0)
    raise SystemExit(1)
raise SystemExit(1)
' "${json}"
}

read_bazarr_key() {
  # linuxserver bind: ./config/bazarr -> /config; Bazarr writes /config/config/config.yaml
  local cfg="${CONFIG_ROOT}/bazarr/config/config.yaml"
  if [[ ! -f "${cfg}" ]]; then
    cfg="${CONFIG_ROOT}/bazarr/config/config.ini"
  fi
  if [[ ! -f "${cfg}" ]]; then
    return 1
  fi
  python3 - "${cfg}" <<'PY'
import re, sys
text = open(sys.argv[1], encoding="utf-8", errors="replace").read()
m = re.search(r"apikey:\s*['\"]?([^'\"\s]+)", text, re.I)
if not m:
    m = re.search(r"^apikey\s*=\s*(\S+)", text, re.I | re.M)
if not m or not m.group(1).strip():
    raise SystemExit(1)
print(m.group(1).strip())
PY
}

read_seerr_key() {
  local cfg="${CONFIG_ROOT}/seerr/settings.json"
  if [[ ! -f "${cfg}" ]]; then
    return 1
  fi
  python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("main",{}).get("apiKey",""))' "${cfg}" 2>/dev/null
}

# POST /api so secrets stay in the body, not the URL. Prints the JSON body on 2xx.
# Remaining args are extra curl flags (typically --data-urlencode KEY=VAL).
# Does not print the response on failure (bodies can include config).
sab_api() {
  local api_base="$1" apikey="$2"
  shift 2
  local tmp code
  tmp="$(mktemp)"
  code="$(curl -sS -o "${tmp}" -w "%{http_code}" --max-time 30 \
    "${api_base}/api" \
    --data-urlencode "apikey=${apikey}" \
    --data-urlencode "output=json" \
    "$@" || true)"
  if [[ "${code}" =~ ^2[0-9][0-9]$ ]]; then
    cat "${tmp}"
    rm -f "${tmp}"
    return 0
  fi
  rm -f "${tmp}"
  printf '%s\n' "SABnzbd API HTTP ${code:-000}" >&2
  return 1
}

# Print leftover bogus server names (one per line) from get_config JSON.
# Only the literal names created by the old keyword=host/port/... bug, and only
# when the server has an empty or missing host (never a real provider).
sab_bogus_server_names_from_json() {
  python3 - "$1" <<'PY'
import json
import sys

bogus = ("connections", "enable", "host", "password", "port", "ssl", "username")
path = sys.argv[1]
try:
    raw = open(path, encoding="utf-8", errors="replace").read()
    data = json.loads(raw) if raw.strip() else {}
except (OSError, json.JSONDecodeError):
    raise SystemExit(0)

servers = []
if isinstance(data, list):
    servers = data
elif isinstance(data, dict):
    cfg = data.get("config", data)
    if isinstance(cfg, dict):
        maybe = cfg.get("servers", [])
        servers = maybe if isinstance(maybe, list) else []
    elif isinstance(cfg, list):
        servers = cfg

for item in servers:
    if not isinstance(item, dict):
        continue
    name = item.get("name")
    if name not in bogus:
        continue
    host = item.get("host")
    if host is None or str(host).strip() == "":
        print(name)
PY
}

# Remove empty-host servers left by older wire.sh (keyword treated as server name).
heal_bogus_sabnzbd_servers() {
  local api_base="$1" apikey="$2"
  local tmp names name
  tmp="$(mktemp)"
  if ! sab_api "${api_base}" "${apikey}" \
    --data-urlencode "mode=get_config" \
    --data-urlencode "section=servers" >"${tmp}"; then
    rm -f "${tmp}"
    warn "Could not list SABnzbd servers for leftover cleanup"
    return 0
  fi
  names="$(sab_bogus_server_names_from_json "${tmp}")"
  rm -f "${tmp}"
  [[ -n "${names}" ]] || return 0
  while IFS= read -r name; do
    [[ -n "${name}" ]] || continue
    if sab_api "${api_base}" "${apikey}" \
      --data-urlencode "mode=del_config" \
      --data-urlencode "section=servers" \
      --data-urlencode "keyword=${name}" >/dev/null; then
      ok "Removed leftover bogus SABnzbd server named ${name}"
    else
      warn "Could not remove leftover SABnzbd server named ${name}"
    fi
  done <<<"${names}"
}

wire_sabnzbd() {
  local key host existing lan short fqdn whitelist server_name
  key="$(read_sab_key || true)"
  if [[ -z "${key}" ]]; then
    warn "SABnzbd API key not in config yet"
    return 1
  fi
  host="http://127.0.0.1:${SAB_PORT:-8085}"
  info "Configuring SABnzbd folders and (optional) Usenet server"
  if ((DRY_RUN)); then
    return 0
  fi
  existing="$(read_sab_host_whitelist || true)"
  lan="$(hostname -I 2>/dev/null | awk '{print $1}')"
  short="$(hostname -s 2>/dev/null || true)"
  fqdn="$(hostname -f 2>/dev/null || true)"
  whitelist="$(merge_host_whitelist "${existing}" "sabnzbd" "localhost" "127.0.0.1" "${lan:-}" "${short:-}" "${fqdn:-}")"
  sab_api "${host}" "${key}" \
    --data-urlencode "mode=set_config" \
    --data-urlencode "section=misc" \
    --data-urlencode "keyword=host_whitelist" \
    --data-urlencode "value=${whitelist}" >/dev/null || return 1
  if ! sab_api "${host}" "${key}" -H "Host: sabnzbd" \
    --data-urlencode "mode=version" >/dev/null; then
    warn "SABnzbd still rejects Host: sabnzbd; writing host_whitelist to sabnzbd.ini and restarting"
    local ini="${CONFIG_ROOT}/sabnzbd/sabnzbd.ini"
    if [[ -f "${ini}" ]]; then
      python3 - "${ini}" "${whitelist}" <<'PY'
import sys
path, value = sys.argv[1], sys.argv[2]
lines = open(path, encoding="utf-8", errors="replace").read().splitlines(keepends=True)
out = []
found = False
for line in lines:
    if line.startswith("host_whitelist = "):
        out.append(f"host_whitelist = {value}\n")
        found = True
    else:
        out.append(line)
if not found:
    out.append(f"host_whitelist = {value}\n")
open(path, "w", encoding="utf-8").writelines(out)
PY
    fi
    docker restart sabnzbd >/dev/null || return 1
    wait_healthy sabnzbd 120 || return 1
    sab_api "${host}" "${key}" -H "Host: sabnzbd" \
      --data-urlencode "mode=version" >/dev/null || return 1
  fi
  ok "SABnzbd host_whitelist includes sabnzbd and LAN hostnames"
  sab_api "${host}" "${key}" \
    --data-urlencode "mode=set_config" \
    --data-urlencode "section=misc" \
    --data-urlencode "keyword=complete_dir" \
    --data-urlencode "value=/data/usenet/complete" >/dev/null || return 1
  sab_api "${host}" "${key}" \
    --data-urlencode "mode=set_config" \
    --data-urlencode "section=misc" \
    --data-urlencode "keyword=download_dir" \
    --data-urlencode "value=/incomplete" >/dev/null || return 1
  sab_api "${host}" "${key}" \
    --data-urlencode "mode=set_config" \
    --data-urlencode "section=misc" \
    --data-urlencode "keyword=nzb_backup_dir" \
    --data-urlencode "value=/data/usenet/watch" >/dev/null || true
  sab_api "${host}" "${key}" \
    --data-urlencode "mode=set_config" \
    --data-urlencode "section=misc" \
    --data-urlencode "keyword=permissions" \
    --data-urlencode "value=775" >/dev/null || true
  # Older wire.sh passed keyword=host/port/... which SABnzbd treats as server names.
  heal_bogus_sabnzbd_servers "${host}" "${key}"
  if [[ -n "${SAB_SERVER_HOST:-}" ]]; then
    server_name="${SAB_SERVER_NAME:-news}"
    # section=servers: keyword is the [[server]] name; fields are extra params.
    sab_api "${host}" "${key}" \
      --data-urlencode "mode=set_config" \
      --data-urlencode "section=servers" \
      --data-urlencode "keyword=${server_name}" \
      --data-urlencode "displayname=${server_name}" \
      --data-urlencode "host=${SAB_SERVER_HOST}" \
      --data-urlencode "port=${SAB_SERVER_PORT:-563}" \
      --data-urlencode "username=${SAB_SERVER_USERNAME:-}" \
      --data-urlencode "password=${SAB_SERVER_PASSWORD:-}" \
      --data-urlencode "connections=${SAB_SERVER_CONNECTIONS:-20}" \
      --data-urlencode "ssl=${SAB_SERVER_SSL:-1}" \
      --data-urlencode "enable=1" >/dev/null || return 1
    ok "Usenet server written to SABnzbd (password not logged)"
  else
    warn "No SAB_SERVER_HOST set; add the provider in the SABnzbd UI"
  fi
}

wire_download_client() {
  local app_base="$1" app_key="$2" sab_key="$3"
  local existing schema body
  existing="$(arr_get "${app_base}" "${app_key}" "/api/v3/downloadclient" || echo '[]')"
  if json_has_name "${existing}" "SABnzbd"; then
    ok "SABnzbd already a download client on ${app_base}"
    return 0
  fi
  schema="$(arr_get "${app_base}" "${app_key}" "/api/v3/downloadclient/schema")" || return 1
  body="$(printf '%s' "${schema}" | python3 "${WIRE_PAYLOADS}" download-client --api-key "${sab_key}")" || return 1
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
  local existing schema body
  existing="$(arr_get "http://127.0.0.1:9696" "${prow_key}" "/api/v1/applications" || echo '[]')"
  if json_has_name "${existing}" "${name}"; then
    ok "Prowlarr already has application ${name}"
    return 0
  fi
  schema="$(arr_get "http://127.0.0.1:9696" "${prow_key}" "/api/v1/applications/schema")" || return 1
  body="$(printf '%s' "${schema}" | python3 "${WIRE_PAYLOADS}" prowlarr-app \
    --api-key "${api_key}" --name "${name}" --implementation "${impl}" \
    --base-url "${base_url}" --sync-categories "${cats}")" || return 1
  # configContract comes from the schema template; ${contract} is kept for callers.
  : "${contract}"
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
  mkdir -p "${CONFIG_ROOT}/recyclarr"
  umask 077
  cat >"${dest}" <<EOF
sonarr_api_key: ${sonarr_key}
radarr_api_key: ${radarr_key}
EOF
  chmod 600 "${dest}"
  chown "${PUID}:${PGID}" "${dest}" 2>/dev/null || true
}

wire_seerr_arrs() {
  local seerr_key="$1" sonarr_key="$2" radarr_key="$3"
  local profiles folders body existing
  if [[ -z "${seerr_key}" ]]; then
    warn "Seerr API key not ready (finish the setup wizard, then re-run --phase containers)"
    return 1
  fi
  if ((DRY_RUN)); then
    return 0
  fi
  existing="$(arr_get "http://127.0.0.1:5055" "${seerr_key}" "/api/v1/settings/sonarr" || echo '[]')"
  if seerr_servers_configured "${existing}"; then
    ok "Seerr already has Sonarr"
  else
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
  arr_post "http://127.0.0.1:5055" "${seerr_key}" "/api/v1/settings/sonarr" "${body}" >/dev/null || \
    warn "Seerr Sonarr POST failed (wizard may still be required)"
  fi

  existing="$(arr_get "http://127.0.0.1:5055" "${seerr_key}" "/api/v1/settings/radarr" || echo '[]')"
  if seerr_servers_configured "${existing}"; then
    ok "Seerr already has Radarr"
  else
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
  arr_post "http://127.0.0.1:5055" "${seerr_key}" "/api/v1/settings/radarr" "${body}" >/dev/null || \
    warn "Seerr Radarr POST failed (wizard may still be required)"
  fi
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

  SABnzbd
    - Open http://${ip}:${SAB_PORT:-8085}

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
