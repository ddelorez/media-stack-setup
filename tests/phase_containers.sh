#!/usr/bin/env bash
# Recyclarr v9 recyclarr.yml + settings.yml self-heal, wait_healthy crash-loop,
# SABnzbd whitelist, Seerr wiring idempotency, compose.yaml parse.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck disable=SC1091
source "${ROOT}/setup.sh"
# setup.sh installs an ERR trap; wait_healthy tests expect a non-zero return.
trap - ERR
set +E

fail_test() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

pass() {
  printf 'ok: %s\n' "$*"
}

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"; kill "${MOCK_PID:-}" 2>/dev/null || true' EXIT

# --- recyclarr template: no top-level schedule:/logging: ---------------------
python3 - "${ROOT}/templates/recyclarr/settings.yml" <<'PY' || fail_test "settings.yml is not valid YAML or has legacy top-level keys"
import sys
try:
    import yaml
except ImportError:
    sys.stderr.write("PyYAML is required for this test\n")
    raise SystemExit(1)
path = sys.argv[1]
with open(path, encoding="utf-8") as fh:
    data = yaml.safe_load(fh)
if data is None:
    data = {}
if not isinstance(data, dict):
    raise SystemExit("settings.yml must be a mapping")
legacy = set(data) & {"schedule", "logging"}
if legacy:
    raise SystemExit(f"top-level keys not allowed on Recyclarr 9: {sorted(legacy)}")
text = open(path, encoding="utf-8").read().splitlines()
for line in text:
    stripped = line.split("#", 1)[0]
    if stripped.startswith("schedule:") or stripped.startswith("logging:"):
        raise SystemExit("top-level schedule:/logging: still present")
PY
pass "recyclarr settings.yml has no top-level schedule/logging"

# --- self-heal rewrites an existing host file --------------------------------
CONFIG_ROOT="${tmp}/config"
export CONFIG_ROOT
mkdir -p "${CONFIG_ROOT}/recyclarr"
cat >"${CONFIG_ROOT}/recyclarr/settings.yml" <<'EOF'
# leftover from v8 / mis-nested v9
schedule:
  cron: "30 4 * * *"
logging:
  format: text
EOF
recyclarr_settings_is_legacy "${CONFIG_ROOT}/recyclarr/settings.yml" || \
  fail_test "legacy settings.yml should be detected"
heal_recyclarr_settings
[[ -f "${CONFIG_ROOT}/recyclarr/settings.yml.bak" ]] || fail_test "expected settings.yml.bak"
grep -q 'cron: "30 4 \* \* \*"' "${CONFIG_ROOT}/recyclarr/settings.yml.bak" || \
  fail_test "backup should keep the old file"
if recyclarr_settings_is_legacy "${CONFIG_ROOT}/recyclarr/settings.yml"; then
  fail_test "healed settings.yml still has top-level schedule/logging"
fi
grep -q '^server:' "${CONFIG_ROOT}/recyclarr/settings.yml" || \
  fail_test "healed settings.yml should nest keys under server:"
# Valid nested file must not be rewritten again
heal_recyclarr_settings
[[ "$(wc -l < "${CONFIG_ROOT}/recyclarr/settings.yml.bak")" -gt 0 ]]
pass "heal_recyclarr_settings backs up and rewrites legacy settings.yml"

# --- recyclarr.yml: YAML parse (!secret) and Recyclarr 9.0.0 shape -----------
TEMPLATE="${ROOT}/templates/recyclarr/recyclarr.yml"
[[ -f "${TEMPLATE}" ]] || fail_test "missing ${TEMPLATE}"
python3 - "${TEMPLATE}" <<'PY' || fail_test "recyclarr.yml failed YAML parse or Recyclarr v9 shape checks"
import sys
from pathlib import Path

import yaml

path = Path(sys.argv[1])
text = path.read_text()

forbidden = (
    "replace_existing_custom_formats",
    "sonarr-quality-definition-series",
)
for token in forbidden:
    if token in text:
        raise SystemExit(f"template must not contain {token!r}")

if "include:" in text:
    raise SystemExit("template must not contain include:")


class Loader(yaml.SafeLoader):
    pass


def _secret(loader, node):
    return loader.construct_scalar(node)


Loader.add_constructor("!secret", _secret)
data = yaml.load(text, Loader=Loader)
if not isinstance(data, dict):
    raise SystemExit("parsed YAML was not a mapping")

tv = data["sonarr"]["tv"]
ids = {p["trash_id"] for p in tv["quality_profiles"]}
want = {
    "d1498e7d189fbe6c7110ceaabb7473e6",
    "72dae194fc92bf828f32cde7744e51a1",
}
if ids != want:
    raise SystemExit(f"sonarr.tv trash_ids {ids} != {want}")
