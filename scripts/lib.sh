# shellcheck shell=bash
# Shared helpers for setup.sh. Sourced, not executed.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export ROOT
LOG_DIR="${ROOT}/logs"
STATE_FILE="${LOG_DIR}/setup-state"
LOG_FILE="${LOG_DIR}/setup.log"
ENV_FILE="${ROOT}/.env"

DRY_RUN=0
ASSUME_YES=0

SECRET_ENV_KEYS=(
  PLEX_CLAIM
  SAB_SERVER_PASSWORD
  SAB_SERVER_USERNAME
  RECYCLARR_API_KEY
  SONARR_API_KEY
  RADARR_API_KEY
  PROWLARR_API_KEY
  BAZARR_API_KEY
  SEERR_API_KEY
  SAB_API_KEY
  SAB_NZB_KEY
)

if [[ -t 1 ]]; then
  C_RESET='\033[0m'
  C_BOLD='\033[1m'
  C_RED='\033[31m'
  C_GREEN='\033[32m'
  C_YELLOW='\033[33m'
  C_BLUE='\033[34m'
  C_CYAN='\033[36m'
else
  C_RESET='' C_BOLD='' C_RED='' C_GREEN='' C_YELLOW='' C_BLUE='' C_CYAN=''
fi

mkdir -p "${LOG_DIR}"

log_sanitize() {
  local line="$1"
  local key
  for key in "${SECRET_ENV_KEYS[@]}"; do
    if [[ -n "${!key:-}" ]]; then
      line="${line//"${!key}"/[redacted]}"
    fi
  done
  printf '%s' "${line}"
}

log() {
  local ts msg
  ts="$(date -Iseconds)"
  msg="$(log_sanitize "$*")"
  printf '%s %s\n' "${ts}" "${msg}" >>"${LOG_FILE}"
}

info() {
  printf '%b%s%b\n' "${C_CYAN}" "$*" "${C_RESET}"
  log "INFO $*"
}

ok() {
  printf '%b%s%b\n' "${C_GREEN}" "  [ok] $*" "${C_RESET}"
  log "OK $*"
}

warn() {
  printf '%b%s%b\n' "${C_YELLOW}" "  [warn] $*" "${C_RESET}"
  log "WARN $*"
}

fail() {
  printf '%b%s%b\n' "${C_RED}" "  [fail] $*" "${C_RESET}"
  log "FAIL $*"
}

die() {
  fail "$*"
  exit 1
}

header() {
  printf '\n%b== %s ==%b\n' "${C_BOLD}${C_BLUE}" "$*" "${C_RESET}"
  log "BEGIN $*"
}

run() {
  if ((DRY_RUN)); then
    info "[dry-run] $*"
    return 0
  fi
  log "RUN $*"
  "$@"
}

run_bash() {
  local cmd="$1"
  if ((DRY_RUN)); then
    info "[dry-run] ${cmd}"
    return 0
  fi
  log "RUN ${cmd}"
  bash -c "${cmd}"
}

need_root() {
  if ((DRY_RUN)); then
    return 0
  fi
  if [[ ${EUID} -ne 0 ]]; then
    die "This phase needs root. Re-run with sudo."
  fi
}

user_in_group() {
  local user="$1"
  local group="$2"
  id -nG "${user}" 2>/dev/null | tr ' ' '\n' | grep -qx "${group}"
}

# True if the invoking user's original shell already has this GID
# (so a re-login / newgrp is not required for this session).
session_has_gid() {
  local gid="$1"
  local pid="${PPID}"
  local comm parent groups
  if [[ -z "${gid}" || ! -r "/proc/${pid}/status" ]]; then
    return 1
  fi
  comm="$(tr -d '\0' <"/proc/${pid}/comm" 2>/dev/null || true)"
  if [[ "${comm}" == "sudo" ]]; then
    parent="$(awk '/^PPid:/{print $2}' "/proc/${pid}/status" 2>/dev/null || true)"
    if [[ -n "${parent}" && -r "/proc/${parent}/status" ]]; then
      pid="${parent}"
    fi
  fi
  groups="$(awk '/^Groups:/{for (i = 2; i <= NF; i++) printf " %s", $i}' "/proc/${pid}/status" 2>/dev/null || true)"
  [[ " ${groups} " == *" ${gid} "* ]]
}

docker_bin_path() {
  command -v docker 2>/dev/null || true
}

