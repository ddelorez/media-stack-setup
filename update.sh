#!/usr/bin/env bash
# Three-stage container update for the media-stack compose project:
#   1. CHECK  — compare local image + running container to the registry digest
#   2. UPDATE — log the outgoing digest, pull, then compose up -d
#   3. VERIFY — look for unhealthy / restarting / not-Up containers
#
# Never prunes images. Rollback data is appended to DIGEST_LOG before each pull.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE_FILE="${ROOT}/compose.yaml"
PROJECT_NAME="media-stack"

DIGEST_LOG="${DIGEST_LOG:-/var/log/media-stack/image-digest-history.log}"
SLEEP_BETWEEN_QUERIES="${SLEEP_BETWEEN_QUERIES:-3}"
RETRY_SLEEP="${RETRY_SLEEP:-30}"
VERIFY_WAIT="${VERIFY_WAIT:-10}"
PULL_ATTEMPTS="${PULL_ATTEMPTS:-3}"

# Tests set MEDIA_STACK_ALLOW_NONROOT=1 so this can run without sudo.
# Production always needs root (digest log under /var/log, compose as the stack).

CHECK_ONLY=0
ASSUME_YES=0
INCLUDE_TUNNEL=0
USER_NAMED_CLOUDFLARED=0
declare -a REQUESTED_SERVICES=()
declare -a SELECTED_SERVICES=()
declare -a OUTDATED_SERVICES=()
declare -a CURRENT_SERVICES=()
declare -a UNREACHABLE_SERVICES=()
declare -a UPDATED_SERVICES=()
declare -a FAILED_SERVICES=()
declare -a VERIFY_PROBLEMS=()

