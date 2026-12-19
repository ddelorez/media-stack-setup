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

printf '\nAll wire / arr_post / SABnzbd-port tests passed.\n'
