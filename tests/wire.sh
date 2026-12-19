#!/usr/bin/env bash
# Schema payload builders, arr_post error reporting, SABnzbd host port.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck disable=SC1091
source "${ROOT}/scripts/lib.sh"
# shellcheck disable=SC1091
source "${ROOT}/scripts/wire.sh"

fail_test() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

pass() {
  printf 'ok: %s\n' "$*"
}

python3 "${ROOT}/tests/test_wire_payloads.py"
pass "schema payload unit tests"

# --- arr_post: non-2xx prints status + body, redacts API key, returns 1 ------
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"; kill "${MOCK_PID:-}" 2>/dev/null || true' EXIT

cat >"${tmp}/mock.py" <<'PY'
from http.server import BaseHTTPRequestHandler, HTTPServer
import sys

PORT = int(sys.argv[1])
KEY = sys.argv[2]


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
        body = (
            '{"message":"invalid field category","hint":"key=' + KEY + '"}'
        ).encode()
        self.send_response(400)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


HTTPServer(("127.0.0.1", PORT), H).serve_forever()
PY

API_KEY="supersecretapikeyvalue"
PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
python3 "${tmp}/mock.py" "${PORT}" "${API_KEY}" &
MOCK_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do
  if curl -sf "http://127.0.0.1:${PORT}/" >/dev/null; then
    break
  fi
  sleep 0.1
done

set +e
arr_out="$(arr_post "http://127.0.0.1:${PORT}" "${API_KEY}" "/api/v3/downloadclient" '{"name":"SABnzbd"}' 2>"${tmp}/err")"
arr_rc=$?
set -e
err="$(cat "${tmp}/err")"
[[ "${arr_rc}" -ne 0 ]] || fail_test "arr_post must return non-zero on HTTP 400 (got ${arr_rc})"
[[ -z "${arr_out}" ]] || fail_test "arr_post must not print the error body on stdout"
echo "${err}" | grep -q 'HTTP 400' || fail_test "arr_post stderr must include HTTP 400 (got: ${err})"
echo "${err}" | grep -qi 'invalid field category' || fail_test "arr_post stderr must include the response body"
if echo "${err}" | grep -q "${API_KEY}"; then
  fail_test "arr_post stderr leaked the API key"
fi
echo "${err}" | grep -q '\[redacted\]' || fail_test "arr_post stderr should redact the API key"
pass "arr_post reports HTTP 400 + body and redacts the API key"

set +e
arr_get "http://127.0.0.1:${PORT}" "${API_KEY}" "/api/v3/downloadclient" >/dev/null
get_rc=$?
set -e
[[ "${get_rc}" -eq 0 ]] || fail_test "arr_get must succeed on HTTP 200"
pass "arr_get succeeds on HTTP 200"

kill "${MOCK_PID}" 2>/dev/null || true
MOCK_PID=""

# --- SABnzbd host port 8085 vs container-internal 8080 -----------------------
if grep -qE '"\$\{LAN_BIND:-0.0.0.0\}:8080:8080"' "${ROOT}/compose.yaml"; then
  fail_test "compose.yaml still publishes SABnzbd on host 8080"
fi
grep -qE 'SAB_PORT:-8085\}:8080' "${ROOT}/compose.yaml" || \
  fail_test "compose.yaml must map \${SAB_PORT:-8085}:8080"
# No other service should publish 8085
other_8085="$(grep -n '8085' "${ROOT}/compose.yaml" | grep -v 'SAB_PORT' || true)"
[[ -z "${other_8085}" ]] || fail_test "another compose service uses 8085: ${other_8085}"
grep -q 'port": 8080' "${ROOT}/scripts/wire_payloads.py" || \
  fail_test "*arr download-client payload must still use container port 8080"
pass "SABnzbd host port is SAB_PORT 8085; *arrs still use sabnzbd:8080"

# --- try_wire must not abort the caller under set -e -------------------------
set -e
try_wire "intentional failure" "configure in the UI" false
pass "try_wire swallows failures without tripping set -e"