usage() {
  cat <<'EOF'
Update media-stack containers (check registry digests, pull, recreate).

Usage:
  sudo ./update.sh [--check] [-y|--yes] [service ...]
  sudo ./update.sh -h|--help

  --check          Stage 1 only: print current / UPDATE AVAILABLE / REGISTRY-UNREACHABLE.
                   Does not pull, does not write the digest log, does not start anything.
  -y, --yes        Skip the "Proceed with pull + up -d ...?" prompt.
  service ...      Only these compose services (default: every core service).
                   Valid names are listed if you mistype one.

Examples:
  sudo ./update.sh --check
  sudo ./update.sh
  sudo ./update.sh -y
  sudo ./update.sh -y sonarr radarr

cloudflared (optional tunnel profile):
  A plain ./update.sh includes cloudflared only if that container is already
  running. Name it on the command line to check/update it when it is stopped
  (that can start an unconfigured tunnel — only do this if you meant to).

Rollback:
  Before each pull, the running container's image digest and OCI version are
  appended to /var/log/media-stack/image-digest-history.log
  (override with DIGEST_LOG). Images are never pruned.

This script must be run with sudo.
EOF
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

warn() {
  printf 'WARNING: %s\n' "$*" >&2
}

info() {
  printf '%s\n' "$*"
}

need_root() {
  if [[ -n "${MEDIA_STACK_ALLOW_NONROOT:-}" ]]; then
    return 0
  fi
  if [[ "${EUID}" -ne 0 ]]; then
    printf 'Run with sudo: sudo ./update.sh %s\n' "$*" >&2
    exit 1
  fi
}

compose() {
  local -a cmd=(docker compose --project-directory "${ROOT}" -f "${COMPOSE_FILE}")
  if ((INCLUDE_TUNNEL)); then
    cmd+=(--profile tunnel)
  fi
  "${cmd[@]}" "$@"
}

# Valid names include cloudflared even when the tunnel profile is off.
list_valid_services() {
  docker compose --project-directory "${ROOT}" -f "${COMPOSE_FILE}" \
    --profile tunnel config --services
}

cloudflared_is_running() {
  local ids
  ids="$(docker ps --filter "label=com.docker.compose.project=${PROJECT_NAME}" \
    --filter "label=com.docker.compose.service=cloudflared" \
    --format '{{.ID}}' 2>/dev/null || true)"
  [[ -n "${ids}" ]]
}

# Split "registry/repo:tag" (Docker Hub official images, ghcr, lscr, …).
# Prints: registry<TAB>repository<TAB>tag
parse_image_ref() {
  local image="$1"
  local registry repo tag rest
  tag="latest"
  if [[ "${image}" == *@* ]]; then
    image="${image%%@*}"
  fi
  if [[ "${image}" == *:* ]] && [[ "${image##*:}" != */* ]]; then
    tag="${image##*:}"
    image="${image%:*}"
  fi
  if [[ "${image}" == *"/"* ]]; then
    rest="${image%%/*}"
    if [[ "${rest}" == *.* || "${rest}" == *:* || "${rest}" == "localhost" ]]; then
      registry="${rest}"
      repo="${image#*/}"
    else
      registry="registry-1.docker.io"
      repo="${image}"
    fi
  else
    registry="registry-1.docker.io"
    repo="library/${image}"
  fi
  if [[ "${registry}" == "docker.io" ]]; then
    registry="registry-1.docker.io"
  fi
  printf '%s\t%s\t%s\n' "${registry}" "${repo}" "${tag}"
}

header_value() {
  local headers="$1"
  local name="$2"
  HEADERS="${headers}" NAME="${name}" python3 - <<'PY'
import os
headers = os.environ.get("HEADERS", "")
want = os.environ.get("NAME", "").lower()
for raw in headers.splitlines():
    line = raw.rstrip("\r")
    if ":" not in line:
        continue
    key, value = line.split(":", 1)
    if key.strip().lower() == want:
        print(value.strip())
        break
PY
}

http_status_from_headers() {
  local headers="$1"
  printf '%s\n' "${headers}" | awk '
    /^HTTP\//{ code=$2 }
    END { if (code != "") print code; else print "000" }
  '
}

fetch_bearer_token() {
  local www="$1"
  local repo="$2"
  local parsed token_url token body
  parsed="$(WWW_AUTH="${www}" REPO="${repo}" python3 - <<'PY'
import os, re, urllib.parse
text = os.environ.get("WWW_AUTH", "")
repo = os.environ.get("REPO", "")
# Drop the scheme word (Bearer)
text = re.sub(r"^\s*Bearer\s+", "", text, flags=re.I)
pairs = {}
for m in re.finditer(r'([A-Za-z0-9_-]+)=("([^"]*)"|([^\s,]+))', text):
    pairs[m.group(1).lower()] = m.group(3) if m.group(3) is not None and m.group(2).startswith('"') else (m.group(4) or "")
realm = pairs.get("realm", "")
service = pairs.get("service", "")
scope = pairs.get("scope") or (f"repository:{repo}:pull" if repo else "")
if not realm:
    raise SystemExit(1)
q = []
if service:
    q.append("service=" + urllib.parse.quote(service))
if scope:
    q.append("scope=" + urllib.parse.quote(scope, safe=":"))
sep = "&" if "?" in realm else "?"
url = realm + (sep + "&".join(q) if q else "")
print(url)
PY
)" || return 1

  token_url="${parsed}"
  body="$(curl -sS --max-time 30 "${token_url}" 2>/dev/null || true)"
  token="$(TOKEN_JSON="${body}" python3 - <<'PY'
import json, os, sys
raw = os.environ.get("TOKEN_JSON", "")
try:
    data = json.loads(raw) if raw else {}
except json.JSONDecodeError:
    sys.exit(1)
token = data.get("token") or data.get("access_token") or ""
if not token:
    sys.exit(1)
print(token)
PY
)" || return 1
  printf '%s' "${token}"
}

