# shellcheck shell=bash
# Shared helpers for setup.sh. Sourced, not executed.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export ROOT
LOG_DIR="${ROOT}/logs"
STATE_FILE="${LOG_DIR}/setup-state"
LOG_FILE="${LOG_DIR}/setup.log"
ENV_FILE="${ROOT}/.env"
NVIDIA_REBOOT_MARK="${LOG_DIR}/nvidia-pending-reboot"
export NVIDIA_REBOOT_MARK

DRY_RUN=0
ASSUME_YES=0
CURRENT_PHASE="${CURRENT_PHASE:-}"
SETUP_HANDLED_EXIT=0
SETUP_SCRIPT="${ROOT}/setup.sh"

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

# UI helpers (info/warn/ok/fail, prompts, lsblk listings) must never run inside
# $(...). Command substitution swallows the text so the user cannot see it and
# poisons the captured value. Return values via printf -v / a named variable.

ok() {
  printf '%b%s%b\n' "${C_GREEN}" "  [ok] $*" "${C_RESET}"
  log "OK $*"
}

warn() {
  printf '%b%s%b\n' "${C_YELLOW}" "  [warn] $*" "${C_RESET}" >&2
  log "WARN $*"
}

fail() {
  printf '%b%s%b\n' "${C_RED}" "  [fail] $*" "${C_RESET}" >&2
  log "FAIL $*"
}

resume_command() {
  local phase="${CURRENT_PHASE:-${PHASE:-preflight}}"
  printf 'cd %s && sudo ./setup.sh --phase %s' "${ROOT}" "${phase}"
}

next_phase_command() {
  local phase="$1"
  printf 'cd %s && sudo ./setup.sh --phase %s' "${ROOT}" "${phase}"
}

stop_summary() {
  local what="$1"
  local normal="$2"
  local next="$3"
  printf '\n'
  printf '%b---------- What to do next ----------%b\n' "${C_BOLD}" "${C_RESET}"
  info "What happened: ${what}"
  info "Is anything broken? ${normal}"
  info "Copy and paste this next:"
  printf '  %s\n' "${next}"
  info "A detailed log is in ${LOG_FILE}"
  printf '%b-------------------------------------%b\n' "${C_BOLD}" "${C_RESET}"
}

die() {
  SETUP_HANDLED_EXIT=1
  fail "$*"
  stop_summary \
    "$*" \
    "Yes — this step did not finish. Earlier steps were not undone." \
    "$(resume_command)" >&2
  exit 1
}

header() {
  printf '\n%b== %s ==%b\n' "${C_BOLD}${C_BLUE}" "$*" "${C_RESET}"
  log "BEGIN $*"
}

# Planned pause (reboot, user declined next phase). Exit 0 so it does not look like a crash.
phase_stop() {
  local name="$1"
  local what="$2"
  local normal="$3"
  local next="$4"
  SETUP_HANDLED_EXIT=1
  CURRENT_PHASE="${name}"
  warn "Phase ${name} paused on purpose (not a crash)."
  mark_phase "${name}" pause
  stop_summary "${what}" "${normal}" "${next}"
  exit 0
}

phase_intro() {
  local title="$1"
  shift
  printf '\n%bWhat this step does (%s)%b\n' "${C_BOLD}" "${title}" "${C_RESET}"
  local line
  for line in "$@"; do
    info "${line}"
  done
}