# --- http_is_up treats 401 as up (Bazarr keyed health) -----------------------
http_is_up 200 || fail_test "200 should be up"
http_is_up 302 || fail_test "302 should be up"
http_is_up 401 || fail_test "401 should be up"
if http_is_up 404; then
  fail_test "404 should not count as up"
fi
if http_is_up 000; then
  fail_test "000 should not count as up"
fi
pass "http_is_up accepts 2xx/3xx/401"

# --- SABnzbd servers: keyword is the server name, not host/port/ssl ----------
if grep -nE 'keyword=(host|port|username|password|connections|ssl|enable)' \
  "${ROOT}/scripts/wire.sh" | grep -q 'servers'; then
  fail_test "wire.sh must not pass SABnzbd server field names as keyword="
fi
grep -q 'section=servers' "${ROOT}/scripts/wire.sh" || \
  fail_test "wire.sh must still configure section=servers"
grep -q 'mode=del_config' "${ROOT}/scripts/wire.sh" || \
  fail_test "wire.sh must self-heal bogus servers with del_config"
pass "wire.sh uses server name as keyword, not host/port field names"

bogus_json="${tmp}/sab-servers.json"
cat >"${bogus_json}" <<'JSON'
{"config":{"servers":[
  {"name":"host","host":"","port":119},
  {"name":"port","host":"","port":563},
  {"name":"username","host":""},
  {"name":"password","host":""},
  {"name":"connections","host":""},
  {"name":"ssl","host":""},
  {"name":"enable","host":""},
  {"name":"news","host":"news.example.com","port":563}
]}}
JSON
got="$(sab_bogus_server_names_from_json "${bogus_json}" | sort | tr '\n' ' ')"
[[ "${got}" == "connections enable host password port ssl username " ]] || \
  fail_test "bogus name parser expected the 7 empty-host names, got: ${got}"
pass "bogus-server parser lists empty-host leftover names only"

cat >"${bogus_json}" <<'JSON'
{"config":{"servers":[
  {"name":"host","host":"nntp.legitimate.example","port":563,"username":"dave"},
  {"name":"news","host":"news.example.com"}
]}}
JSON
got="$(sab_bogus_server_names_from_json "${bogus_json}")"
[[ -z "${got}" ]] || fail_test "must not flag a server named host when host is set, got: ${got}"
pass "bogus-server parser ignores legitimate servers, including name=host with a host"

# --- wire_sabnzbd live API: one set_config, heal del_config, no secret leak --
SAB_API_KEY="sabtestapikeyvalue123456"
SAB_SERVER_PASSWORD="supersecretusenetpw"
SAB_SERVER_USERNAME="usenet-user"
SAB_SERVER_HOST="news.provider.example"
SAB_SERVER_NAME="news"
SAB_SERVER_PORT="563"
SAB_SERVER_CONNECTIONS="20"
SAB_SERVER_SSL="1"
export SAB_SERVER_PASSWORD SAB_SERVER_USERNAME SAB_SERVER_HOST SAB_SERVER_NAME
export SAB_SERVER_PORT SAB_SERVER_CONNECTIONS SAB_SERVER_SSL

CONFIG_ROOT="${tmp}/config"
export CONFIG_ROOT
mkdir -p "${CONFIG_ROOT}/sabnzbd"
printf 'api_key = %s\nhost_whitelist = localhost\n' "${SAB_API_KEY}" \
  >"${CONFIG_ROOT}/sabnzbd/sabnzbd.ini"

STATE="${tmp}/sab-state.json"
LOGREQ="${tmp}/sab-requests.log"
cat >"${tmp}/sab_mock.py" <<'PY'
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, urlparse
import json
import os
import sys

PORT = int(sys.argv[1])
STATE = sys.argv[2]
LOG = sys.argv[3]

BOGUS = ("connections", "enable", "host", "password", "port", "ssl", "username")


def load():
    with open(STATE, encoding="utf-8") as fh:
        return json.load(fh)


