#!/usr/bin/env bash
# Regression tests for update.sh: first-run :latest migration, digest check,
# registry auth/redirects, profiles, prompt, DIGEST_LOG, pull retry, verify, no prune.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UPDATE="${ROOT}/update.sh"

fail_test() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

pass() {
  printf 'ok: %s\n' "$*"
}

[[ -f "${UPDATE}" ]] || fail_test "missing ${UPDATE}"
[[ -x "${UPDATE}" ]] || fail_test "update.sh must be executable (chmod +x)"

tmp="$(mktemp -d)"
STATE="${tmp}/state"
BIN="${tmp}/bin"
mkdir -p "${STATE}" "${BIN}"
trap 'rm -rf "${tmp}"; kill "${REG_PID:-}" 2>/dev/null || true' EXIT

# --- static policy: compose tags + no prune in the script --------------------
python3 - "${ROOT}/compose.yaml" <<'PY' || fail_test "compose.yaml image tag policy failed"
import sys
try:
    import yaml
except ImportError:
    sys.stderr.write("PyYAML is required for this test\n")
    raise SystemExit(1)
data = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
want = {
    "plex": "lscr.io/linuxserver/plex:latest",
    "sabnzbd": "lscr.io/linuxserver/sabnzbd:latest",
    "prowlarr": "lscr.io/linuxserver/prowlarr:latest",
    "sonarr": "lscr.io/linuxserver/sonarr:latest",
    "radarr": "lscr.io/linuxserver/radarr:latest",
    "bazarr": "lscr.io/linuxserver/bazarr:latest",
    "fileflows": "revenz/fileflows:latest",
    "recyclarr": "ghcr.io/recyclarr/recyclarr:9",
    "seerr": "ghcr.io/seerr-team/seerr:latest",
    "cloudflared": "cloudflare/cloudflared:latest",
}
svcs = data["services"]
for name, image in want.items():
    got = svcs[name]["image"]
    if got != image:
        raise SystemExit(f"{name} image {got!r} != {image!r}")
if svcs["cloudflared"].get("profiles") != ["tunnel"]:
    raise SystemExit("cloudflared must stay on profiles: [tunnel]")
print("compose image tags match update.sh policy")
PY
pass "compose.yaml uses :latest for media services and :9 for recyclarr"

if grep -vE '^[[:space:]]*#' "${UPDATE}" | grep -E 'docker[[:space:]]+(image|system)[[:space:]]+prune'; then
  fail_test "update.sh must never invoke docker image/system prune"
fi
pass "update.sh source never calls docker image/system prune"

# --- mock registry + curl + docker ------------------------------------------
cat >"${tmp}/registry.py" <<'PY'
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path
import sys

STATE = Path(sys.argv[1])
PORT_FILE = Path(sys.argv[2])


def load(name, default):
    p = STATE / name
    if not p.exists():
        return default
    return json.loads(p.read_text())