on_unexpected_err() {
  local line="${1:-?}"
  local cmd="${2:-unknown command}"
  if ((SETUP_HANDLED_EXIT)); then
    return 0
  fi
  SETUP_HANDLED_EXIT=1
  fail "The script stopped unexpectedly. This is a real error, not a planned pause."
  {
    info "The command that failed: ${cmd}"
    info "Rough location: line ${line} (see ${LOG_FILE} for the full trace)"
    stop_summary \
      "A Linux command failed and the script halted so it would not continue in a half-finished state." \
      "Something in this step failed. The machine is usually still OK; re-run the same phase after fixing the message above." \
      "$(resume_command)"
  } >&2
  exit 1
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
  SAB_PORT="${SAB_PORT:-8085}"
  if [[ "${CONFIG_ROOT}" != /* ]]; then
    CONFIG_ROOT="${ROOT}/${CONFIG_ROOT#./}"
  fi
}

compose() {
  if ! command -v docker >/dev/null 2>&1; then
    die "Docker is not installed. Run: sudo ${SETUP_SCRIPT} --phase docker"
  fi
  if ! docker info >/dev/null; then
    die "Docker is installed but this user cannot talk to it. Re-run with sudo, or log out/in after being added to the docker group (or run: newgrp docker — that starts a new shell with Docker permission)."
  fi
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

# HTTP code as three digits, or 000 if curl failed (connection refused, etc.).
http_status() {
  local url="$1"
  local timeout="${2:-5}"
  local code
  code="$(curl -sS -o /dev/null -w "%{http_code}" --max-time "${timeout}" -L "${url}" 2>/dev/null || true)"
  printf '%s' "${code:-000}"
}

# 2xx/3xx = up. 401 = process is up but the path needs a key (Bazarr /api/system/health).
http_is_up() {
  local code="$1"
  [[ "${code}" =~ ^[23][0-9][0-9]$ || "${code}" == "401" ]]
}

wait_http() {
  local url="$1"
  local timeout="${2:-120}"
  local i code="" last="000"
  if ((DRY_RUN)); then
    info "[dry-run] wait for ${url}"
    return 0
  fi
  for ((i = 0; i < timeout; i += 2)); do
    code="$(http_status "${url}" 3)"
    last="${code}"
    if http_is_up "${code}"; then
      return 0
    fi
    sleep 2
  done
  warn "HTTP wait timed out for ${url} (last status ${last})"
  return 1
}

wait_healthy() {
  local service="$1"
  local timeout="${2:-300}"
  local i inspect_out status="" restarting="" restart_count="" health="" last=""
  if ((DRY_RUN)); then
    info "[dry-run] wait healthy ${service}"
    return 0
  fi
  for ((i = 0; i < timeout; i += 3)); do
    inspect_out="$(docker inspect -f '{{.State.Status}} {{.State.Restarting}} {{.RestartCount}} {{if .State.Health}}{{.State.Health.Status}}{{else}}-{{end}}' "${service}" 2>/dev/null || true)"
    read -r status restarting restart_count health _ <<<"${inspect_out}"
    last="${health:-${status}}"
    if [[ "${status}" == "restarting" || "${restarting}" == "true" ]]; then
      warn "${service} is restarting (crash-loop); last logs:"
      docker logs --tail 15 "${service}" 2>&1 || true
      return 1
    fi
    if [[ "${restart_count}" =~ ^[1-9][0-9]*$ ]] && [[ "${health}" == "unhealthy" || "${status}" == "restarting" ]]; then
      warn "${service} is unhealthy after ${restart_count} restart(s); last logs:"
      docker logs --tail 15 "${service}" 2>&1 || true
      return 1
    fi
    case "${health}" in
      healthy)
        return 0
        ;;
      -)
        case "${status}" in
          running)
            # No Health object (or healthcheck not registered): container is up.
            return 0
            ;;
          exited|dead)
            warn "${service} container is ${status}"
            return 1
            ;;
        esac
        ;;
      starting|unhealthy)
        ;;
    esac
    case "${status}" in
      exited|dead)
        warn "${service} container is ${status}"
        return 1
        ;;
    esac
    sleep 3
  done
  warn "${service} not healthy after ${timeout}s (status=${last:-unknown})"
  docker inspect -f '{{.State.Status}} {{.State.Restarting}} {{.RestartCount}} {{if .State.Health}}{{.State.Health.Status}}{{else}}-{{end}}' "${service}" 2>/dev/null || true
  return 1
}

# True when settings.yml has Recyclarr v8-style top-level schedule:/logging:
# (v9 requires those keys under server: or omits them).
recyclarr_settings_is_legacy() {
  local file="$1"
  [[ -f "${file}" ]] || return 1
  python3 - "${file}" <<'PY'
import sys
path = sys.argv[1]
legacy = False
with open(path, encoding="utf-8", errors="replace") as fh:
    for raw in fh:
        line = raw.split("#", 1)[0].rstrip("\n")
        if not line.strip() or line[:1] in " \t":
            continue
        key = line.split(":", 1)[0].strip()
        if key in ("schedule", "logging"):
            legacy = True
            break
raise SystemExit(0 if legacy else 1)
PY
}

heal_recyclarr_settings() {
  local dest="${CONFIG_ROOT}/recyclarr/settings.yml"
  local template="${ROOT}/templates/recyclarr/settings.yml"
  if [[ ! -f "${dest}" ]]; then
    return 0
  fi
  if ! recyclarr_settings_is_legacy "${dest}"; then
    return 0
  fi
  warn "Recyclarr settings.yml has top-level schedule/logging (invalid on 9.0.0); backing up to settings.yml.bak and rewriting"
  cp -f "${dest}" "${dest}.bak"
  cp -f "${template}" "${dest}"
  if [[ -n "${PUID:-}" && -n "${PGID:-}" ]]; then
    chown "${PUID}:${PGID}" "${dest}" 2>/dev/null || true
  fi
}

xml_api_key() {
  local file="$1"
  if [[ ! -f "${file}" ]]; then
    return 1
  fi
  # Avoid sed|head SIGPIPE under pipefail (would abort callers with set -e).
  python3 - "${file}" <<'PY'
import re, sys
text = open(sys.argv[1], encoding="utf-8", errors="replace").read()
m = re.search(r"<ApiKey>([^<]*)</ApiKey>", text)
if not m or not m.group(1).strip():
    raise SystemExit(1)
print(m.group(1).strip())
PY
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
  if ! command -v python3 >/dev/null 2>&1; then
    die "python3 is missing. Run: sudo ${SETUP_SCRIPT} --phase preflight"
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
  SETUP_HANDLED_EXIT=1
  CURRENT_PHASE="${name}"
  fail "Phase ${name} failed: $*"
  mark_phase "${name}" fail
  stop_summary \
    "$*" \
    "Yes — this phase did not pass. Earlier phases were not undone." \
    "$(resume_command)" >&2
  exit 1
}

pkg_installed() {
  dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'install ok installed'
}

current_boot_id() {
  cat /proc/sys/kernel/random/boot_id 2>/dev/null || true
}

mount_fstab_target() {
  local mp="$1"
  if is_mount "${mp}"; then
    ok "Already attached at ${mp} (skipping mount; this is fine)"
    return 0
  fi
  if ((DRY_RUN)); then
    info "[dry-run] mount ${mp}"
    return 0
  fi
  systemctl daemon-reload 2>/dev/null || true
  if mount "${mp}"; then
    ok "Attached ${mp}"
    return 0
  fi
  die "Could not attach ${mp}. Ubuntu looked up this path in /etc/fstab (the boot-time disk list). Check that the disk or NAS is plugged in and that the line in /etc/fstab is correct."
}

# Real Ubuntu 26.04 packages plus tools that are virtual (awk).
ensure_base_packages() {
  local verbose="${1:-0}"
  local pkg
  local -a missing=()
  local -a pkgs=(
    curl ca-certificates gnupg lsb-release jq python3 sed grep iproute2
    util-linux mount nfs-common pciutils usbutils smartmontools ethtool mokutil
    e2fsprogs
  )
  for pkg in "${pkgs[@]}"; do
    if pkg_installed "${pkg}"; then
      ((verbose)) && ok "package ${pkg}"
    else
      missing+=("${pkg}")
    fi
  done
  # awk is a virtual package (mawk/gawk/original-awk). dpkg -s awk fails even when awk exists.
  if command -v awk >/dev/null 2>&1; then
    ((verbose)) && ok "command awk ($(command -v awk))"
  else
    missing+=("gawk")
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    missing+=("python3")
  fi
  if ((${#missing[@]} == 0)); then
    ((verbose)) && ok "Required helper programs are installed"
    return 0
  fi
  info "Installing missing helper programs: ${missing[*]}"
  need_root
  run apt-get update -y
  run apt-get install -y "${missing[@]}"
}

ensure_idmapd_domain() {
  local domain="$1"
  local conf="/etc/idmapd.conf"
  local stock="/usr/share/nfs-common/conffiles/idmapd.conf"
  if ((DRY_RUN)); then
    info "[dry-run] set Domain = ${domain} in ${conf} (NFSv4 name mapping; must match the Synology NFS domain)"
    return 0
  fi
  if [[ ! -f "${conf}" ]]; then
    if [[ -f "${stock}" ]]; then
      cp "${stock}" "${conf}"
    else
      printf '%s\n' '[General]' "Verbosity = 0" "Pipefs-Directory = /run/rpc_pipefs" "Domain = ${domain}" >"${conf}"
      ok "Created ${conf} (Ubuntu 26.04 may not ship this file in /etc until first use)"
      return 0
    fi
  fi
  python3 - "${conf}" "${domain}" <<'PY'
from pathlib import Path
import sys

path, domain = Path(sys.argv[1]), sys.argv[2]
text = path.read_text() if path.exists() else ""
lines = text.splitlines()
out = []
in_general = False
seen_domain = False
saw_general = False
for line in lines:
    stripped = line.strip()
    if stripped.startswith("[") and stripped.endswith("]"):
        in_general = stripped.lower() == "[general]"
        if in_general:
            saw_general = True
        out.append(line)
        continue
    if in_general and stripped.lower().startswith("domain"):
        out.append(f"Domain = {domain}")
        seen_domain = True
        continue
    out.append(line)
if not saw_general:
    out = ["[General]", f"Domain = {domain}"] + (out if out else [])
elif not seen_domain:
    inserted = False
    rebuilt = []
    for line in out:
        rebuilt.append(line)
        if not inserted and line.strip().lower() == "[general]":
            rebuilt.append(f"Domain = {domain}")
            inserted = True
    out = rebuilt
path.write_text("\n".join(out) + "\n")
PY
  ok "NFSv4 domain in ${conf} is ${domain} (must match the Synology NFS 'Domain' setting)"
}

ensure_nvidia_toolkit_repo() {
  local keyring="/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg"
  local list="/etc/apt/sources.list.d/nvidia-container-toolkit.list"
  if ((DRY_RUN)); then
    info "[dry-run] NVIDIA Container Toolkit apt repository + keyring"
    return 0
  fi
  mkdir -p /usr/share/keyrings /etc/apt/sources.list.d
  if [[ ! -s "${keyring}" ]]; then
    local tmp
    tmp="$(mktemp)"
    curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey | gpg --batch --dearmor >"${tmp}"
    mv "${tmp}" "${keyring}"
    chmod a+r "${keyring}"
  else
    ok "NVIDIA toolkit keyring already present"
  fi
  if [[ ! -s "${list}" ]]; then
    curl -fsSL https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list | \
      sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' | \
      tee "${list}" >/dev/null
  else
    ok "NVIDIA toolkit apt list already present"
  fi
}