def save(data):
    with open(STATE, "w", encoding="utf-8") as fh:
        json.dump(data, fh)


class H(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        return

    def _params(self):
        parsed = urlparse(self.path)
        q = parse_qs(parsed.query, keep_blank_values=True)
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n).decode("utf-8", "replace") if n else ""
        if body:
            for k, v in parse_qs(body, keep_blank_values=True).items():
                q[k] = v
        return {k: (v[0] if v else "") for k, v in q.items()}

    def _send(self, payload):
        raw = json.dumps(payload).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self):
        self._handle()

    def do_POST(self):
        self._handle()

    def _handle(self):
        p = self._params()
        rec = {
            "mode": p.get("mode", ""),
            "section": p.get("section", ""),
            "keyword": p.get("keyword", ""),
            "name": p.get("name", ""),
            "host": p.get("host", ""),
            "port": p.get("port", ""),
            "username": p.get("username", ""),
            "connections": p.get("connections", ""),
            "ssl": p.get("ssl", ""),
            "enable": p.get("enable", ""),
            "displayname": p.get("displayname", ""),
            "has_password": bool(p.get("password")),
            "has_apikey": bool(p.get("apikey")),
        }
        with open(LOG, "a", encoding="utf-8") as fh:
            fh.write(json.dumps(rec) + "\n")
        mode = p.get("mode")
        state = load()
        if mode == "version":
            self._send({"version": "5.1.3"})
            return
        if mode == "get_config" and p.get("section") == "servers":
            self._send({"config": {"servers": state["servers"]}})
            return
        if mode == "del_config" and p.get("section") == "servers":
            name = p.get("keyword") or p.get("name")
            state["servers"] = [s for s in state["servers"] if s.get("name") != name]
            save(state)
            self._send({"status": True})
            return
        if mode == "set_config" and p.get("section") == "servers":
            name = p.get("keyword") or p.get("name")
            server = {
                "name": name,
                "displayname": p.get("displayname") or name,
                "host": p.get("host", ""),
                "port": p.get("port", ""),
                "username": p.get("username", ""),
                "connections": p.get("connections", ""),
                "ssl": p.get("ssl", ""),
                "enable": p.get("enable", ""),
            }
            others = [s for s in state["servers"] if s.get("name") != name]
            others.append(server)
            state["servers"] = others
            save(state)
            self._send({"config": {"servers": [server]}})
            return
        # misc set_config / anything else
        self._send({"status": True})


HTTPServer(("127.0.0.1", PORT), H).serve_forever()
PY

python3 - <<PY
import json
path = "${STATE}"
servers = [{"name": n, "host": "", "port": 119} for n in
           ("connections", "enable", "host", "password", "port", "ssl", "username")]
servers.append({"name": "keep-me", "host": "other.provider.example", "port": 563})
json.dump({"servers": servers}, open(path, "w"))
PY

SAB_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
export SAB_PORT
: >"${LOGREQ}"
python3 "${tmp}/sab_mock.py" "${SAB_PORT}" "${STATE}" "${LOGREQ}" &
MOCK_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 20; do
  if curl -sf "http://127.0.0.1:${SAB_PORT}/api?mode=version" >/dev/null; then
    break
  fi
  sleep 0.1
done

DRY_RUN=0
set +e
wire_out="$(wire_sabnzbd 2>"${tmp}/sab-err")"
wire_rc=$?
set -e
wire_err="$(cat "${tmp}/sab-err")"
combined="${wire_out}${wire_err}"
[[ "${wire_rc}" -eq 0 ]] || fail_test "wire_sabnzbd failed (rc=${wire_rc}): ${wire_err}"
if echo "${combined}" | grep -q "${SAB_SERVER_PASSWORD}"; then
  fail_test "wire_sabnzbd leaked SAB_SERVER_PASSWORD"
fi
if echo "${combined}" | grep -q "${SAB_API_KEY}"; then
  fail_test "wire_sabnzbd leaked SABnzbd apikey"
