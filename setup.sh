#!/usr/bin/env bash
# Phased, idempotent setup for the LAN-only Usenet media stack.
# Usage: sudo ./setup.sh
#        sudo ./setup.sh --phase preflight
#        sudo ./setup.sh --dry-run --phase nvidia
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/scripts/lib.sh"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/scripts/wire.sh"

PHASE="all"
NVIDIA_TEST_IMAGE="nvidia/cuda:12.8.1-base-ubuntu24.04"

usage() {
  cat <<'EOF'
Usenet media stack setup

Usage:
  sudo ./setup.sh                 Run every phase in order
  sudo ./setup.sh --phase NAME    Run one phase
  sudo ./setup.sh --dry-run       Print actions; do not change the system
  sudo ./setup.sh --yes           Skip "continue to next phase" prompts
                                  (never skips the scratch-disk erase phrase)

Phases:
  preflight  nvidia  docker  firewall  scratch  nfs  folders  secrets  containers  summary

Logs: ./logs/setup.log  (secret values are stripped)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --phase)
      PHASE="${2:?}"
      shift 2
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --yes|-y)
      ASSUME_YES=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "Unknown argument: $1"
      ;;
  esac
done

load_env

offer_next() {
  local next="$1"
  if [[ "${PHASE}" != "all" ]]; then
    return 0
  fi
  if ((DRY_RUN)); then
    info "Next phase would be: ${next}"
    return 0
  fi
  if ((ASSUME_YES)); then
    return 0
  fi
  printf '\n'
  if confirm_continue "Run next phase (${next})? [y/N]"; then
    return 0
  fi
  info "Stopped before ${next}. Resume with: sudo ./setup.sh --phase ${next}"
  exit 0
}