docker_path_is_snap() {
  local p
  p="$(docker_bin_path)"
  [[ "${p}" == /snap/* || "${p}" == */snap/* ]]
}

docker_snap_pkg_present() {
  if command -v snap >/dev/null 2>&1 && snap list docker >/dev/null 2>&1; then
    return 0
  fi
  docker_path_is_snap
}

docker_engine_present() {
  local p
  p="$(docker_bin_path)"
  [[ -n "${p}" ]] && ! docker_path_is_snap
}

docker_compose_present() {
  docker_engine_present || return 1
  docker compose version >/dev/null 2>&1
}

confirm_continue() {
  local prompt="${1:-Continue? [y/N]}"
  local reply
  if ((ASSUME_YES)); then
    return 0
  fi
  if ((DRY_RUN)); then
    return 0
  fi
  read -r -p "${prompt} " reply
  [[ "${reply}" =~ ^[Yy](es)?$ ]]
}

load_env() {
  if [[ -f "${ENV_FILE}" ]]; then
    set -a
    # shellcheck disable=SC1090
    source "${ENV_FILE}"
    set +a
  fi
  PUID="${PUID:-1026}"
  PGID="${PGID:-65536}"
  UMASK="${UMASK:-002}"
  TZ="${TZ:-America/Chicago}"
  MEDIA_USER="${MEDIA_USER:-media}"
  MEDIA_GROUP="${MEDIA_GROUP:-media}"
  CONFIG_ROOT="${CONFIG_ROOT:-./config}"
  MEDIA_ROOT="${MEDIA_ROOT:-/mnt/media}"
  SCRATCH_INCOMPLETE="${SCRATCH_INCOMPLETE:-/mnt/scratch-incomplete}"
  SCRATCH_TEMP="${SCRATCH_TEMP:-/mnt/scratch-temp}"
  LAN_BIND="${LAN_BIND:-0.0.0.0}"
  if [[ "${CONFIG_ROOT}" != /* ]]; then
    CONFIG_ROOT="${ROOT}/${CONFIG_ROOT#./}"
  fi
}

compose() {
  docker compose --project-directory "${ROOT}" -f "${ROOT}/compose.yaml" "$@"
}

host_ip() {
  local ip
  ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}')" || true
  if [[ -z "${ip}" ]]; then
    ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
  fi
  printf '%s' "${ip:-127.0.0.1}"
}

wait_http() {
  local url="$1"
  local timeout="${2:-120}"
  local i
  if ((DRY_RUN)); then
    info "[dry-run] wait for ${url}"
    return 0
  fi
  for ((i = 0; i < timeout; i += 2)); do
    if curl -fsS -o /dev/null --max-time 3 "${url}"; then
      return 0
    fi
    sleep 2
  done
  return 1
}

wait_healthy() {
  local service="$1"
  local timeout="${2:-180}"
  local i status
  if ((DRY_RUN)); then
    info "[dry-run] wait healthy ${service}"
    return 0
  fi
  for ((i = 0; i < timeout; i += 3)); do
    status="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "${service}" 2>/dev/null || true)"
    if [[ "${status}" == "healthy" || "${status}" == "running" ]]; then
      if [[ "${status}" == "healthy" ]]; then
        return 0
      fi
    fi
    if [[ "${status}" == "exited" || "${status}" == "dead" ]]; then
      return 1
    fi
    sleep 3
  done
  docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "${service}" 2>/dev/null || true
  return 1
}

xml_api_key() {
  local file="$1"
  if [[ ! -f "${file}" ]]; then
    return 1
  fi
  sed -n 's/.*<ApiKey>\([^<]*\)<\/ApiKey>.*/\1/p' "${file}" | head -n1
}

mark_phase() {
  local phase="$1"
  local result="$2"
  mkdir -p "${LOG_DIR}"
  if ((DRY_RUN)); then
    return 0
  fi
  printf '%s %s %s\n' "$(date -Iseconds)" "${phase}" "${result}" >>"${STATE_FILE}"
}

env_set() {
  local key="$1"
  local value="$2"
  if ((DRY_RUN)); then
    info "[dry-run] set ${key} in .env"
    return 0
  fi
  python3 - "${ENV_FILE}" "${key}" "${value}" <<'PY'
import pathlib, shlex, sys

path = pathlib.Path(sys.argv[1])
key, value = sys.argv[2], sys.argv[3]
lines = path.read_text().splitlines() if path.exists() else []
out, found = [], False
for line in lines:
    if line.startswith(key + "="):
        out.append(f"{key}={shlex.quote(value)}")
        found = True
    else:
        out.append(line)
if not found:
    out.append(f"{key}={shlex.quote(value)}")
path.write_text("\n".join(out) + "\n")
PY
  chmod 600 "${ENV_FILE}"
}

read_secret() {
  local prompt="$1"
  local var="$2"
  local value=""
  if ((DRY_RUN)); then
    printf -v "${var}" '%s' ""
    export "${var?}"
    info "[dry-run] would prompt for ${var}"
    return 0
  fi
  read -r -s -p "${prompt}" value
  printf '\n' >&2
  printf -v "${var}" '%s' "${value}"
  export "${var?}"
}

read_value() {
  local prompt="$1"
  local var="$2"
  local default="${3:-}"
  local value=""
  if ((DRY_RUN)); then
    printf -v "${var}" '%s' "${default}"
    export "${var?}"
    info "[dry-run] would prompt for ${var} (default=${default})"
    return 0
  fi
  if [[ -n "${default}" ]]; then
    read -r -p "${prompt} [${default}]: " value
    value="${value:-${default}}"
  else
    read -r -p "${prompt}: " value
  fi
  printf -v "${var}" '%s' "${value}"
  export "${var?}"
}

is_mount() {
  local path="$1"
  findmnt -n "${path}" >/dev/null 2>&1
}

root_source() {
  findmnt -n -o SOURCE --target / || true
}

assert_not_rootfs() {
  local path="$1"
  local src root_src
  src="$(findmnt -n -o SOURCE --target "${path}" 2>/dev/null || true)"
  root_src="$(root_source)"
  if [[ -z "${src}" ]]; then
    die "${path} is not a mount point"
  fi
  if [[ "${src}" == "${root_src}" ]]; then
    die "${path} is on the root filesystem (${src}). Refusing to continue."
  fi
}

write_sentinel() {
  local path="$1"
  local token="$2"
  if ((DRY_RUN)); then
    info "[dry-run] sentinel ${path} = ${token}"
    return 0
  fi
  printf '%s\n' "${token}" >"${path}/.media-stack-disk"
  chown "${PUID}:${PGID}" "${path}/.media-stack-disk" 2>/dev/null || true
}

check_sentinel() {
  local path="$1"
  local token="$2"
  [[ -f "${path}/.media-stack-disk" ]] && grep -qx "${token}" "${path}/.media-stack-disk"
}

phase_pass() {
  local name="$1"
  ok "Phase ${name} passed"
  mark_phase "${name}" pass
}

phase_fail() {
  local name="$1"
  shift
  fail "Phase ${name} failed: $*"
  mark_phase "${name}" fail
  exit 1
}