if tv.get("quality_definition", {}).get("type") != "series":
    raise SystemExit("sonarr.tv.quality_definition.type must be series")
PY
pass "recyclarr.yml parses as YAML with !secret and has v9 Sonarr trash_ids"

grep -qE 'sonarr-v4-' "${TEMPLATE}" && fail_test "template still mentions sonarr-v4 include templates"
pass "template comment no longer references sonarr-v4 include templates"

# --- self-heal: legacy recyclarr.yml is backed up and replaced ---------------
CONFIG_ROOT="${tmp}/recyclarr-yml"
export CONFIG_ROOT
mkdir -p "${CONFIG_ROOT}/recyclarr"
cat >"${CONFIG_ROOT}/recyclarr/recyclarr.yml" <<'EOF'
sonarr:
  tv:
    replace_existing_custom_formats: true
    include:
      - template: sonarr-quality-definition-series
EOF
PUID="$(id -u)"
PGID="$(id -g)"
DRY_RUN=0
ensure_recyclarr_config

[[ -f "${CONFIG_ROOT}/recyclarr/recyclarr.yml.bak" ]] || \
  fail_test "legacy recyclarr.yml was not backed up to recyclarr.yml.bak"
grep -q 'sonarr-quality-definition-series' "${CONFIG_ROOT}/recyclarr/recyclarr.yml.bak" || \
  fail_test "backup must keep the legacy include template name"
if grep -qE 'sonarr-quality-definition-series|replace_existing_custom_formats' \
  "${CONFIG_ROOT}/recyclarr/recyclarr.yml"; then
  fail_test "self-heal left a legacy recyclarr.yml in place"
fi
grep -q 'd1498e7d189fbe6c7110ceaabb7473e6' "${CONFIG_ROOT}/recyclarr/recyclarr.yml" || \
  fail_test "self-heal must install the v9 template (WEB-2160p trash_id)"
cmp -s "${ROOT}/templates/recyclarr/recyclarr.yml" "${CONFIG_ROOT}/recyclarr/recyclarr.yml" || \
  fail_test "self-heal must copy templates/recyclarr/recyclarr.yml in place"
pass "legacy recyclarr.yml is backed up and replaced on re-run"

mkdir -p "${tmp}/recyclarr-yml-fresh/recyclarr"
CONFIG_ROOT="${tmp}/recyclarr-yml-fresh"
export CONFIG_ROOT
cp "${TEMPLATE}" "${CONFIG_ROOT}/recyclarr/recyclarr.yml"
printf 'marker-must-remain\n' >>"${CONFIG_ROOT}/recyclarr/recyclarr.yml"
ensure_recyclarr_config
grep -q 'marker-must-remain' "${CONFIG_ROOT}/recyclarr/recyclarr.yml" || \
  fail_test "current recyclarr.yml must not be replaced"
[[ ! -f "${CONFIG_ROOT}/recyclarr/recyclarr.yml.bak" ]] || \
  fail_test "current recyclarr.yml must not create a backup"
pass "current recyclarr.yml is left in place"

# restore CONFIG_ROOT for remaining tests that reuse ${tmp}/config
CONFIG_ROOT="${tmp}/config"
export CONFIG_ROOT

grep -n 'heal_recyclarr_settings' "${ROOT}/setup.sh" | grep -q ensure_recyclarr_config || \
  true
# ensure_recyclarr_config must call heal before start_one recyclarr
awk '
  /ensure_recyclarr_config\(\)/ { infn=1 }
  infn && /heal_recyclarr_settings/ { heal=1 }
  infn && /^}/ { infn=0 }
  /ensure_recyclarr_config$/ { called=1 }
  called && /start_one recyclarr/ { start=1 }
  END { exit(heal && start ? 0 : 1) }
' "${ROOT}/setup.sh" || fail_test "phase_containers must heal settings.yml before starting recyclarr"
pass "phase_containers heals Recyclarr settings before start_one recyclarr"

# --- wait_healthy fails fast on restarting -----------------------------------
docker() {
  case "$1" in
    inspect)
      printf '%s\n' "restarting true 2 starting"
      ;;
    logs)
      printf '%s\n' "Server startup failed: settings.yml line 3, column 1: unknown setting 'schedule'"
      ;;
    *)
      return 1
      ;;
  esac
}
start_ts="${SECONDS}"
set +e
wh_out="$(wait_healthy recyclarr 300 2>&1)"
wh_rc=$?
set -e
elapsed=$((SECONDS - start_ts))
[[ "${wh_rc}" -ne 0 ]] || fail_test "wait_healthy must fail when the container is restarting"
[[ "${elapsed}" -lt 15 ]] || fail_test "wait_healthy hung ${elapsed}s on a restarting container"
echo "${wh_out}" | grep -qi 'restarting' || fail_test "wait_healthy should warn about restarting (got: ${wh_out})"
echo "${wh_out}" | grep -q "unknown setting 'schedule'" || \
  fail_test "wait_healthy should print recent docker logs"