# HEAD (then GET) /v2/<repo>/manifests/<tag> and read Docker-Content-Digest.
# Handles Docker Hub, GHCR, lscr.io → ghcr.io redirects, and 401 Bearer auth.
# Does not send Authorization to a different host than the one that issued 401.
registry_digest_via_http() {
  local image="$1"
  local registry repo tag
  local parsed url host
  parsed="$(parse_image_ref "${image}")"
  IFS=$'\t' read -r registry repo tag <<<"${parsed}"
  url="https://${registry}/v2/${repo}/manifests/${tag}"
  host="${registry}"

  local accept
  accept="application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.manifest.v1+json, */*"

  local auth="" method headers status location www digest new_host
  method="HEAD"
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
    local -a curl_args=(-sS -D - -o /dev/null --max-time 30 -X "${method}"
      -H "Accept: ${accept}")
    if [[ -n "${auth}" ]]; then
      curl_args+=(-H "Authorization: Bearer ${auth}")
    fi
    headers="$(curl "${curl_args[@]}" "${url}" 2>/dev/null || true)"
    if [[ -z "${headers}" ]]; then
      if [[ "${method}" == "HEAD" ]]; then
        method="GET"
        continue
      fi
      return 1
    fi
    status="$(http_status_from_headers "${headers}")"
    location="$(header_value "${headers}" "Location")"
    www="$(header_value "${headers}" "WWW-Authenticate")"
    digest="$(header_value "${headers}" "Docker-Content-Digest")"

    case "${status}" in
      301|302|303|307|308)
        if [[ -z "${location}" ]]; then
          return 1
        fi
        if [[ "${location}" != https://* && "${location}" != http://* ]]; then
          if [[ "${location}" == /* ]]; then
            location="https://${host}${location}"
          else
            location="https://${host}/${location}"
          fi
        fi
        new_host="$(printf '%s' "${location}" | python3 -c 'import sys,urllib.parse; print(urllib.parse.urlparse(sys.stdin.read().strip()).netloc)')"
        if [[ "${new_host}" != "${host}" ]]; then
          auth=""
        fi
        host="${new_host}"
        url="${location}"
        method="HEAD"
        continue
        ;;
      401)
        if [[ -z "${www}" ]]; then
          return 1
        fi
        auth="$(fetch_bearer_token "${www}" "${repo}")" || return 1
        # Retry the same URL with the token (do not follow a different host with this token).
        continue
        ;;
      200|201|202)
        if [[ -n "${digest}" ]]; then
          printf '%s' "${digest}"
          return 0
        fi
        if [[ "${method}" == "HEAD" ]]; then
          method="GET"
          continue
        fi
        return 1
        ;;
      404|405)
        if [[ "${method}" == "HEAD" ]]; then
          method="GET"
          continue
        fi
        return 1
        ;;
      *)
        if [[ "${method}" == "HEAD" && "${status}" != "000" ]]; then
          method="GET"
          continue
        fi
        return 1
        ;;
    esac
  done
  return 1
}

registry_digest_via_imagetools() {
  local image="$1"
  local out digest
  out="$(docker buildx imagetools inspect --format '{{.Manifest.Digest}}' "${image}" 2>/dev/null || true)"
  if [[ -z "${out}" || "${out}" == "<no value>" ]]; then
    out="$(docker buildx imagetools inspect "${image}" 2>/dev/null || true)"
    digest="$(printf '%s\n' "${out}" | awk 'tolower($1)=="digest:" { print $2; exit }')"
  else
    digest="${out}"
  fi
  if [[ -n "${digest}" && "${digest}" == sha256:* ]]; then
    printf '%s' "${digest}"
    return 0
  fi
  return 1
}

remote_digest() {
  local image="$1"
  local digest=""
  digest="$(registry_digest_via_http "${image}" || true)"
  if [[ -z "${digest}" ]]; then
    digest="$(registry_digest_via_imagetools "${image}" || true)"
  fi
  if [[ -z "${digest}" ]]; then
    return 1
  fi
  printf '%s' "${digest}"
}

normalize_digest() {
  local raw="$1"
  if [[ "${raw}" == *@sha256:* ]]; then
    printf '%s' "${raw##*@}"
  elif [[ "${raw}" == sha256:* ]]; then
    printf '%s' "${raw}"
  else
    printf '%s' "${raw}"
  fi
}

local_tag_exists() {
  local image="$1"
  docker image inspect "${image}" >/dev/null 2>&1
}

local_repo_digests() {
  local image="$1"
  docker image inspect --format '{{json .RepoDigests}}' "${image}" 2>/dev/null || printf '[]'
}

local_image_id() {
  local image="$1"
  docker image inspect --format '{{.Id}}' "${image}" 2>/dev/null || true
}

container_exists() {
  local name="$1"
  docker inspect "${name}" >/dev/null 2>&1
}

container_image_id() {
  local name="$1"
  docker inspect --format '{{.Image}}' "${name}" 2>/dev/null || true
}

image_label_version() {
  local ref="$1"
  local ver
  ver="$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.version"}}' "${ref}" 2>/dev/null || true)"
  if [[ -z "${ver}" ]]; then
    printf '-'
  else
    printf '%s' "${ver}"
  fi
}

image_rollback_digest() {
  local ref="$1"
  local json first
  json="$(docker image inspect --format '{{json .RepoDigests}}' "${ref}" 2>/dev/null || printf '[]')"
  first="$(DIGESTS_JSON="${json}" python3 - <<'PY'
import json, os
raw = os.environ.get("DIGESTS_JSON", "[]")
try:
    data = json.loads(raw)
except json.JSONDecodeError:
    data = []
if data:
    print(data[0])
PY
)"
  if [[ -n "${first}" ]]; then
    printf '%s' "$(normalize_digest "${first}")"
    return 0
  fi
  docker image inspect --format '{{.Id}}' "${ref}" 2>/dev/null || true
}

# First digest in RepoDigests, normalized to sha256:…
primary_local_digest() {
  local image="$1"
  local json
  json="$(local_repo_digests "${image}")"
  DIGESTS_JSON="${json}" python3 - <<'PY'
import json, os
raw = os.environ.get("DIGESTS_JSON", "[]")
try:
    data = json.loads(raw)
except json.JSONDecodeError:
    data = []
if not data:
    raise SystemExit(1)
ref = data[0]
print(ref.split("@", 1)[-1] if "@" in ref else ref)
PY
}

selected_service_images() {
  local json="$1"
  shift
  SERVICES_JSON="${json}" python3 - "$@" <<'PY'
import json, os, sys
data = json.loads(os.environ["SERVICES_JSON"])
services = data.get("services") or {}
want = sys.argv[1:]
names = want if want else sorted(services)
for name in names:
    svc = services.get(name) or {}
    image = svc.get("image") or ""
    print(f"{name}\t{image}")
PY
}

# Classify one service. Prints: current | UPDATE AVAILABLE | REGISTRY-UNREACHABLE
# Critical first-run case: compose tag (e.g. :latest) is not pulled yet, but an
# older pinned image is still running → UPDATE AVAILABLE (not a "local build").
classify_service() {
  local service="$1"
  local image="$2"
  local remote="" local_d="" running_id="" tag_id=""

  if ! remote="$(remote_digest "${image}")"; then
    printf 'REGISTRY-UNREACHABLE'
    return 0
  fi
  remote="$(normalize_digest "${remote}")"

  if ! local_tag_exists "${image}"; then
    # Tag from compose.yaml has not been pulled yet (typical after switching
    # sonarr:4.0.20 → sonarr:latest). That is an update, not a skip.
    printf 'UPDATE AVAILABLE'
    return 0
  fi

  tag_id="$(local_image_id "${image}")"
  if container_exists "${service}"; then
    running_id="$(container_image_id "${service}")"
    if [[ -n "${running_id}" && -n "${tag_id}" && "${running_id}" != "${tag_id}" ]]; then
      printf 'UPDATE AVAILABLE'
      return 0
    fi
  fi

  local_d="$(primary_local_digest "${image}" || true)"
  if [[ -n "${local_d}" ]]; then
    local_d="$(normalize_digest "${local_d}")"
    if [[ "${local_d}" != "${remote}" ]]; then
      printf 'UPDATE AVAILABLE'
      return 0
    fi
    printf 'current'
    return 0
  fi

  # Image exists locally but has no RepoDigest (local build / load).
  info "  note: ${service} has no registry digest locally (not a Hub/GHCR pull); leaving it alone" >&2
  printf 'current'
}

sleep_query_gap() {
  local secs="${SLEEP_BETWEEN_QUERIES}"
  if [[ "${secs}" == "0" || "${secs}" == "0.0" ]]; then
    return 0
  fi
  sleep "${secs}"
}

print_table() {
  local line service image status
  printf '\n%-16s %-52s %s\n' "SERVICE" "IMAGE" "STATUS"
  printf '%-16s %-52s %s\n' "----------------" "----------------------------------------------------" "--------------------"
  for line in "${TABLE_ROWS[@]}"; do
    IFS=$'\t' read -r service image status <<<"${line}"
    printf '%-16s %-52s %s\n' "${service}" "${image}" "${status}"
  done
  printf '\n'
}

append_digest_log() {
  local service="$1"
  local compose_image="$2"
  local ts digest version ref=""
  ts="$(date -Iseconds)"
  mkdir -p "$(dirname "${DIGEST_LOG}")"
  if container_exists "${service}"; then
    ref="$(container_image_id "${service}")"
  fi
  if [[ -z "${ref}" ]] && local_tag_exists "${compose_image}"; then
    ref="${compose_image}"
  fi
  if [[ -z "${ref}" ]]; then
    digest="-"
    version="-"
  else
    digest="$(image_rollback_digest "${ref}")"
    [[ -n "${digest}" ]] || digest="-"
    version="$(image_label_version "${ref}")"
  fi
  printf '%s\t%s\t%s\t%s\t%s\n' "${ts}" "${service}" "${compose_image}" "${digest}" "${version}" >>"${DIGEST_LOG}"
}

pull_with_retry() {
  local service="$1"
  local attempt
  for attempt in $(seq 1 "${PULL_ATTEMPTS}"); do
    if compose pull "${service}"; then
      return 0
    fi
    if [[ "${attempt}" -lt "${PULL_ATTEMPTS}" ]]; then
      warn "pull ${service} failed (attempt ${attempt}/${PULL_ATTEMPTS}); retrying in ${RETRY_SLEEP}s"
      if [[ "${RETRY_SLEEP}" != "0" && "${RETRY_SLEEP}" != "0.0" ]]; then
        sleep "${RETRY_SLEEP}"
      fi
    fi
  done
  return 1
}

verify_stack() {
  local line name status
  if [[ "${VERIFY_WAIT}" != "0" && "${VERIFY_WAIT}" != "0.0" ]]; then
    info "Waiting ${VERIFY_WAIT}s for healthchecks…"
    sleep "${VERIFY_WAIT}"
  fi
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    name="${line%%$'\t'*}"
    status="${line#*$'\t'}"
    local svc="${name}"
    svc="$(printf '%s' "${name}" | sed 's#^/##')"
    local selected=0
    local s
    for s in "${SELECTED_SERVICES[@]}"; do
      if [[ "${svc}" == "${s}" || "${name}" == "${s}" ]]; then
        selected=1
        break
      fi
    done
    local bad=0
    if [[ "${status}" == *unhealthy* || "${status}" == *Unhealthy* ]]; then
      bad=1
    fi
    if [[ "${status}" == *Restarting* || "${status}" == *restarting* ]]; then
      bad=1
    fi
    if ((selected)); then
      # docker ps STATUS starts with "Up" when the container is running.
      if [[ "${status}" != Up* ]]; then
        bad=1
      fi
    fi
    if ((bad)); then
      VERIFY_PROBLEMS+=("${name}: ${status}")
    fi
  done < <(docker ps -a --filter "label=com.docker.compose.project=${PROJECT_NAME}" \
    --format '{{.Names}}	{{.Status}}' 2>/dev/null || true)
}

# --- args --------------------------------------------------------------------
HELP_ONLY=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --check)
      CHECK_ONLY=1
      shift
      ;;
    -y|--yes)
      ASSUME_YES=1
      shift
      ;;
    -h|--help)
      HELP_ONLY=1
      shift
      ;;
    --)
      shift
      REQUESTED_SERVICES+=("$@")
      break
      ;;
    -*)
      die "Unknown option: $1 (try --help)"
      ;;
    *)
      REQUESTED_SERVICES+=("$1")
      shift
      ;;
  esac
done

if ((HELP_ONLY)); then
  usage
  exit 0
fi

need_root "${REQUESTED_SERVICES[*]-}"

if [[ ! -f "${COMPOSE_FILE}" ]]; then
  die "compose.yaml not found at ${COMPOSE_FILE}"
fi
if ! command -v docker >/dev/null 2>&1; then
  die "docker is not installed. Run: sudo ${ROOT}/setup.sh --phase docker"
fi
if ! command -v python3 >/dev/null 2>&1; then
  die "python3 is required (used to parse compose JSON and registry auth)."
fi
if ! command -v curl >/dev/null 2>&1; then
  die "curl is required to query image registries."
fi

for svc in "${REQUESTED_SERVICES[@]+"${REQUESTED_SERVICES[@]}"}"; do
  if [[ "${svc}" == "cloudflared" ]]; then
    USER_NAMED_CLOUDFLARED=1
  fi
done

if ((USER_NAMED_CLOUDFLARED)); then
  INCLUDE_TUNNEL=1
elif cloudflared_is_running; then
  INCLUDE_TUNNEL=1
  info "cloudflared is running; including the tunnel profile so it is checked too."
fi

mapfile -t VALID_SERVICES < <(list_valid_services | sort)
if [[ "${#VALID_SERVICES[@]}" -eq 0 ]]; then
  die "Could not list compose services. Is docker compose working?"
fi

if [[ "${#REQUESTED_SERVICES[@]}" -gt 0 ]]; then
  declare -a unknown=()
  for svc in "${REQUESTED_SERVICES[@]}"; do
    ok=0
    for v in "${VALID_SERVICES[@]}"; do
      if [[ "${svc}" == "${v}" ]]; then
        ok=1
        break
      fi
    done
    if ((ok==0)); then
      unknown+=("${svc}")
    fi
  done
  if [[ "${#unknown[@]}" -gt 0 ]]; then
    printf 'Unknown service name: %s\n' "${unknown[*]}" >&2
    printf 'Valid services: %s\n' "${VALID_SERVICES[*]}" >&2
    exit 1
  fi
  SELECTED_SERVICES=("${REQUESTED_SERVICES[@]}")
else
  mapfile -t SELECTED_SERVICES < <(
    if ((INCLUDE_TUNNEL)); then
      list_valid_services | sort
    else
      docker compose --project-directory "${ROOT}" -f "${COMPOSE_FILE}" config --services | sort
    fi
  )
fi

info "Stage 1 — CHECK (registry digest vs local image)"
info "Repo: ${ROOT}"

CONFIG_JSON="$(compose config --format json)" || die "docker compose config failed. Check compose.yaml and .env."

declare -a TABLE_ROWS=()
first_query=1
while IFS=$'\t' read -r svc image; do
  [[ -n "${svc}" ]] || continue
  if [[ -z "${image}" ]]; then
    warn "${svc} has no image in compose config; skipping"
    continue
  fi
  if ((first_query==0)); then
    sleep_query_gap
  fi
  first_query=0
  status="$(classify_service "${svc}" "${image}")"
  TABLE_ROWS+=("${svc}"$'\t'"${image}"$'\t'"${status}")
  case "${status}" in
    current) CURRENT_SERVICES+=("${svc}") ;;
    "UPDATE AVAILABLE") OUTDATED_SERVICES+=("${svc}") ;;
    REGISTRY-UNREACHABLE) UNREACHABLE_SERVICES+=("${svc}") ;;
  esac
  # Keep image lookup for stage 2
  printf -v "IMAGE_FOR_${svc}" '%s' "${image}"
done < <(selected_service_images "${CONFIG_JSON}" "${SELECTED_SERVICES[@]}")

print_table

if [[ "${#UNREACHABLE_SERVICES[@]}" -gt 0 ]]; then
  warn "Could not reach the registry for: ${UNREACHABLE_SERVICES[*]}"
  warn "Those services were not compared. Check DNS/network, or try again later."
fi

if ((CHECK_ONLY)); then
  info "Check only (--check): no pull, no recreate, digest log unchanged."
  exit 0
fi

if [[ "${#OUTDATED_SERVICES[@]}" -eq 0 ]]; then
  if [[ "${#UNREACHABLE_SERVICES[@]}" -gt 0 ]]; then
    warn "Nothing to pull (no confirmed updates), but some registries were unreachable."
    exit 1
  fi
  info "All selected services are current. Nothing to pull."
  exit 0
fi

info "Updates available: ${OUTDATED_SERVICES[*]}"
if ((ASSUME_YES==0)); then
  printf 'Proceed with pull + up -d for these services? [y/N] '
  read -r reply || reply=""
  if [[ ! "${reply}" =~ ^[Yy](es)?$ ]]; then
    info "Aborted. No images were pulled."
    exit 0
  fi
fi

info "Stage 2 — UPDATE (log outgoing digest, pull, up -d)"
# Never call docker image prune / docker system prune. Old images are the rollback.

for svc in "${OUTDATED_SERVICES[@]}"; do
  img_var="IMAGE_FOR_${svc}"
  image="${!img_var}"
  info "Updating ${svc} (${image})…"
  append_digest_log "${svc}" "${image}"
  if ! pull_with_retry "${svc}"; then
    warn "Giving up on pull for ${svc} after ${PULL_ATTEMPTS} attempts."
    FAILED_SERVICES+=("${svc}")
    continue
  fi
  if ! compose up -d "${svc}"; then
    warn "docker compose up -d ${svc} failed."
    FAILED_SERVICES+=("${svc}")
    continue
  fi
  UPDATED_SERVICES+=("${svc}")
done

info "Stage 3 — VERIFY"
verify_stack

printf '\n---------- Summary ----------\n'
if [[ "${#UPDATED_SERVICES[@]}" -gt 0 ]]; then
  info "Updated: ${UPDATED_SERVICES[*]}"
else
  info "Updated: (none)"
fi
if [[ "${#FAILED_SERVICES[@]}" -gt 0 ]]; then
  warn "Failed to update: ${FAILED_SERVICES[*]}"
fi
if [[ "${#UNREACHABLE_SERVICES[@]}" -gt 0 ]]; then
  warn "Registry unreachable (not pulled): ${UNREACHABLE_SERVICES[*]}"
fi
if [[ "${#VERIFY_PROBLEMS[@]}" -gt 0 ]]; then
  warn "Containers that did not look healthy:"
  for p in "${VERIFY_PROBLEMS[@]}"; do
    warn "  ${p}"
  done
else
  info "Health check: every looked-at container is cleanly Up."
fi
info "Rollback log (outgoing digest before each pull): ${DIGEST_LOG}"
info "To roll back one service: docker pull <image>@<digest-from-the-log> && docker compose up -d <service>"
info "Images are never pruned by this script."
printf '%s\n' '-----------------------------'

if [[ "${#FAILED_SERVICES[@]}" -gt 0 || "${#VERIFY_PROBLEMS[@]}" -gt 0 || "${#UNREACHABLE_SERVICES[@]}" -gt 0 ]]; then
  exit 1
fi
exit 0