fi

python3 - "${LOGREQ}" "${STATE}" <<'PY' || fail_test "wire_sabnzbd SABnzbd server API assertions failed"
import json, sys

log_path, state_path = sys.argv[1], sys.argv[2]
reqs = [json.loads(line) for line in open(log_path, encoding="utf-8") if line.strip()]
bogus = {"connections", "enable", "host", "password", "port", "ssl", "username"}
set_servers = [r for r in reqs if r["mode"] == "set_config" and r["section"] == "servers"]
del_servers = [r for r in reqs if r["mode"] == "del_config" and r["section"] == "servers"]
if not set_servers:
    raise SystemExit("no set_config section=servers call")
if len(set_servers) != 1:
    raise SystemExit(f"expected one servers set_config, got {len(set_servers)}")
s = set_servers[0]
if s["keyword"] in bogus:
    raise SystemExit(f"keyword must be the server name, not a field: {s['keyword']!r}")
if s["keyword"] != "news":
    raise SystemExit(f"keyword should be news, got {s['keyword']!r}")
if s["host"] != "news.provider.example":
    raise SystemExit(f"host field missing on set_config: {s}")
if s["port"] != "563" or s["username"] != "usenet-user":
    raise SystemExit(f"port/username not set: {s}")
if s["connections"] != "20" or s["ssl"] != "1" or s["enable"] != "1":
    raise SystemExit(f"connections/ssl/enable not set: {s}")
if s["displayname"] != "news":
    raise SystemExit(f"displayname not set: {s}")
if not s["has_password"] or not s["has_apikey"]:
    raise SystemExit("password and apikey must be sent (not logged)")
deleted = {r["keyword"] for r in del_servers}
if deleted != bogus:
    raise SystemExit(f"del_config keywords {deleted} != {bogus}")
state = json.load(open(state_path, encoding="utf-8"))
names = {x["name"] for x in state["servers"]}
if names & bogus:
    raise SystemExit(f"bogus servers still present: {names & bogus}")
if "keep-me" not in names:
    raise SystemExit("legitimate keep-me server was deleted")
news = next(x for x in state["servers"] if x["name"] == "news")
if news.get("host") != "news.provider.example":
    raise SystemExit(f"news server host not set: {news}")
print("ok")
PY
pass "wire_sabnzbd set_config uses server name; heals bogus leftover servers"

# Second run must stay idempotent: real servers remain, bogus stay gone.
: >"${LOGREQ}"
set +e
wire_sabnzbd >/dev/null 2>"${tmp}/sab-err2"
wire_rc=$?
set -e
[[ "${wire_rc}" -eq 0 ]] || fail_test "second wire_sabnzbd failed: $(cat "${tmp}/sab-err2")"
python3 - "${LOGREQ}" "${STATE}" <<'PY' || fail_test "second wire_sabnzbd was not idempotent"
import json, sys
reqs = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
state = json.load(open(sys.argv[2], encoding="utf-8"))
bogus = {"connections", "enable", "host", "password", "port", "ssl", "username"}
dels = [r for r in reqs if r["mode"] == "del_config" and r["section"] == "servers"]
if dels:
    raise SystemExit(f"second run should not del_config leftover servers, got {dels}")
sets = [r for r in reqs if r["mode"] == "set_config" and r["section"] == "servers"]
if len(sets) != 1 or sets[0]["keyword"] != "news":
    raise SystemExit(f"second run should re-apply news once, got {sets}")
names = {x["name"] for x in state["servers"]}
if names & bogus:
    raise SystemExit(f"bogus servers came back: {names & bogus}")
if "keep-me" not in names or "news" not in names:
    raise SystemExit(f"expected keep-me and news, got {names}")
print("ok")
PY
pass "wire_sabnzbd is idempotent on a second run"

kill "${MOCK_PID}" 2>/dev/null || true
MOCK_PID=""

printf '\nAll wire / arr_post / SABnzbd-port tests passed.\n'