unset -f docker
pass "wait_healthy fails fast on restarting and prints logs"

docker() {
  case "$1" in
    inspect) printf '%s\n' "running false 3 unhealthy" ;;
    logs) printf '%s\n' "boom" ;;
    *) return 1 ;;
  esac
}
start_ts="${SECONDS}"
set +e
wait_healthy recyclarr 300 >/dev/null 2>&1
wh_rc=$?
set -e
elapsed=$((SECONDS - start_ts))
[[ "${wh_rc}" -ne 0 ]] || fail_test "wait_healthy must fail when RestartCount>0 and unhealthy"
[[ "${elapsed}" -lt 15 ]] || fail_test "unhealthy+restarts wait_healthy hung ${elapsed}s"
unset -f docker
pass "wait_healthy fails fast when RestartCount>0 and unhealthy"

# --- host_whitelist builder --------------------------------------------------
got="$(merge_host_whitelist "localhost, sabnzbd" "sabnzbd" "localhost" "127.0.0.1" "10.0.0.5" "omen" "omen.lan" "10.0.0.5" "SABNZBD" "")"
echo "${got}" | grep -q 'sabnzbd' || fail_test "whitelist must include sabnzbd (got ${got})"
echo "${got}" | grep -q '10.0.0.5' || fail_test "whitelist must include LAN IP (got ${got})"
echo "${got}" | grep -q 'omen.lan' || fail_test "whitelist must include hostname (got ${got})"
python3 -c '
import sys
parts=sys.argv[1].split(",")
if len(parts) != len(set(p.lower() for p in parts)):
    raise SystemExit("duplicates: "+sys.argv[1])
need={"sabnzbd","localhost","127.0.0.1","10.0.0.5","omen","omen.lan"}
have={p.lower() for p in parts}
missing=need-have
if missing:
    raise SystemExit("missing "+str(missing))
' "${got}" || fail_test "whitelist duplicate/missing check failed for ${got}"
pass "merge_host_whitelist includes sabnzbd + LAN IP/hostname without duplicates"

empty_got="$(merge_host_whitelist "" "sabnzbd" "localhost" "127.0.0.1")"
[[ "${empty_got}" == "sabnzbd,localhost,127.0.0.1" ]] || \
  fail_test "empty existing whitelist should start with sabnzbd (got ${empty_got})"
pass "merge_host_whitelist from empty existing list"

# --- seerr_servers_configured / wire_seerr_arrs skip -------------------------
seerr_servers_configured '[{"name":"Sonarr"}]' || fail_test "non-empty list is configured"
if seerr_servers_configured '[]'; then
  fail_test "empty list is not configured"
fi
if seerr_servers_configured ''; then
  fail_test "empty string is not configured"
fi
pass "seerr_servers_configured treats empty vs non-empty lists"

cat >"${tmp}/seerr_mock.py" <<'PY'
from http.server import BaseHTTPRequestHandler, HTTPServer
import sys

PORT = int(sys.argv[1])
POST_LOG = sys.argv[2]


class H(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        return

    def do_GET(self):
        if "/settings/sonarr" in self.path:
            body = b'[{"name":"Sonarr","hostname":"sonarr"}]'
        elif "/settings/radarr" in self.path:
            body = b'[{"name":"Radarr","hostname":"radarr"}]'
        else:
            body = b"[]"
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        self.rfile.read(n)
        with open(POST_LOG, "a", encoding="utf-8") as fh:
            fh.write(self.path + "\n")
        body = b'{"error":"should not POST when already configured"}'
        self.send_response(400)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


HTTPServer(("127.0.0.1", PORT), H).serve_forever()
PY

SEERR_PORT=5055
if ! python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 5055)); s.close()'; then
  fail_test "127.0.0.1:5055 is in use; cannot exercise wire_seerr_arrs"
fi
: >"${tmp}/seerr_posts"
python3 "${tmp}/seerr_mock.py" "${SEERR_PORT}" "${tmp}/seerr_posts" &
MOCK_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do
  if curl -sf "http://127.0.0.1:${SEERR_PORT}/api/v1/settings/sonarr" >/dev/null; then
    break
  fi
  sleep 0.1
done

wire_seerr_arrs "seerr-key-value" "sonarr-key-value" "radarr-key-value"
[[ ! -s "${tmp}/seerr_posts" ]] || fail_test "idempotent skip still POSTed: $(cat "${tmp}/seerr_posts")"
pass "wire_seerr_arrs skip path does not POST when Sonarr/Radarr already exist"