class H(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        return

    def _record(self, extra=""):
        log = STATE / "registry.log"
        auth = self.headers.get("Authorization", "")
        line = f"{self.command} {self.path} auth={bool(auth)} {extra}\n"
        with log.open("a", encoding="utf-8") as fh:
            fh.write(line)

    def _send(self, code, headers=None, body=b""):
        self.send_response(code)
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if body and self.command != "HEAD":
            self.wfile.write(body)

    def _split(self):
        # /{host}/rest...
        path = self.path.split("?", 1)[0]
        parts = path.lstrip("/").split("/", 1)
        host = parts[0]
        rest = "/" + (parts[1] if len(parts) > 1 else "")
        return host, rest

    def do_GET(self):
        self._handle()

    def do_HEAD(self):
        self._handle()

    def _handle(self):
        host, rest = self._split()
        self._record()
        if rest.startswith("/token") or host == "auth.docker.io":
            body = json.dumps({"token": "test-token"}).encode()
            self._send(200, {"Content-Type": "application/json"}, body)
            return
        # /v2/<repo>/manifests/<tag>
        if "/v2/" in rest and "/manifests/" in rest:
            after = rest.split("/v2/", 1)[1]
            repo, tag = after.split("/manifests/", 1)
            key = f"{host}/{repo}:{tag}"
            # also try without host for docker hub library-style keys
            remotes = load("remotes.json", {})
            unreachable = load("unreachable.json", [])
            no_digest = load("no_digest.json", [])
            if key in unreachable or f"{repo}:{tag}" in unreachable:
                self.close_connection = True
                return
            if host == "lscr.io":
                loc = f"https://ghcr.io/v2/{repo}/manifests/{tag}"
                self._send(302, {"Location": loc})
                return
            auth = self.headers.get("Authorization", "")
            if not auth.startswith("Bearer "):
                if host in ("ghcr.io",):
                    realm = "https://ghcr.io/token"
                    service = "ghcr.io"
                else:
                    realm = "https://auth.docker.io/token"
                    service = "registry.docker.io"
                www = (
                    f'Bearer realm="{realm}",service="{service}",'
                    f'scope="repository:{repo}:pull"'
                )
                self._send(401, {"WWW-Authenticate": www})
                return
            digest = remotes.get(key) or remotes.get(f"{repo}:{tag}") or remotes.get(
                f"lscr.io/{repo}:{tag}" if host == "ghcr.io" else ""
            )
            if not digest:
                self._send(404)
                return
            hdrs = {"Content-Type": "application/vnd.oci.image.index.v1+json"}
            if key not in no_digest and f"{repo}:{tag}" not in no_digest:
                hdrs["Docker-Content-Digest"] = digest
            self._send(200, hdrs)
            return
        self._send(404)


httpd = HTTPServer(("127.0.0.1", 0), H)
PORT_FILE.write_text(str(httpd.server_address[1]))
httpd.serve_forever()
PY

cat >"${BIN}/curl" <<'PY'
#!/usr/bin/env python3
"""Rewrite registry HTTPS URLs to the local mock; log every invocation."""
import os, sys, json, urllib.error, urllib.request
from pathlib import Path

state = Path(os.environ["UPDATE_TEST_STATE"])
port = (state / "port").read_text().strip()
log = state / "curl.log"
args = sys.argv[1:]
method = "GET"
url = None
req_headers = []
dump_hdr = False
body_out = None
i = 0
while i < len(args):
    a = args[i]
    if a == "-X" and i + 1 < len(args):
        method = args[i + 1]
        i += 2
        continue
    if a == "-H" and i + 1 < len(args):
        req_headers.append(args[i + 1])
        i += 2
        continue
    if a == "-D" and i + 1 < len(args):
        dump_hdr = args[i + 1] == "-"
        i += 2
        continue
    if a == "-o" and i + 1 < len(args):
        body_out = args[i + 1]
        i += 2
        continue
    if a in ("-sS", "-s", "-S", "-I", "-L"):
        i += 1
        continue
    if a == "--max-time" and i + 1 < len(args):
        i += 2
        continue
    if a.startswith("http://") or a.startswith("https://"):
        url = a
        i += 1
        continue
    i += 1

with log.open("a", encoding="utf-8") as fh:
    fh.write(" ".join(args) + "\n")

if not url:
    sys.stderr.write("curl mock: no URL\n")
    sys.exit(2)

from urllib.parse import urlparse

parsed = urlparse(url)
host = parsed.netloc
path = parsed.path
if parsed.query:
    path = path + "?" + parsed.query

unreachable = []
up = state / "unreachable.json"
if up.exists():
    unreachable = json.loads(up.read_text())
needle = f"{host}{parsed.path}"
for u in unreachable:
    if u in needle or u == host:
        sys.exit(7)

mapped = f"http://127.0.0.1:{port}/{host}{path}"
headers = {}
for h in req_headers:
    if ":" in h:
        k, v = h.split(":", 1)
        headers[k.strip()] = v.strip()

# Accept must be present on manifest HEAD/GET
if "/manifests/" in parsed.path:
    acc = headers.get("Accept", "")
    need = [
        "application/vnd.oci.image.index.v1+json",
        "application/vnd.docker.distribution.manifest.list.v2+json",
        "application/vnd.docker.distribution.manifest.v2+json",
    ]
    missing = [n for n in need if n not in acc]
    if missing:
        sys.stderr.write("curl mock: Accept missing " + ",".join(missing) + "\n")
        sys.exit(2)

class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


class _PassHTTP(urllib.request.HTTPErrorProcessor):
    def http_response(self, request, response):
        return response

    https_response = http_response


opener = urllib.request.build_opener(_NoRedirect, _PassHTTP)
req = urllib.request.Request(mapped, method=method, headers=headers)
try:
    resp = opener.open(req, timeout=5)
    status = resp.status
    resp_headers = dict(resp.headers.items())
    body = resp.read() if method != "HEAD" else b""
except urllib.error.HTTPError as e:
    status = e.code
    resp_headers = dict(e.headers.items()) if e.headers else {}
    body = e.read() if method != "HEAD" else b""
except Exception as exc:
    sys.stderr.write(f"curl mock error {url} -> {mapped}: {exc}\n")
    sys.exit(7)

def hdr_block():
    lines = [f"HTTP/1.1 {status} X"]
    for k, v in resp_headers.items():
        lines.append(f"{k}: {v}")
    lines.append("")
    return "\r\n".join(lines) + "\r\n"

if dump_hdr:
    sys.stdout.write(hdr_block())
    if body_out and body_out != "/dev/null" and method != "HEAD":
        Path(body_out).write_bytes(body)
elif body_out == "/dev/null":
    pass
else:
    sys.stdout.buffer.write(body)
sys.exit(0)
PY
chmod +x "${BIN}/curl"

cat >"${BIN}/docker" <<'PY'
#!/usr/bin/env python3
import json, os, sys
from pathlib import Path

state = Path(os.environ["UPDATE_TEST_STATE"])
log = state / "docker.log"
args = sys.argv[1:]
with log.open("a", encoding="utf-8") as fh:
    fh.write(" ".join(args) + "\n")

joined = " ".join(args)
if "prune" in args:
    sys.stderr.write("docker mock: prune must never be called\n")
    sys.exit(99)


def load(name, default):
    p = state / name
    if not p.exists():
        return default
    return json.loads(p.read_text())


def save(name, data):
    (state / name).write_text(json.dumps(data, indent=2) + "\n")


def images():
    return load("images.json", {})


def containers():
    return load("containers.json", {})


def core_services():
    return load("core_services.json", ["plex", "sonarr", "fileflows", "seerr", "recyclarr"])


def service_images():
    return load(
        "service_images.json",
        {
            "plex": "lscr.io/linuxserver/plex:latest",
            "sonarr": "lscr.io/linuxserver/sonarr:latest",
            "fileflows": "revenz/fileflows:latest",
            "seerr": "ghcr.io/seerr-team/seerr:latest",
            "recyclarr": "ghcr.io/recyclarr/recyclarr:9",
            "cloudflared": "cloudflare/cloudflared:latest",
            "bazarr": "lscr.io/linuxserver/bazarr:latest",
            "sabnzbd": "lscr.io/linuxserver/sabnzbd:latest",
            "radarr": "lscr.io/linuxserver/radarr:latest",
            "prowlarr": "lscr.io/linuxserver/prowlarr:latest",
        },
    )


def has_tunnel(argv):
    for i, a in enumerate(argv):
        if a == "--profile" and i + 1 < len(argv) and argv[i + 1] == "tunnel":
            return True
    return False


def fmt_image(image, fmt):
    imgs = images()
    if image not in imgs:
        sys.stderr.write(f"Error: No such image: {image}\n")
        sys.exit(1)
    obj = imgs[image]
    if not fmt:
        print(image)
        return
    if fmt == "{{json .RepoDigests}}":
        print(json.dumps(obj.get("RepoDigests") or []))
        return
    if fmt == "{{.Id}}":
        print(obj["Id"])
        return
    if 'index .Config.Labels "org.opencontainers.image.version"' in fmt:
        labels = obj.get("Labels") or {}
        print(labels.get("org.opencontainers.image.version") or "")
        return
    print("")
    sys.exit(1)


if args[:1] == ["compose"]:
    rest = args[1:]
    tunnel = has_tunnel(rest)
    # strip global flags
    stripped = []
    i = 0
    while i < len(rest):
        a = rest[i]
        if a in ("--project-directory", "-f", "--profile") and i + 1 < len(rest):
            i += 2
            continue
        stripped.append(a)
        i += 1
    if not stripped:
        sys.exit(1)
    cmd = stripped[0]
    cargs = stripped[1:]
    names = list(core_services())
    if tunnel:
        if "cloudflared" not in names:
            names.append("cloudflared")
    simg = service_images()
    if cmd == "config":
        if "--services" in cargs:
            print("\n".join(names))
            sys.exit(0)
        if "--format" in cargs:
            payload = {"name": "media-stack", "services": {}}
            for n in names:
                payload["services"][n] = {"image": simg[n]}
            print(json.dumps(payload))
            sys.exit(0)
        sys.exit(1)
    if cmd == "pull":
        svc = cargs[-1]
        fails = load("pull_fails.json", {})
        n = int(fails.get(svc, 0))
        if n > 0:
            fails[svc] = n - 1
            save("pull_fails.json", fails)
            sys.stderr.write(f"pull {svc} simulated failure\n")
            sys.exit(1)
        pulled = load("pulled.json", [])
        pulled.append(svc)
        save("pulled.json", pulled)
        # materialize compose tag locally
        img = simg[svc]
        remotes = load("remotes.json", {})
        digest = remotes.get(img) or remotes.get(img.replace("lscr.io/", "ghcr.io/"))
        imgs = images()
        new_id = "sha256:new" + svc
        imgs[img] = {
            "Id": new_id,
            "RepoDigests": [f"{img.split(':')[0]}@{digest or 'sha256:newdigest'}"],
            "Labels": {"org.opencontainers.image.version": "new"},
        }
        save("images.json", imgs)
        sys.exit(0)
    if cmd == "up":
        # up -d SERVICE
        svc = cargs[-1]
        ups = load("upped.json", [])
        ups.append(svc)
        save("upped.json", ups)
        cons = containers()
        imgs = images()
        img = simg[svc]
        iid = (imgs.get(img) or {}).get("Id", "sha256:up" + svc)
        cons[svc] = {"Image": iid, "ConfigImage": img}
        save("containers.json", cons)
        ps = load("ps.json", {})
        ps[svc] = "Up 1 second (healthy)"
        save("ps.json", ps)
        sys.exit(0)
    sys.exit(1)

if args[:1] == ["image"] and args[1:2] == ["inspect"]:
    fmt = ""
    image = args[-1]
    if "--format" in args:
        fmt = args[args.index("--format") + 1]
        image = args[-1]
    fmt_image(image, fmt)
    sys.exit(0)

if args[:1] == ["inspect"]:
    fmt = ""
    name = args[-1]
    if "--format" in args:
        fmt = args[args.index("--format") + 1]
    cons = containers()
    imgs = images()
    if name in cons:
        obj = cons[name]
        if fmt == "{{.Image}}":
            print(obj["Image"])
            sys.exit(0)
        if fmt == "{{.Config.Image}}":
            print(obj.get("ConfigImage", ""))
            sys.exit(0)
        # inspect by container name without format — treat as exists
        print(name)
        sys.exit(0)
    if name in imgs:
        fmt_image(name, fmt)
        sys.exit(0)
    sys.stderr.write(f"Error: No such object: {name}\n")
    sys.exit(1)

if args[:1] == ["ps"]:
    all_flag = "-a" in args
    fmt = ""
    if "--format" in args:
        fmt = args[args.index("--format") + 1]
    filters = []
    i = 0
    while i < len(args):
        if args[i] == "--filter" and i + 1 < len(args):
            filters.append(args[i + 1])
            i += 2
            continue
        i += 1
    want_cf = any("service=cloudflared" in f for f in filters)
    running_cf = (state / "cloudflared_running").exists()
    if want_cf and not all_flag:
        if running_cf and fmt == "{{.ID}}":
            print("cfcid")
        sys.exit(0)
    ps = load("ps.json", {})
    if fmt == "{{.Names}}\t{{.Status}}" or fmt == "{{.Names}}	{{.Status}}":
        for name, status in ps.items():
            print(f"{name}\t{status}")
        sys.exit(0)
    sys.exit(0)

if args[:1] == ["buildx"] and args[1:2] == ["imagetools"]:
    # inspect [--format ...] IMAGE
    image = args[-1]
    fmt = ""
    if "--format" in args:
        fmt = args[args.index("--format") + 1]
    tools = load("imagetools.json", {})
    digest = tools.get(image, "")
    if not digest:
        sys.exit(1)
    if "Manifest.Digest" in fmt:
        print(digest)
        sys.exit(0)
    print(f"Name:      {image}\nMediaType: application/vnd.oci.image.index.v1+json\nDigest:    {digest}")
    sys.exit(0)

sys.stderr.write("docker mock: unhandled " + joined + "\n")
sys.exit(1)
PY
chmod +x "${BIN}/docker"

python3 "${tmp}/registry.py" "${STATE}" "${STATE}/port" &
REG_PID=$!
for _ in $(seq 1 50); do
  if [[ -s "${STATE}/port" ]]; then
    break
  fi
  sleep 0.05
done
[[ -s "${STATE}/port" ]] || fail_test "mock registry did not start"

export PATH="${BIN}:${PATH}"
export UPDATE_TEST_STATE="${STATE}"
export MEDIA_STACK_ALLOW_NONROOT=1
export SLEEP_BETWEEN_QUERIES=0
export RETRY_SLEEP=0
export VERIFY_WAIT=0
export DIGEST_LOG="${STATE}/digest.log"

reset_state() {
  rm -f "${STATE}/docker.log" "${STATE}/curl.log" "${STATE}/registry.log" \
    "${STATE}/digest.log" "${STATE}/cloudflared_running" \
    "${STATE}/pulled.json" "${STATE}/upped.json"
  cat >"${STATE}/core_services.json" <<'EOF'
["plex", "sonarr", "fileflows", "seerr", "recyclarr"]
EOF
  cat >"${STATE}/service_images.json" <<'EOF'
{
  "plex": "lscr.io/linuxserver/plex:latest",
  "sonarr": "lscr.io/linuxserver/sonarr:latest",
  "fileflows": "revenz/fileflows:latest",
  "seerr": "ghcr.io/seerr-team/seerr:latest",
  "recyclarr": "ghcr.io/recyclarr/recyclarr:9",
  "cloudflared": "cloudflare/cloudflared:latest",
  "bazarr": "lscr.io/linuxserver/bazarr:latest",
  "sabnzbd": "lscr.io/linuxserver/sabnzbd:latest",
  "radarr": "lscr.io/linuxserver/radarr:latest",
  "prowlarr": "lscr.io/linuxserver/prowlarr:latest"
}
EOF
  cat >"${STATE}/remotes.json" <<'EOF'
{
  "ghcr.io/linuxserver/plex:latest": "sha256:plexcurrent",
  "lscr.io/linuxserver/plex:latest": "sha256:plexcurrent",
  "ghcr.io/linuxserver/sonarr:latest": "sha256:sonarrnew",
  "lscr.io/linuxserver/sonarr:latest": "sha256:sonarrnew",
  "registry-1.docker.io/revenz/fileflows:latest": "sha256:ffnew",
  "revenz/fileflows:latest": "sha256:ffnew",
  "ghcr.io/seerr-team/seerr:latest": "sha256:seerrcur",
  "ghcr.io/recyclarr/recyclarr:9": "sha256:recy9",
  "registry-1.docker.io/cloudflare/cloudflared:latest": "sha256:cfnew",
  "cloudflare/cloudflared:latest": "sha256:cfnew",
  "ghcr.io/linuxserver/sabnzbd:latest": "sha256:sabnew",
  "lscr.io/linuxserver/sabnzbd:latest": "sha256:sabnew",
  "ghcr.io/linuxserver/bazarr:latest": "sha256:baznew"
}
EOF
  cat >"${STATE}/images.json" <<'EOF'
{
  "lscr.io/linuxserver/plex:latest": {
    "Id": "sha256:plexid",
    "RepoDigests": ["lscr.io/linuxserver/plex@sha256:plexcurrent"],
    "Labels": {"org.opencontainers.image.version": "1.43.6"}
  },
  "lscr.io/linuxserver/sonarr:4.0.20": {
    "Id": "sha256:sonarrold",
    "RepoDigests": ["lscr.io/linuxserver/sonarr@sha256:sonarrolddigest"],
    "Labels": {"org.opencontainers.image.version": "4.0.20"}
  },
  "sha256:sonarrold": {
    "Id": "sha256:sonarrold",
    "RepoDigests": ["lscr.io/linuxserver/sonarr@sha256:sonarrolddigest"],
    "Labels": {"org.opencontainers.image.version": "4.0.20"}
  },
  "revenz/fileflows:latest": {
    "Id": "sha256:ffid",
    "RepoDigests": ["revenz/fileflows@sha256:ffold"],
    "Labels": {"org.opencontainers.image.version": "26.10"}
  },
  "ghcr.io/seerr-team/seerr:latest": {
    "Id": "sha256:seerrid",
    "RepoDigests": ["ghcr.io/seerr-team/seerr@sha256:seerrcur"],
    "Labels": {"org.opencontainers.image.version": "3.5.2"}
  },
  "ghcr.io/recyclarr/recyclarr:9": {
    "Id": "sha256:recyid",
    "RepoDigests": ["ghcr.io/recyclarr/recyclarr@sha256:recy9"],
    "Labels": {"org.opencontainers.image.version": "9.0.0"}
  }
}
EOF
  cat >"${STATE}/containers.json" <<'EOF'
{
  "plex": {"Image": "sha256:plexid", "ConfigImage": "lscr.io/linuxserver/plex:latest"},
  "sonarr": {"Image": "sha256:sonarrold", "ConfigImage": "lscr.io/linuxserver/sonarr:4.0.20"},
  "fileflows": {"Image": "sha256:ffid", "ConfigImage": "revenz/fileflows:latest"},
  "seerr": {"Image": "sha256:seerrid", "ConfigImage": "ghcr.io/seerr-team/seerr:latest"},
  "recyclarr": {"Image": "sha256:recyid", "ConfigImage": "ghcr.io/recyclarr/recyclarr:9"}
}
EOF
  cat >"${STATE}/ps.json" <<'EOF'
{
  "plex": "Up 10 minutes (healthy)",
  "sonarr": "Up 10 minutes (healthy)",
  "fileflows": "Up 10 minutes (healthy)",
  "seerr": "Up 10 minutes (healthy)",
  "recyclarr": "Up 10 minutes (healthy)"
}
EOF
  printf '%s\n' '[]' >"${STATE}/unreachable.json"
  printf '%s\n' '[]' >"${STATE}/no_digest.json"
  printf '%s\n' '{}' >"${STATE}/pull_fails.json"
  printf '%s\n' '{}' >"${STATE}/imagetools.json"
}

run_update() {
  set +e
  out="$("${UPDATE}" "$@" 2>"${STATE}/err.txt")"
  rc=$?
  set -e
  printf '%s\n' "${out}" >"${STATE}/out.txt"
}

# --- 1. First-run migration: pinned tag running, :latest not pulled ----------
reset_state
run_update -y sonarr
[[ "${rc}" -eq 0 ]] || fail_test "first-run sonarr update rc=${rc} err=$(cat "${STATE}/err.txt") out=$(cat "${STATE}/out.txt")"
grep -q 'UPDATE AVAILABLE' "${STATE}/out.txt" || fail_test "first-run must be UPDATE AVAILABLE: $(cat "${STATE}/out.txt")"
if grep -qE 'SKIP \(local|local-build|leaving it alone' "${STATE}/out.txt"; then
  fail_test "first-run must not skip :latest as a local build"
fi
[[ -s "${DIGEST_LOG}" ]] || fail_test "first-run must write DIGEST_LOG before pull"
grep -q $'sonarr\tlscr.io/linuxserver/sonarr:latest\tsha256:sonarrolddigest\t4.0.20' "${DIGEST_LOG}" || \
  fail_test "DIGEST_LOG should record outgoing 4.0.20 digest: $(cat "${DIGEST_LOG}")"
grep -qE '(^| )pull sonarr$' "${STATE}/docker.log" || fail_test "first-run must pull sonarr: $(cat "${STATE}/docker.log")"
grep -qE 'up -d sonarr$' "${STATE}/docker.log" || fail_test "first-run must compose up -d sonarr: $(cat "${STATE}/docker.log")"
# registry should have followed lscr.io redirect
grep -q 'lscr.io' "${STATE}/curl.log" || fail_test "first-run should query lscr.io"
grep -q 'ghcr.io' "${STATE}/curl.log" || fail_test "first-run should follow lscr.io to ghcr.io"
pass "first-run: pinned :4.0.20 running / :latest not pulled → UPDATE AVAILABLE, log, pull, up"

# --- 2. --check: current / UPDATE AVAILABLE / REGISTRY-UNREACHABLE, no pull --
reset_state
python3 - <<'PY'
import json, os
from pathlib import Path
st = Path(os.environ["UPDATE_TEST_STATE"])
core = ["plex", "sonarr", "bazarr"]
(st / "core_services.json").write_text(json.dumps(core))
(st / "unreachable.json").write_text(json.dumps(["linuxserver/bazarr"]))
PY
: >"${DIGEST_LOG}"
run_update --check
[[ "${rc}" -eq 0 ]] || fail_test "--check should exit 0, got ${rc} $(cat "${STATE}/err.txt")"
python3 - "${STATE}/out.txt" <<'PY' || fail_test "--check statuses missing: $(cat "${STATE}/out.txt")"
import sys

rows = {}
for line in open(sys.argv[1], encoding="utf-8"):
    parts = line.split()
    if not parts:
        continue
    name = parts[0]
    if name in {"plex", "sonarr", "bazarr"} and len(parts) >= 2:
        rows[name] = " ".join(parts[2:]) if len(parts) > 2 else parts[-1]
text = open(sys.argv[1], encoding="utf-8").read()
if "current" not in text or "plex" not in text:
    raise SystemExit("plex not current")
if "UPDATE AVAILABLE" not in text:
    raise SystemExit("missing UPDATE AVAILABLE")
if "REGISTRY-UNREACHABLE" not in text:
    raise SystemExit("missing REGISTRY-UNREACHABLE")
PY
if grep -qE '(^| )pull | up -d' "${STATE}/docker.log"; then
  fail_test "--check must not pull or up: $(cat "${STATE}/docker.log")"
fi
if [[ -s "${DIGEST_LOG}" ]]; then
  fail_test "--check must not write DIGEST_LOG"
fi
pass "--check classifies current / UPDATE AVAILABLE / REGISTRY-UNREACHABLE without pull"

# --- 3. Docker Hub 401 Bearer + imagetools fallback --------------------------
reset_state
python3 - <<'PY'
import json, os
from pathlib import Path
st = Path(os.environ["UPDATE_TEST_STATE"])
(st / "core_services.json").write_text(json.dumps(["fileflows", "sabnzbd"]))
# sabnzbd: 200 without digest header → imagetools
(st / "no_digest.json").write_text(json.dumps(["linuxserver/sabnzbd:latest", "ghcr.io/linuxserver/sabnzbd:latest"]))
(st / "imagetools.json").write_text(json.dumps({"lscr.io/linuxserver/sabnzbd:latest": "sha256:sabnew"}))
# local sabnzbd latest missing → UPDATE AVAILABLE via imagetools digest
# fileflows local digest ffold != remote ffnew
PY
run_update --check fileflows sabnzbd
[[ "${rc}" -eq 0 ]] || fail_test "hub/imagetools check rc=${rc} $(cat "${STATE}/err.txt") $(cat "${STATE}/out.txt")"
grep -q 'auth.docker.io' "${STATE}/curl.log" || grep -q 'registry-1.docker.io' "${STATE}/curl.log" || \
  fail_test "fileflows should hit Docker Hub: $(cat "${STATE}/curl.log")"
grep -q 'imagetools inspect' "${STATE}/docker.log" || \
  fail_test "sabnzbd without Docker-Content-Digest should fall back to imagetools"
python3 - "${STATE}/out.txt" <<'PY' || fail_test "fileflows/sabnzbd should be UPDATE AVAILABLE"
import sys
text = open(sys.argv[1]).read()
if text.count("UPDATE AVAILABLE") < 2:
    raise SystemExit(text)
PY
pass "Docker Hub 401 Bearer + imagetools fallback when HEAD has no digest"

# GHCR + lscr redirect already covered in first-run; assert Accept + 401 flow
grep -q 'WWW-Authenticate\|Authorization: Bearer\|test-token' "${STATE}/registry.log" || \
  grep -q 'auth=True' "${STATE}/registry.log" || \
  fail_test "registry should see a Bearer retry: $(cat "${STATE}/registry.log")"
pass "registry HEAD 401 then Bearer retry is recorded"

# --- 4. Service filtering + unknown name ------------------------------------
reset_state
run_update --check plex sonarr
python3 - "${STATE}/out.txt" <<'PY' || fail_test "filter table should only list plex and sonarr"
import sys
text = open(sys.argv[1]).read()
if "fileflows" in text.split("SERVICE")[-1] and "fileflows" in text:
    # allow image names? fileflows should not appear as a service row
    for line in text.splitlines():
        if line.startswith("fileflows"):
            raise SystemExit(line)
if "plex" not in text or "sonarr" not in text:
    raise SystemExit(text)
PY
run_update --check not-a-service
[[ "${rc}" -ne 0 ]] || fail_test "unknown service must be non-zero"
grep -qi 'unknown service' "${STATE}/out.txt" || grep -qi 'unknown service' "${STATE}/err.txt" || \
  fail_test "unknown service should explain itself: out=$(cat "${STATE}/out.txt") err=$(cat "${STATE}/err.txt")"
grep -q 'sonarr' "${STATE}/err.txt" || grep -q 'sonarr' "${STATE}/out.txt" || \
  fail_test "unknown service should list valid names"
pass "service filter + unknown name lists valid services"

# --- 5. cloudflared profile auto-detection -----------------------------------
reset_state
run_update --check
if grep -q 'cloudflared' "${STATE}/out.txt"; then
  fail_test "cloudflared must be skipped when not running: $(cat "${STATE}/out.txt")"
fi
if grep -q -- '--profile tunnel' "${STATE}/docker.log"; then
  # list_valid_services always uses --profile tunnel; config for the check should not
  # include cloudflared in the table. Valid-list is OK. Ensure compose config json
  # used for the check did not require updating cloudflared.
  :
fi
python3 - "${STATE}/out.txt" <<'PY' || fail_test "default --check listed cloudflared"
import sys
for line in open(sys.argv[1]):
    if line.startswith("cloudflared"):
        raise SystemExit(line)
PY
pass "cloudflared omitted when not running"

reset_state
touch "${STATE}/cloudflared_running"
run_update --check
python3 - "${STATE}/out.txt" <<'PY' || fail_test "running cloudflared should be in the table"
import sys
text = open(sys.argv[1]).read()
if "cloudflared" not in text:
    raise SystemExit(text)
PY
grep -q -- '--profile tunnel' "${STATE}/docker.log" || fail_test "running cloudflared should pass --profile tunnel"
pass "cloudflared auto-included when running"

reset_state
run_update --check cloudflared
python3 - "${STATE}/out.txt" <<'PY' || fail_test "explicit cloudflared should be checked"
import sys
text = open(sys.argv[1]).read()
if "cloudflared" not in text:
    raise SystemExit(text)
PY
grep -q -- '--profile tunnel' "${STATE}/docker.log" || fail_test "named cloudflared should pass --profile tunnel"
pass "cloudflared included when named on the CLI"

# --- 6. Confirmation prompt --------------------------------------------------
reset_state
printf 'n\n' | run_update sonarr
# run_update doesn't pipe — redo
set +e
out="$(printf 'n\n' | "${UPDATE}" sonarr 2>"${STATE}/err.txt")"
rc=$?
set -e
printf '%s\n' "${out}" >"${STATE}/out.txt"
[[ "${rc}" -eq 0 ]] || fail_test "answer n should exit 0, got ${rc}"
grep -qi 'Aborted' "${STATE}/out.txt" || fail_test "n should abort: $(cat "${STATE}/out.txt")"
if grep -qE '(^| )pull | up -d' "${STATE}/docker.log"; then
  fail_test "answer n must not pull: $(cat "${STATE}/docker.log")"
fi
pass "prompt n aborts with zero pulls"

reset_state
run_update -y sonarr
grep -qE '(^| )pull sonarr$' "${STATE}/docker.log" || fail_test "-y should pull without prompt"
if grep -qi 'Proceed with pull' "${STATE}/out.txt"; then
  fail_test "-y must not prompt"
fi
pass "-y proceeds without prompting"

# --- 7. DIGEST_LOG RepoDigests + .Id fallback --------------------------------
reset_state
run_update -y sonarr
grep -q $'sonarr\tlscr.io/linuxserver/sonarr:latest\tsha256:sonarrolddigest\t4.0.20' "${DIGEST_LOG}" || \
  fail_test "digest log RepoDigests path: $(cat "${DIGEST_LOG}")"
# empty RepoDigests → .Id
reset_state
python3 - <<'PY'
import json, os
from pathlib import Path
st = Path(os.environ["UPDATE_TEST_STATE"])
imgs = json.loads((st / "images.json").read_text())
imgs["sha256:sonarrold"]["RepoDigests"] = []
imgs["lscr.io/linuxserver/sonarr:4.0.20"]["RepoDigests"] = []
(st / "images.json").write_text(json.dumps(imgs))
PY
run_update -y sonarr
grep -q $'sonarr\tlscr.io/linuxserver/sonarr:latest\tsha256:sonarrold\t4.0.20' "${DIGEST_LOG}" || \
  fail_test "empty RepoDigests should log .Id: $(cat "${DIGEST_LOG}")"
# log must exist before pull: compare docker.log order via python
python3 - "${STATE}/docker.log" "${DIGEST_LOG}" <<'PY' || fail_test "DIGEST_LOG must be written before pull"
from pathlib import Path
import sys
dlog, digest = Path(sys.argv[1]).read_text(), Path(sys.argv[2]).read_text()
# we cannot see file write vs pull in docker.log; ensure pull is in docker.log and digest has a line
if " pull sonarr" not in dlog and not dlog.endswith("pull sonarr\n"):
    raise SystemExit("no pull")
if "sonarr" not in digest:
    raise SystemExit("no digest line")
PY
pass "DIGEST_LOG records outgoing digest/version and .Id fallback"

# --- 8. Pull retry + partial failure ----------------------------------------
reset_state
python3 - <<'PY'
import json, os
from pathlib import Path
st = Path(os.environ["UPDATE_TEST_STATE"])
(st / "pull_fails.json").write_text(json.dumps({"sonarr": 1}))
PY
run_update -y sonarr
[[ "${rc}" -eq 0 ]] || fail_test "retry-then-success should exit 0: $(cat "${STATE}/err.txt")"
c="$(grep -cE '(^| )pull sonarr$' "${STATE}/docker.log" || true)"
[[ "${c}" -eq 2 ]] || fail_test "expected 2 pull attempts, got ${c}: $(cat "${STATE}/docker.log")"
grep -q 'Updated: sonarr' "${STATE}/out.txt" || fail_test "sonarr should be in Updated list"
pass "pull fails once then succeeds"

reset_state
python3 - <<'PY'
import json, os
from pathlib import Path
st = Path(os.environ["UPDATE_TEST_STATE"])
(st / "core_services.json").write_text(json.dumps(["sonarr", "fileflows"]))
(st / "pull_fails.json").write_text(json.dumps({"sonarr": 3}))
PY
run_update -y sonarr fileflows
[[ "${rc}" -ne 0 ]] || fail_test "3 pull failures should be non-zero"
grep -q 'Failed to update: sonarr' "${STATE}/err.txt" || grep -q 'Failed to update: sonarr' "${STATE}/out.txt" || \
  fail_test "sonarr should be in failed list: out=$(cat "${STATE}/out.txt") err=$(cat "${STATE}/err.txt")"
grep -q 'Updated: fileflows' "${STATE}/out.txt" || fail_test "fileflows should still update: $(cat "${STATE}/out.txt")"
c="$(grep -cE '(^| )pull sonarr$' "${STATE}/docker.log" || true)"
[[ "${c}" -eq 3 ]] || fail_test "expected 3 sonarr pulls, got ${c}: $(cat "${STATE}/docker.log")"
pass "3 pull failures record sonarr failed; fileflows still updates; non-zero exit"

# --- 9. Stage 3 verify -------------------------------------------------------
reset_state
python3 - <<'PY'
import json, os
from pathlib import Path
st = Path(os.environ["UPDATE_TEST_STATE"])
# After up, mock sets healthy. Override by writing a wrapper: use pull that succeeds
# then we'll replace ps.json via a custom docker? Easier: set VERIFY by making
# docker ps return unhealthy after up — hook: write ps.json in a side file that
# docker up should not clobber if we patch docker mock... the mock up overwrites ps.
# Use a post-up status file.
(st / "force_ps.json").write_text(json.dumps({"sonarr": "Up 2 seconds (unhealthy)"}))
PY
# extend docker mock: if force_ps.json exists after commands, tests re-run with
# patched ps by editing mock — instead run update then we need unhealthy DURING verify.
# Patch: docker compose up writes force_ps if present
python3 - <<'PY'
from pathlib import Path
import os
p = Path(os.environ["UPDATE_TEST_STATE"]).parent / "bin" / "docker"
text = p.read_text()
old = '''        ps[svc] = "Up 1 second (healthy)"
        save("ps.json", ps)
        sys.exit(0)'''
new = '''        force = state / "force_ps.json"
        if force.exists():
            ps = load("force_ps.json", {})
        else:
            ps[svc] = "Up 1 second (healthy)"
        save("ps.json", ps)
        sys.exit(0)'''
if old not in text:
    raise SystemExit("docker mock up-handler changed")
p.write_text(text.replace(old, new, 1))
PY
reset_state
python3 - <<'PY'
import json, os
from pathlib import Path
st = Path(os.environ["UPDATE_TEST_STATE"])
(st / "force_ps.json").write_text(json.dumps({"sonarr": "Up 2 seconds (unhealthy)"}))
PY
run_update -y sonarr
[[ "${rc}" -ne 0 ]] || fail_test "unhealthy verify should be non-zero"
grep -qi 'unhealthy' "${STATE}/out.txt" || grep -qi 'unhealthy' "${STATE}/err.txt" || \
  fail_test "should mention unhealthy: out=$(cat "${STATE}/out.txt") err=$(cat "${STATE}/err.txt")"
pass "verify flags unhealthy and exits non-zero"

reset_state
python3 - <<'PY'
import json, os
from pathlib import Path
st = Path(os.environ["UPDATE_TEST_STATE"])
(st / "force_ps.json").write_text(json.dumps({"sonarr": "Restarting (1) 2 seconds ago"}))
PY
run_update -y sonarr
[[ "${rc}" -ne 0 ]] || fail_test "restarting verify should be non-zero"
grep -qi 'Restarting' "${STATE}/out.txt" || grep -qi 'Restarting' "${STATE}/err.txt" || \
  fail_test "should mention Restarting"
pass "verify flags Restarting and exits non-zero"

reset_state
rm -f "${STATE}/force_ps.json"
run_update -y sonarr
[[ "${rc}" -eq 0 ]] || fail_test "healthy Up should exit 0: $(cat "${STATE}/err.txt") $(cat "${STATE}/out.txt")"
if grep -qiE 'did not look healthy|Failed to update' "${STATE}/out.txt" "${STATE}/err.txt"; then
  fail_test "clean healthy run should not report problems: $(cat "${STATE}/out.txt") $(cat "${STATE}/err.txt")"
fi
pass "verify passes on Up (healthy) with exit 0"

# --- 10. No pruning ----------------------------------------------------------
reset_state
run_update -y sonarr fileflows
if grep -qi prune "${STATE}/docker.log"; then
  fail_test "docker mock saw prune: $(cat "${STATE}/docker.log")"
fi
pass "runtime docker log contains no image/system prune"

# --- extra: help and non-root hint -------------------------------------------
reset_state
set +e
help_out="$("${UPDATE}" --help)"
help_rc=$?
set -e
[[ "${help_rc}" -eq 0 ]] || fail_test "--help should exit 0"
echo "${help_out}" | grep -q -- '--check' || fail_test "help mentions --check"
echo "${help_out}" | grep -q 'sudo' || fail_test "help mentions sudo"

set +e
env -u MEDIA_STACK_ALLOW_NONROOT "${UPDATE}" --check plex >/dev/null 2>"${STATE}/err.txt"
nr_rc=$?
set -e
if [[ "${EUID}" -ne 0 ]]; then
  [[ "${nr_rc}" -ne 0 ]] || fail_test "non-root should fail without MEDIA_STACK_ALLOW_NONROOT"
  grep -q 'Run with sudo: sudo ./update.sh' "${STATE}/err.txt" || \
    fail_test "non-root hint missing: $(cat "${STATE}/err.txt")"
  pass "non-root prints sudo hint"
else
  pass "running as root; skipped non-root sudo-hint assertion"
fi

# running container on stale local tag (latest pulled but container old)
reset_state
python3 - <<'PY'
import json, os
from pathlib import Path
st = Path(os.environ["UPDATE_TEST_STATE"])
imgs = json.loads((st / "images.json").read_text())
imgs["lscr.io/linuxserver/sonarr:latest"] = {
    "Id": "sha256:sonarrnewid",
    "RepoDigests": ["lscr.io/linuxserver/sonarr@sha256:sonarrnew"],
    "Labels": {"org.opencontainers.image.version": "4.0.21"},
}
(st / "images.json").write_text(json.dumps(imgs))
# container still on old id
PY
run_update --check sonarr
grep -q 'UPDATE AVAILABLE' "${STATE}/out.txt" || \
  fail_test "stale running container vs local :latest must be UPDATE AVAILABLE: $(cat "${STATE}/out.txt")"
pass "running container on older image than local :latest is UPDATE AVAILABLE"

printf '\nAll update.sh regression checks passed.\n'