# --- 1. preflight -----------------------------------------------------------
phase_preflight() {
  header "1. Preflight"
  local os_id os_ver pkg missing
  if [[ ! -f /etc/os-release ]]; then
    phase_fail preflight "/etc/os-release missing"
  fi
  # shellcheck disable=SC1091
  source /etc/os-release
  os_id="${ID:-unknown}"
  os_ver="${VERSION_ID:-unknown}"
  info "OS: ${PRETTY_NAME:-${os_id} ${os_ver}}"
  if [[ "${os_id}" != "ubuntu" ]]; then
    warn "Expected Ubuntu; continuing anyway (${os_id})"
  fi
  if [[ "${os_ver}" != "26.04" ]]; then
    warn "Target is Ubuntu 26.04; this host reports ${os_ver}"
  else
    ok "Ubuntu 26.04"
  fi

  missing=()
  for pkg in curl ca-certificates gnupg lsb-release jq python3 awk sed grep iproute2 \
    util-linux mount nfs-common pciutils usbutils smartmontools; do
    if dpkg -s "${pkg}" >/dev/null 2>&1; then
      ok "package ${pkg}"
    else
      missing+=("${pkg}")
    fi
  done
  if ((${#missing[@]})); then
    info "Installing missing packages: ${missing[*]}"
    need_root
    run apt-get update -y
    run apt-get install -y "${missing[@]}"
  fi

  if curl -fsS --max-time 10 https://download.docker.com/linux/ubuntu/gpg >/dev/null; then
    ok "Internet: Docker apt repo reachable"
  else
    phase_fail preflight "Cannot reach https://download.docker.com (needed for Docker Engine)"
  fi
  if curl -fsS --max-time 10 https://ghcr.io >/dev/null; then
    ok "Internet: ghcr.io reachable"
  else
    warn "ghcr.io not reachable; Recyclarr/Seerr pulls will fail later"
  fi

  info "Block devices:"
  lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,UUID,MOUNTPOINT,TRAN,MODEL || true
  info "Disk IDs (use these in the scratch phase):"
  if [[ -d /dev/disk/by-id ]]; then
    local id
    for id in /dev/disk/by-id/*; do
      [[ -e "${id}" ]] || continue
      [[ "${id}" == *"-part"* ]] && continue
      printf '  %s -> %s\n' "${id}" "$(readlink -f "${id}" 2>/dev/null || true)"
    done
  fi
  info "NICs:"
  ip -br link || true
  ip -br addr || true
  if command -v lshw >/dev/null 2>&1; then
    lshw -class network -short 2>/dev/null || true
  fi
  info "GPU:"
  if command -v lspci >/dev/null 2>&1; then
    lspci -nn | grep -iE 'vga|3d|nvidia' || warn "No NVIDIA PCI device visible"
  else
    warn "pciutils/lspci not installed yet"
  fi
  if [[ -e /dev/nvidia0 ]] || ls /dev/nvidia* >/dev/null 2>&1; then
    ok "NVIDIA device nodes present"
  else
    warn "No /dev/nvidia* yet (expected before the nvidia phase)"
  fi
  phase_pass preflight
}

# --- 2. nvidia --------------------------------------------------------------
phase_nvidia() {
  header "2. NVIDIA driver + container toolkit"
  need_root
  if ((DRY_RUN)); then
    info "[dry-run] would install linux-headers, ubuntu-drivers autoinstall, nvidia-container-toolkit,"
    info "[dry-run] nvidia-ctk runtime configure --runtime=docker, then docker run --rm --gpus all ${NVIDIA_TEST_IMAGE} nvidia-smi"
    phase_pass nvidia
    return 0
  fi
  if ! command -v lspci >/dev/null 2>&1 || ! lspci | grep -qi nvidia; then
    phase_fail nvidia "No NVIDIA GPU in lspci. This stack expects a GTX 1660 Ti."
  fi
  run apt-get update -y
  run apt-get install -y linux-headers-"$(uname -r)" build-essential dkms ubuntu-drivers-common
  if command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi >/dev/null 2>&1; then
    ok "nvidia-smi already works on the host"
    nvidia-smi || true
  else
    info "Installing the Ubuntu-recommended NVIDIA driver (Turing: proprietary or -open both work)"
    if ((DRY_RUN)); then
      info "[dry-run] ubuntu-drivers autoinstall"
    else
      ubuntu-drivers list || true
      run ubuntu-drivers autoinstall
    fi
    if ! command -v nvidia-smi >/dev/null 2>&1 || ! nvidia-smi >/dev/null 2>&1; then
      warn "Driver packages installed but nvidia-smi is not live yet."
      warn "Reboot, then re-run: sudo ./setup.sh --phase nvidia"
      phase_fail nvidia "Reboot required before nvidia-smi works"
    fi
    nvidia-smi
    ok "Host nvidia-smi"
  fi

  info "Installing NVIDIA Container Toolkit (official apt repo)"
  if [[ ! -f /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg ]]; then
    if ((DRY_RUN)); then
      info "[dry-run] install nvidia-container-toolkit keyring"
    else
      curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey | \
        gpg --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
      curl -sS -L https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list | \
        sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' | \
        tee /etc/apt/sources.list.d/nvidia-container-toolkit.list >/dev/null
    fi
  fi
  run apt-get update -y
  run apt-get install -y nvidia-container-toolkit
  if command -v nvidia-ctk >/dev/null 2>&1; then
    run nvidia-ctk runtime configure --runtime=docker || warn "nvidia-ctk configure skipped (Docker may not be installed yet)"
    if systemctl is-active --quiet docker 2>/dev/null; then
      run systemctl restart docker
    fi
  fi

  if command -v docker >/dev/null 2>&1; then
    info "GPU test container: ${NVIDIA_TEST_IMAGE}"
    if ((DRY_RUN)); then
      info "[dry-run] docker run --rm --gpus all ${NVIDIA_TEST_IMAGE} nvidia-smi"
    else
      if docker run --rm --gpus all "${NVIDIA_TEST_IMAGE}" nvidia-smi; then
        ok "nvidia-smi inside a container"
      else
        phase_fail nvidia "Container GPU test failed. Is the toolkit configured and docker restarted?"
      fi
    fi
  else
    warn "Docker is not installed yet. Re-run this phase after --phase docker to test a GPU container."
  fi
  phase_pass nvidia
}

# --- 3. docker --------------------------------------------------------------
phase_docker() {
  header "3. Docker Engine + Compose plugin"
  need_root
  if ((DRY_RUN)); then
    info "[dry-run] would add Docker's apt repo and install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin"
    info "[dry-run] docker run --rm hello-world; docker compose version"
    phase_pass docker
    return 0
  fi
  if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
    ok "Docker already installed: $(docker --version)"
    ok "Compose: $(docker compose version)"
  else
    info "Installing Docker from https://download.docker.com/linux/ubuntu (official docs)"
    run apt-get update -y
    run apt-get install -y ca-certificates curl
    run install -m 0755 -d /etc/apt/keyrings
    if ((DRY_RUN)); then
      info "[dry-run] add Docker apt repo and install docker-ce"
    else
      if [[ ! -f /etc/apt/keyrings/docker.asc ]]; then
        curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
        chmod a+r /etc/apt/keyrings/docker.asc
      fi
      tee /etc/apt/sources.list.d/docker.sources >/dev/null <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: $(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF
      apt-get update -y
      apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    fi
  fi
  run systemctl enable --now docker
  if ((DRY_RUN)); then
    info "[dry-run] docker run hello-world"
  else
    docker run --rm hello-world >/dev/null
    ok "hello-world"
  fi
  if ! docker compose version >/dev/null 2>&1; then
    phase_fail docker "docker compose plugin missing"
  fi
  ok "$(docker compose version)"
  if command -v nvidia-ctk >/dev/null 2>&1; then
    run nvidia-ctk runtime configure --runtime=docker
    run systemctl restart docker
    ok "nvidia-ctk runtime configured"
  fi
  local invoker="${SUDO_USER:-}"
  if [[ -n "${invoker}" && "${invoker}" != "root" ]]; then
    run usermod -aG docker "${invoker}"
    warn "User ${invoker} added to docker group (log out/in for it to apply). sudo docker still works."
  fi
  phase_pass docker
}

# --- firewall (ufw + DOCKER-USER) ------------------------------------------
ssh_listen_port() {
  local port
  port="$(awk '/^[Pp]ort[[:space:]]+[0-9]+/{print $2; exit}' /etc/ssh/sshd_config 2>/dev/null || true)"
  printf '%s' "${port:-22}"
}

valid_cidr() {
  python3 - "$1" <<'PY'
import ipaddress, sys
try:
    net = ipaddress.ip_network(sys.argv[1], strict=False)
except Exception:
    raise SystemExit(1)
if net.prefixlen == 0:
    raise SystemExit(1)
raise SystemExit(0)
PY
}

ufw_has_ssh_from() {
  local cidr="$1" port="$2"
  ufw status | grep -E "^${port}/tcp" | grep -q "${cidr}"
}

apply_docker_user_persist() {
  local cidr="$1"
  local conf_dir="/etc/media-stack"
  local conf="${conf_dir}/firewall.conf"
  local dest="/usr/local/sbin/media-stack-docker-user.sh"
  if ((DRY_RUN)); then
    info "[dry-run] write ${conf} LAN_SUBNET=${cidr}"
    info "[dry-run] install ${dest} and enable media-stack-docker-user.service"
    return 0
  fi
  mkdir -p "${conf_dir}"
  printf 'LAN_SUBNET=%s\n' "${cidr}" >"${conf}"
  chmod 644 "${conf}"
  install -m 0755 "${ROOT}/scripts/docker-user-firewall.sh" "${dest}"
  install -m 0644 "${ROOT}/systemd/media-stack-docker-user.service" /etc/systemd/system/media-stack-docker-user.service
  systemctl daemon-reload
  systemctl enable --now media-stack-docker-user.service
}

phase_firewall() {
  header "Firewall (ufw + Docker DOCKER-USER)"
  need_root
  local cidr ssh_port client_ip
  load_env
  info "Docker published ports skip ufw INPUT (DNAT in the nat table)."
  info "Docs: https://docs.docker.com/engine/network/packet-filtering-firewalls/"
  info "Restriction for those ports uses the DOCKER-USER chain:"
  info "https://docs.docker.com/engine/network/firewall-iptables/"
  info "Plex uses host networking, so it is filtered by ufw INPUT."
  if ((DRY_RUN)); then
    info "[dry-run] would prompt for LAN subnet, allow SSH from that subnet, refuse to enable ufw without an SSH rule,"
    info "[dry-run] allow app ports from the LAN, and install DOCKER-USER persist (RETURN for LAN, DROP otherwise)"
    phase_pass firewall
    return 0
  fi
  run apt-get install -y ufw iptables
  ssh_port="$(ssh_listen_port)"
  client_ip="${SSH_CLIENT%% *}"
  read_value "LAN subnet CIDR (example 192.168.1.0/24, no default)" cidr "${LAN_SUBNET:-}"
  if [[ -z "${cidr}" ]]; then
    die "LAN subnet is required"
  fi
  if ! valid_cidr "${cidr}"; then
    die "Not a usable CIDR (refuse 0.0.0.0/0): ${cidr}"
  fi
  env_set LAN_SUBNET "${cidr}"

  info "SSH listen port: ${ssh_port}"
  if [[ -n "${client_ip}" ]]; then
    info "Current SSH client: ${client_ip}"
    if ! python3 - "${client_ip}" "${cidr}" <<'PY'
import ipaddress, sys
ip = ipaddress.ip_address(sys.argv[1])
net = ipaddress.ip_network(sys.argv[2], strict=False)
raise SystemExit(0 if ip in net else 1)
PY
    then
      warn "SSH client ${client_ip} is outside ${cidr}; adding a host rule so this session is not dropped"
      run ufw allow from "${client_ip}" to any port "${ssh_port}" proto tcp comment 'media-stack-ssh-session'
    fi
  fi

  run ufw default deny incoming
  run ufw default allow outgoing
  run ufw allow from "${cidr}" to any port "${ssh_port}" proto tcp comment 'media-stack-ssh'
  local port
  for port in 32400 8080 9696 8989 7878 6767 19200 5055; do
    run ufw allow from "${cidr}" to any port "${port}" proto tcp comment "media-stack-${port}"
  done

  if ! ufw_has_ssh_from "${cidr}" "${ssh_port}"; then
    die "Refusing to enable ufw: no ${ssh_port}/tcp allow from ${cidr}. That would lock you out."
  fi
  ok "SSH allow from ${cidr} to ${ssh_port}/tcp is present"
  run ufw --force enable
  if ! ufw status | grep -qi 'Status: active'; then
    phase_fail firewall "ufw did not report active"
  fi
  ok "ufw active"

  apply_docker_user_persist "${cidr}"
  if ! iptables -S DOCKER-USER | grep -q 'comment media-stack'; then
    phase_fail firewall "DOCKER-USER is missing media-stack rules"
  fi
  if ! iptables -S DOCKER-USER | grep -q -- '-j DROP'; then
    phase_fail firewall "DOCKER-USER is missing the LAN drop rule"
  fi
  ok "DOCKER-USER allows ${cidr} and drops other forwarded Docker traffic"
  phase_pass firewall
}

# --- 4. scratch disks -------------------------------------------------------
select_disk() {
  local role="$1"
  local choice
  info "Available disk IDs:"
  local id
  for id in /dev/disk/by-id/*; do
    [[ -e "${id}" ]] || continue
    [[ "${id}" == *"-part"* ]] && continue
    printf '  %s -> %s\n' "${id}" "$(readlink -f "${id}" 2>/dev/null || true)"
  done
  echo
  lsblk -d -o NAME,SIZE,MODEL,TRAN,SERIAL
  echo
  read_value "Stable /dev/disk/by-id path for ${role}" choice ""
  if [[ ! -e "${choice}" && ${DRY_RUN} -eq 0 ]]; then
    die "Not a device: ${choice}"
  fi
  printf '%s' "${choice}"
}

ensure_fstab_line() {
  local uuid="$1" mountpoint="$2"
  local line
  line="UUID=${uuid} ${mountpoint} ext4 defaults,noatime,x-systemd.device-timeout=15 0 2"
  if grep -q " ${mountpoint} " /etc/fstab 2>/dev/null; then
    ok "fstab already has ${mountpoint}"
    return 0
  fi
  if ((DRY_RUN)); then
    info "[dry-run] fstab: ${line}"
    return 0
  fi
  printf '%s\n' "${line}" >>/etc/fstab
  ok "fstab added ${mountpoint} (no nofail — missing disk must not silently use the root NVMe)"
}

phase_scratch() {
  header "4. Scratch disks"
  need_root
  local d1 d2 uuid1 uuid2
  if ((DRY_RUN)); then
    info "[dry-run] would list /dev/disk/by-id, require typing ERASE-SCRATCH-DISKS, mkfs.ext4, fstab by UUID (no nofail)"
    write_scratch_dropin
    phase_pass scratch
    return 0
  fi
  if is_mount "${SCRATCH_INCOMPLETE}" && is_mount "${SCRATCH_TEMP}"; then
    assert_not_rootfs "${SCRATCH_INCOMPLETE}"
    assert_not_rootfs "${SCRATCH_TEMP}"
    if check_sentinel "${SCRATCH_INCOMPLETE}" "scratch-incomplete" && \
       check_sentinel "${SCRATCH_TEMP}" "scratch-temp"; then
      ok "Scratch mounts already present with sentinels"
      write_scratch_dropin
      phase_pass scratch
      return 0
    fi
  fi

  info "Disk 1 = SABnzbd incomplete. Disk 2 = FileFlows temp + Plex transcode."
  info "These are the two 2.5\" SATA SSDs, not the NVMe root, not RAID."
  d1="$(select_disk "SABnzbd incomplete (disk 1)")"
  d2="$(select_disk "FileFlows temp + Plex transcode (disk 2)")"
  if [[ "${d1}" == "${d2}" ]]; then
    die "Pick two different disks"
  fi
  info "Will FORMAT (erase all data):"
  info "  disk1 ${d1}"
  lsblk -o NAME,SIZE,MODEL,SERIAL,MOUNTPOINT "${d1}" || true
  info "  disk2 ${d2}"
  lsblk -o NAME,SIZE,MODEL,SERIAL,MOUNTPOINT "${d2}" || true
  if ((DRY_RUN)); then
    info "[dry-run] would require typing ERASE-SCRATCH-DISKS"
  else
    local phrase=""
    read -r -p "Type ERASE-SCRATCH-DISKS to format both disks: " phrase
    if [[ "${phrase}" != "ERASE-SCRATCH-DISKS" ]]; then
      die "Aborted. Phrase did not match."
    fi
    wipefs -a "${d1}" || true
    wipefs -a "${d2}" || true
    mkfs.ext4 -F -L scratch-inc "${d1}"
    mkfs.ext4 -F -L scratch-tmp "${d2}"
  fi
  uuid1="$(blkid -s UUID -o value "${d1}" 2>/dev/null || echo dry-run-uuid1)"
  uuid2="$(blkid -s UUID -o value "${d2}" 2>/dev/null || echo dry-run-uuid2)"
  run mkdir -p "${SCRATCH_INCOMPLETE}" "${SCRATCH_TEMP}"
  ensure_fstab_line "${uuid1}" "${SCRATCH_INCOMPLETE}"
  ensure_fstab_line "${uuid2}" "${SCRATCH_TEMP}"
  if ((DRY_RUN)); then
    info "[dry-run] mount ${SCRATCH_INCOMPLETE} ${SCRATCH_TEMP}"
  else
    systemctl daemon-reload
    mount "${SCRATCH_INCOMPLETE}"
    mount "${SCRATCH_TEMP}"
    assert_not_rootfs "${SCRATCH_INCOMPLETE}"
    assert_not_rootfs "${SCRATCH_TEMP}"
    local f1 f2 h1 h2
    f1="${SCRATCH_INCOMPLETE}/.write-test"
    f2="${SCRATCH_TEMP}/.write-test"
    dd if=/dev/urandom of="${f1}" bs=1M count=32 status=none
    dd if=/dev/urandom of="${f2}" bs=1M count=32 status=none
    sync
    h1="$(sha256sum "${f1}" | awk '{print $1}')"
    h2="$(sha256sum "${f2}" | awk '{print $1}')"
    dd if="${f1}" of=/dev/null bs=1M status=none
    dd if="${f2}" of=/dev/null bs=1M status=none
    [[ "$(sha256sum "${f1}" | awk '{print $1}')" == "${h1}" ]] || die "scratch disk 1 write test failed"
    [[ "$(sha256sum "${f2}" | awk '{print $1}')" == "${h2}" ]] || die "scratch disk 2 write test failed"
    rm -f "${f1}" "${f2}"
    ok "Write tests passed"
    write_sentinel "${SCRATCH_INCOMPLETE}" "scratch-incomplete"
    write_sentinel "${SCRATCH_TEMP}" "scratch-temp"
  fi
  write_scratch_dropin
  phase_pass scratch
}

write_scratch_dropin() {
  local dest="/etc/systemd/system/docker.service.d/media-stack-mounts.conf"
  if ((DRY_RUN)); then
    info "[dry-run] install ${dest}"
    return 0
  fi
  mkdir -p /etc/systemd/system/docker.service.d
  cp "${ROOT}/systemd/docker-media-stack-mounts.conf" "${dest}"
  systemctl daemon-reload
  ok "docker.service requires scratch + media mounts"
}

# --- 5. nfs -----------------------------------------------------------------
phase_nfs() {
  header "5. NFS (Synology NFSv4.0)"
  need_root
  local nas_ip nas_export nfs_domain
  if ((DRY_RUN)); then
    info "[dry-run] would prompt for NAS IP (blank default), set idmapd Domain, mount vers=4.0, test read/write/hardlink"
    phase_pass nfs
    return 0
  fi
  run apt-get install -y nfs-common
  load_env
  read_value "Synology IP address (no default)" nas_ip "${NAS_IP:-}"
  if [[ -z "${nas_ip}" ]]; then
    die "NAS IP is required"
  fi
  read_value "Export path (example /volume1/media)" nas_export "${NAS_EXPORT:-/volume1/media}"
  read_value "NFSv4 domain (must match DSM Control Panel > File Services > NFS > Advanced Settings)" nfs_domain "${NFS_DOMAIN:-localdomain}"
  env_set NAS_IP "${nas_ip}"
  env_set NAS_EXPORT "${nas_export}"
  env_set NFS_DOMAIN "${nfs_domain}"

  if ((DRY_RUN)); then
    info "[dry-run] set Domain = ${nfs_domain} in /etc/idmapd.conf"
    info "[dry-run] mount ${nas_ip}:${nas_export} -> ${MEDIA_ROOT} vers=4.0"
  else
    if grep -q '^Domain' /etc/idmapd.conf 2>/dev/null; then
      sed -i "s/^Domain.*/Domain = ${nfs_domain}/" /etc/idmapd.conf
    else
      if grep -q '^\[General\]' /etc/idmapd.conf; then
        sed -i "/^\[General\]/a Domain = ${nfs_domain}" /etc/idmapd.conf
      else
        printf '[General]\nDomain = %s\n' "${nfs_domain}" >>/etc/idmapd.conf
      fi
    fi
    systemctl enable --now nfs-idmapd.service 2>/dev/null || systemctl enable --now nfs-client.target || true
    mkdir -p "${MEDIA_ROOT}"
    local fstab_line
    fstab_line="${nas_ip}:${nas_export} ${MEDIA_ROOT} nfs vers=4.0,rw,_netdev,hard,timeo=600,retrans=2,noatime,rsize=1048576,wsize=1048576,x-systemd.after=network-online.target,x-systemd.requires=network-online.target 0 0"
    if grep -q " ${MEDIA_ROOT} " /etc/fstab; then
      ok "fstab already has ${MEDIA_ROOT}"
    else
      printf '%s\n' "${fstab_line}" >>/etc/fstab
    fi
    systemctl daemon-reload
    mount "${MEDIA_ROOT}"
    findmnt "${MEDIA_ROOT}"
    if ! findmnt -n -o OPTIONS --target "${MEDIA_ROOT}" | grep -q 'vers=4.0'; then
      warn "Mount options do not show vers=4.0; check findmnt output above"
    else
      ok "NFSv4.0 mount"
    fi
    local t="${MEDIA_ROOT}/.media-stack-nfs-test"
    echo "nfs-write-test" >"${t}"
    grep -qx "nfs-write-test" "${t}" || die "NFS write/read failed"
    ln "${t}" "${t}.hl"
    local i1 i2
    i1="$(stat -c '%i' "${t}")"
    i2="$(stat -c '%i' "${t}.hl")"
    if [[ "${i1}" != "${i2}" ]]; then
      die "Hardlink test failed (inodes ${i1} vs ${i2}). Imports would copy instead of hardlink."
    fi
    rm -f "${t}" "${t}.hl"
    ok "NFS read, write, and hardlink"
  fi
  write_scratch_dropin
  phase_pass nfs
}

# --- 6. folders -------------------------------------------------------------
phase_folders() {
  header "6. Folders and permissions"
  need_root
  load_env
  info "Match PUID/PGID to the Synology media user. On the NAS run: id <media user>"
  info "DSM treats UIDs 0-1023 as system accounts (custom permissions ignored)."
  info "https://kb.synology.com/en-us/DSM/tutorial/UID_GID_reserved_by_Synology"
  info "Defaults 1026:65536 are only typical first extra user + first local group."
  if ((DRY_RUN)); then
    info "[dry-run] would prompt for PUID/PGID/MEDIA_USER (default ${PUID}:${PGID} ${MEDIA_USER})"
    info "[dry-run] would create that account, lowercase movies/tv/usenet tree, chown, scratch sentinels"
    phase_pass folders
    return 0
  fi
  local entered_puid entered_pgid entered_user
  read_value "PUID from Synology id <user> (numeric UID)" entered_puid "${PUID}"
  read_value "PGID from Synology id <user> (numeric GID)" entered_pgid "${PGID}"
  read_value "Linux account name to create/use" entered_user "${MEDIA_USER}"
  PUID="${entered_puid}"
  PGID="${entered_pgid}"
  MEDIA_USER="${entered_user}"
  MEDIA_GROUP="${MEDIA_GROUP:-media}"
  if [[ ! "${PUID}" =~ ^[0-9]+$ || ! "${PGID}" =~ ^[0-9]+$ ]]; then
    die "PUID and PGID must be numeric"
  fi
  if ((PUID < 1024)); then
    die "PUID ${PUID} is in Synology's system range 0-1023. Use a DSM local user (1024-20000)."
  fi
  env_set PUID "${PUID}"
  env_set PGID "${PGID}"
  env_set MEDIA_USER "${MEDIA_USER}"
  env_set MEDIA_GROUP "${MEDIA_GROUP}"
  if ! getent group "${MEDIA_GROUP}" >/dev/null; then
    if getent group "${PGID}" >/dev/null; then
      MEDIA_GROUP="$(getent group "${PGID}" | cut -d: -f1)"
      warn "GID ${PGID} already belongs to group ${MEDIA_GROUP}; using that name"
    else
      run groupadd -g "${PGID}" "${MEDIA_GROUP}"
    fi
  else
    ok "group ${MEDIA_GROUP} exists"
  fi
  if ! id -u "${MEDIA_USER}" >/dev/null 2>&1; then
    run useradd -M -s /usr/sbin/nologin -u "${PUID}" -g "${PGID}" "${MEDIA_USER}"
  else
    ok "user ${MEDIA_USER} exists ($(id "${MEDIA_USER}"))"
  fi
  local uid gid
  uid="$(id -u "${MEDIA_USER}")"
  gid="$(id -g "${MEDIA_USER}")"
  if [[ "${uid}" != "${PUID}" || "${gid}" != "${PGID}" ]]; then
    die "Host ${MEDIA_USER} is ${uid}:${gid}, but PUID:PGID is ${PUID}:${PGID}"
  fi
  info "Match this UID:GID on the Synology user (AUTH_SYS). DSM local users are 1024-20000; UIDs 0-1023 are system accounts."

  if ! is_mount "${MEDIA_ROOT}"; then
    die "${MEDIA_ROOT} is not mounted"
  fi
  if ! is_mount "${SCRATCH_INCOMPLETE}" || ! is_mount "${SCRATCH_TEMP}"; then
    die "Scratch mounts missing"
  fi
  assert_not_rootfs "${SCRATCH_INCOMPLETE}"
  assert_not_rootfs "${SCRATCH_TEMP}"

  local dirs=(
    "${CONFIG_ROOT}/plex"
    "${CONFIG_ROOT}/sabnzbd"
    "${CONFIG_ROOT}/prowlarr"
    "${CONFIG_ROOT}/sonarr"
    "${CONFIG_ROOT}/radarr"
    "${CONFIG_ROOT}/bazarr"
    "${CONFIG_ROOT}/fileflows/data"
    "${CONFIG_ROOT}/fileflows/logs"
    "${CONFIG_ROOT}/recyclarr"
    "${CONFIG_ROOT}/seerr"
    "${MEDIA_ROOT}/movies"
    "${MEDIA_ROOT}/tv"
    "${MEDIA_ROOT}/usenet/complete"
    "${MEDIA_ROOT}/usenet/watch"
    "${MEDIA_ROOT}/.recycle"
    "${SCRATCH_TEMP}/plex-transcode"
    "${SCRATCH_TEMP}/fileflows"
  )
  local d
  for d in "${dirs[@]}"; do
    run mkdir -p "${d}"
  done
  run cp -n "${ROOT}/templates/recyclarr/recyclarr.yml" "${CONFIG_ROOT}/recyclarr/recyclarr.yml"
  run cp -n "${ROOT}/templates/recyclarr/recyclarr-hd-only.yml" "${CONFIG_ROOT}/recyclarr/recyclarr-hd-only.yml"
  run cp -n "${ROOT}/templates/recyclarr/settings.yml" "${CONFIG_ROOT}/recyclarr/settings.yml"
  if ((DRY_RUN)); then
    info "[dry-run] chown ${PUID}:${PGID}"
  else
    chown -R "${PUID}:${PGID}" "${CONFIG_ROOT}"
    chown -R "${PUID}:${PGID}" \
      "${MEDIA_ROOT}/movies" "${MEDIA_ROOT}/tv" "${MEDIA_ROOT}/usenet" "${MEDIA_ROOT}/.recycle" \
      "${SCRATCH_INCOMPLETE}" "${SCRATCH_TEMP}"
    chmod -R u+rwX,g+rwX,o-rwx \
      "${MEDIA_ROOT}/movies" "${MEDIA_ROOT}/tv" "${MEDIA_ROOT}/usenet" "${MEDIA_ROOT}/.recycle" \
      "${SCRATCH_INCOMPLETE}" "${SCRATCH_TEMP}" || true
    write_sentinel "${SCRATCH_INCOMPLETE}" "scratch-incomplete"
    write_sentinel "${SCRATCH_TEMP}" "scratch-temp"
    write_sentinel "${SCRATCH_TEMP}/plex-transcode" "scratch-temp"
    write_sentinel "${SCRATCH_TEMP}/fileflows" "scratch-temp"
  fi
  ok "Lowercase tree: movies, tv, usenet/complete, usenet/watch"
  phase_pass folders
}

# --- 7. secrets -------------------------------------------------------------
phase_secrets() {
  header "7. Secrets (.env mode 600)"
  load_env
  if ((DRY_RUN)); then
    info "[dry-run] would prompt with read -s and write .env mode 600 (secrets not logged)"
    phase_pass secrets
    return 0
  fi
  if [[ ! -f "${ENV_FILE}" ]]; then
    if ((DRY_RUN)); then
      info "[dry-run] cp .env.example .env"
    else
      cp "${ROOT}/.env.example" "${ENV_FILE}"
      chmod 600 "${ENV_FILE}"
    fi
  fi
  local claim sab_name sab_host sab_port sab_user sab_pass sab_conn sab_ssl recyc
  info "Plex claim tokens expire in about 4 minutes. Get one at https://plex.tv/claim just before first start,"
  info "or leave blank and paste it later, then recreate the plex container."
  read_secret "Plex claim token (hidden, empty ok): " claim
  read_value "Usenet server display name" sab_name "${SAB_SERVER_NAME:-news}"
  read_value "Usenet server hostname" sab_host "${SAB_SERVER_HOST:-}"
  read_value "Usenet port" sab_port "${SAB_SERVER_PORT:-563}"
  read_secret "Usenet username (hidden): " sab_user
  read_secret "Usenet password (hidden): " sab_pass
  read_value "Usenet connections" sab_conn "${SAB_SERVER_CONNECTIONS:-20}"
  read_value "Usenet SSL 1 or 0" sab_ssl "${SAB_SERVER_SSL:-1}"
  if [[ -z "${RECYCLARR_API_KEY:-}" || "${RECYCLARR_API_KEY}" == change-me* ]]; then
    if ((DRY_RUN)); then
      recyc="dry-run-recyclarr-api-key-32-chars-min"
    else
      recyc="$(python3 -c 'import secrets; print(secrets.token_hex(24))')"
    fi
  else
    recyc="${RECYCLARR_API_KEY}"
  fi
  env_set PUID "${PUID}"
  env_set PGID "${PGID}"
  env_set TZ "${TZ}"
  env_set CONFIG_ROOT "./config"
  env_set MEDIA_ROOT "${MEDIA_ROOT}"
  env_set SCRATCH_INCOMPLETE "${SCRATCH_INCOMPLETE}"
  env_set SCRATCH_TEMP "${SCRATCH_TEMP}"
  env_set LAN_BIND "${LAN_BIND}"
  env_set RECYCLARR_API_KEY "${recyc}"
  env_set PLEX_CLAIM "${claim}"
  env_set SAB_SERVER_NAME "${sab_name}"
  env_set SAB_SERVER_HOST "${sab_host}"
  env_set SAB_SERVER_PORT "${sab_port}"
  env_set SAB_SERVER_USERNAME "${sab_user}"
  env_set SAB_SERVER_PASSWORD "${sab_pass}"
  env_set SAB_SERVER_CONNECTIONS "${sab_conn}"
  env_set SAB_SERVER_SSL "${sab_ssl}"
  if ((DRY_RUN)); then
    ok ".env would be mode 600"
  else
    chmod 600 "${ENV_FILE}"
    ok ".env written (mode $(stat -c '%a' "${ENV_FILE}"))"
  fi
  log "Secrets phase completed (values not logged)"
  phase_pass secrets
}

# --- 8. containers ----------------------------------------------------------
start_one() {
  local service="$1"
  local url="$2"
  info "Starting ${service}"
  if ((DRY_RUN)); then
    info "[dry-run] docker compose up -d ${service}"
    return 0
  fi
  compose up -d "${service}"
  if ! wait_healthy "${service}" 180; then
    docker logs --tail 80 "${service}" || true
    die "${service} did not become healthy"
  fi
  if [[ -n "${url}" ]]; then
    if wait_http "${url}" 60; then
      ok "${service} HTTP ${url}"
    else
      die "${service} HTTP check failed: ${url}"
    fi
  else
    ok "${service} healthy"
  fi
}

phase_containers() {
  header "8. Containers (one at a time)"
  load_env
  if ((DRY_RUN)); then
    info "[dry-run] would start sabnzbd, prowlarr, sonarr, radarr, bazarr, recyclarr, fileflows, plex, seerr"
    info "[dry-run] would wait for healthchecks and wire APIs (keys never logged)"
    print_manual_steps
    phase_pass containers
    return 0
  fi
  if [[ ! -f "${ENV_FILE}" ]]; then
    die "Run --phase secrets first"
  fi
  if ! is_mount "${MEDIA_ROOT}" || ! is_mount "${SCRATCH_INCOMPLETE}" || ! is_mount "${SCRATCH_TEMP}"; then
    die "Mounts missing; run nfs and scratch phases"
  fi
  assert_not_rootfs "${SCRATCH_INCOMPLETE}"
  assert_not_rootfs "${SCRATCH_TEMP}"
  if ! check_sentinel "${SCRATCH_INCOMPLETE}" "scratch-incomplete"; then
    die "Missing scratch-incomplete sentinel"
  fi
  cd "${ROOT}"
  if ((DRY_RUN)); then
    info "[dry-run] docker compose config"
  else
    compose config >/dev/null
    ok "docker compose config"
  fi

  start_one sabnzbd "http://127.0.0.1:8080/api?mode=version"
  wire_sabnzbd || warn "SABnzbd wiring incomplete"

  start_one prowlarr "http://127.0.0.1:9696/ping"
  start_one sonarr "http://127.0.0.1:8989/ping"
  start_one radarr "http://127.0.0.1:7878/ping"

  local sab_key sonarr_key radarr_key prow_key baz_key seerr_key
  sab_key="$(read_sab_key || true)"
  sonarr_key="$(xml_api_key "${CONFIG_ROOT}/sonarr/config.xml" || true)"
  radarr_key="$(xml_api_key "${CONFIG_ROOT}/radarr/config.xml" || true)"
  prow_key="$(xml_api_key "${CONFIG_ROOT}/prowlarr/config.xml" || true)"
  if [[ -z "${sonarr_key}" || -z "${radarr_key}" || -z "${sab_key}" ]]; then
    warn "Waiting a few seconds for config.xml / sabnzbd.ini"
    sleep 5
    sab_key="$(read_sab_key || true)"
    sonarr_key="$(xml_api_key "${CONFIG_ROOT}/sonarr/config.xml" || true)"
    radarr_key="$(xml_api_key "${CONFIG_ROOT}/radarr/config.xml" || true)"
    prow_key="$(xml_api_key "${CONFIG_ROOT}/prowlarr/config.xml" || true)"
  fi

  if ((DRY_RUN)); then
    info "[dry-run] wire root folders, SAB download client, Prowlarr apps"
  else
    if [[ -n "${sonarr_key}" && -n "${sab_key}" ]]; then
      wire_root_folder "http://127.0.0.1:8989" "${sonarr_key}" "/data/tv"
      wire_download_client "http://127.0.0.1:8989" "${sonarr_key}" "${sab_key}"
      ok "Sonarr root folder + SABnzbd"
    else
      warn "Could not read Sonarr/SABnzbd API keys"
    fi
    if [[ -n "${radarr_key}" && -n "${sab_key}" ]]; then
      wire_root_folder "http://127.0.0.1:7878" "${radarr_key}" "/data/movies"
      wire_download_client "http://127.0.0.1:7878" "${radarr_key}" "${sab_key}"
      ok "Radarr root folder + SABnzbd"
    fi
    if [[ -n "${prow_key}" && -n "${sonarr_key}" && -n "${radarr_key}" ]]; then
      wire_prowlarr_app "${prow_key}" "Sonarr" "Sonarr" "SonarrSettings" "http://sonarr:8989" "${sonarr_key}" "5000,5010,5020,5030,5040,5045,5050"
      wire_prowlarr_app "${prow_key}" "Radarr" "Radarr" "RadarrSettings" "http://radarr:7878" "${radarr_key}" "2000,2010,2020,2030,2040,2045,2050,2060,2070,2080"
      ok "Prowlarr -> Sonarr/Radarr"
    fi
  fi

  start_one bazarr "http://127.0.0.1:6767/api/system/health"
  baz_key="$(read_bazarr_key || true)"
  if [[ -n "${baz_key}" && -n "${sonarr_key}" && -n "${radarr_key}" ]]; then
    if wire_bazarr "${baz_key}" "${sonarr_key}" "${radarr_key}"; then
      ok "Bazarr -> Sonarr/Radarr"
    else
      warn "Bazarr wiring failed"
    fi
  else
    warn "Bazarr key not found; set Sonarr/Radarr in the UI"
  fi

  if [[ -n "${sonarr_key}" && -n "${radarr_key}" ]]; then
    write_recyclarr_secrets "${sonarr_key}" "${radarr_key}"
  fi
  start_one recyclarr ""
  start_one fileflows "http://127.0.0.1:19200/"
  start_one plex "http://127.0.0.1:32400/identity"
  start_one seerr "http://127.0.0.1:5055/api/v1/settings/public"
  seerr_key="$(read_seerr_key || true)"
  if [[ -n "${seerr_key}" && -n "${sonarr_key}" && -n "${radarr_key}" ]]; then
    wire_seerr_arrs "${seerr_key}" "${sonarr_key}" "${radarr_key}" || true
  else
    warn "Seerr Plex + admin account must be completed in the wizard"
  fi
  print_manual_steps
  phase_pass containers
}

# --- 9. summary -------------------------------------------------------------
phase_summary() {
  header "9. Summary"
  load_env
  local ip
  ip="$(host_ip)"
  if ((DRY_RUN)); then
    info "[dry-run] would print LAN URLs for host ${ip} and re-run HTTP/mount checks"
    phase_pass summary
    return 0
  fi
  printf '\n%bLAN URLs%b (host %s)\n' "${C_BOLD}" "${C_RESET}" "${ip}"
  cat <<EOF
  Plex        http://${ip}:32400/web
  SABnzbd     http://${ip}:8080
  Prowlarr    http://${ip}:9696
  Sonarr      http://${ip}:8989
  Radarr      http://${ip}:7878
  Bazarr      http://${ip}:6767
  FileFlows   http://${ip}:19200
  Seerr       http://${ip}:5055
  Recyclarr   no UI (docker logs recyclarr / docker exec recyclarr recyclarr sync)
EOF
  echo
  info "Mounts"
  findmnt "${MEDIA_ROOT}" || fail "${MEDIA_ROOT} not mounted"
  findmnt "${SCRATCH_INCOMPLETE}" || fail "${SCRATCH_INCOMPLETE} not mounted"
  findmnt "${SCRATCH_TEMP}" || fail "${SCRATCH_TEMP} not mounted"
  if is_mount "${SCRATCH_INCOMPLETE}"; then
    assert_not_rootfs "${SCRATCH_INCOMPLETE}" || true
    if check_sentinel "${SCRATCH_INCOMPLETE}" "scratch-incomplete"; then
      ok "incomplete sentinel"
    else
      fail "incomplete sentinel"
    fi
  fi
  if is_mount "${SCRATCH_TEMP}"; then
    assert_not_rootfs "${SCRATCH_TEMP}" || true
    if check_sentinel "${SCRATCH_TEMP}" "scratch-temp"; then
      ok "temp sentinel"
    else
      fail "temp sentinel"
    fi
  fi
  echo
  info "Container health"
  if command -v docker >/dev/null 2>&1; then
    docker ps --filter "label=com.docker.compose.project=media-stack" --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}' || \
      docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
  fi
  echo
  info "HTTP checks"
  local svc url
  for svc in \
    "plex|http://127.0.0.1:32400/identity" \
    "sabnzbd|http://127.0.0.1:8080/api?mode=version" \
    "prowlarr|http://127.0.0.1:9696/ping" \
    "sonarr|http://127.0.0.1:8989/ping" \
    "radarr|http://127.0.0.1:7878/ping" \
    "bazarr|http://127.0.0.1:6767/" \
    "fileflows|http://127.0.0.1:19200/" \
    "seerr|http://127.0.0.1:5055/api/v1/settings/public"; do
    url="${svc#*|}"
    svc="${svc%%|*}"
    if curl -fsS --max-time 5 -o /dev/null "${url}"; then
      ok "${svc} ${url}"
    else
      fail "${svc} ${url}"
    fi
  done
  print_manual_steps
  phase_pass summary
}

run_named_phase() {
  local name="$1"
  case "${name}" in
    preflight) phase_preflight ;;
    nvidia) phase_nvidia ;;
    docker) phase_docker ;;
    scratch) phase_scratch ;;
    nfs) phase_nfs ;;
    folders) phase_folders ;;
    secrets) phase_secrets ;;
    containers) phase_containers ;;
    summary) phase_summary ;;
    firewall) phase_firewall ;;
    *) die "Unknown phase: ${name}" ;;
  esac
}

if [[ "${PHASE}" != "all" ]]; then
  run_named_phase "${PHASE}"
  exit 0
fi

phase_preflight
offer_next nvidia
phase_nvidia
offer_next docker
phase_docker
offer_next firewall
phase_firewall
offer_next scratch
phase_scratch
offer_next nfs
phase_nfs
offer_next folders
phase_folders
offer_next secrets
phase_secrets
offer_next containers
phase_containers
offer_next summary
phase_summary