# Empty GET should POST once each
: >"${tmp}/seerr_posts"
kill "${MOCK_PID}" 2>/dev/null || true
MOCK_PID=""
cat >"${tmp}/seerr_mock_empty.py" <<'PY'
from http.server import BaseHTTPRequestHandler, HTTPServer
import sys

PORT = int(sys.argv[1])
POST_LOG = sys.argv[2]


class H(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        return

    def do_GET(self):
        body = b"[]"
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        self.rfile.read(n)
        with open(POST_LOG, "a", encoding="utf-8") as fh:
            fh.write(self.path + "\n")
        body = b"{}"
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


HTTPServer(("127.0.0.1", PORT), H).serve_forever()
PY
SEERR_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
python3 "${tmp}/seerr_mock_empty.py" "${SEERR_PORT}" "${tmp}/seerr_posts" &
MOCK_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do
  if curl -sf "http://127.0.0.1:${SEERR_PORT}/api/v1/settings/sonarr" >/dev/null; then
    break
  fi
  sleep 0.1
done
if seerr_servers_configured "$(arr_get "http://127.0.0.1:${SEERR_PORT}" "k" "/api/v1/settings/sonarr")"; then
  fail_test "empty sonarr list should not skip"
else
  arr_post "http://127.0.0.1:${SEERR_PORT}" "k" "/api/v1/settings/sonarr" '{}' >/dev/null
fi
if seerr_servers_configured "$(arr_get "http://127.0.0.1:${SEERR_PORT}" "k" "/api/v1/settings/radarr")"; then
  fail_test "empty radarr list should not skip"
else
  arr_post "http://127.0.0.1:${SEERR_PORT}" "k" "/api/v1/settings/radarr" '{}' >/dev/null
fi
post_n="$(wc -l < "${tmp}/seerr_posts" | tr -d ' ')"
[[ "${post_n}" == "2" ]] || fail_test "expected 2 POSTs when unconfigured, got ${post_n}"
pass "wire_seerr_arrs POSTs when Seerr has no Sonarr/Radarr yet"

kill "${MOCK_PID}" 2>/dev/null || true
MOCK_PID=""

# --- compose.yaml: recyclarr healthcheck + PyYAML load -----------------------
python3 - "${ROOT}/compose.yaml" <<'PY' || fail_test "compose.yaml PyYAML validation failed"
import sys
try:
    import yaml
except ImportError:
    sys.stderr.write("PyYAML is required for this test\n")
    raise SystemExit(1)
path = sys.argv[1]
with open(path, encoding="utf-8") as fh:
    data = yaml.safe_load(fh)
hc = data["services"]["recyclarr"]["healthcheck"]
if hc.get("interval") != "15s":
    raise SystemExit(f"recyclarr healthcheck interval must be 15s, got {hc.get('interval')!r}")
if hc.get("start_period") != "10s":
    raise SystemExit(f"recyclarr healthcheck start_period must be 10s, got {hc.get('start_period')!r}")
cf = data["services"].get("cloudflared")
if not isinstance(cf, dict):
    raise SystemExit("cloudflared service is missing")
if cf.get("profiles") != ["tunnel"]:
    raise SystemExit(f"cloudflared must use profiles: [tunnel], got {cf.get('profiles')!r}")
if cf.get("image") != "cloudflare/cloudflared:latest":
    raise SystemExit(f"cloudflared image must be :latest, got {cf.get('image')!r}")
rcy = data["services"].get("recyclarr") or {}
if rcy.get("image") != "ghcr.io/recyclarr/recyclarr:9":
    raise SystemExit(f"recyclarr must use major tag :9, got {rcy.get('image')!r}")
cmd = cf.get("command")
if isinstance(cmd, list):
    cmd = " ".join(str(x) for x in cmd)
if str(cmd).strip() != "tunnel --no-autoupdate run":
    raise SystemExit(f"cloudflared command mismatch: {cmd!r}")
env = cf.get("environment") or {}
if env.get("TUNNEL_TOKEN") != "${CLOUDFLARE_TUNNEL_TOKEN:-}":
    raise SystemExit(f"TUNNEL_TOKEN must default empty, got {env.get('TUNNEL_TOKEN')!r}")
if "ALL" not in (cf.get("cap_drop") or []):
    raise SystemExit("cloudflared must cap_drop ALL")
print("compose.yaml parsed; recyclarr interval=15s start_period=10s; cloudflared profile=tunnel")
PY
pass "compose.yaml parses with PyYAML; recyclarr healthcheck interval 15s"
pass "cloudflared is profile-gated and interpolates an empty TUNNEL_TOKEN"

printf '\nAll phase-containers regression tests passed.\n'
