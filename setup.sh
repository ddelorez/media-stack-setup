#!/usr/bin/env bash
# Phased, idempotent setup for the LAN-only Usenet media stack.
# Usage: sudo ./setup.sh
#        sudo ./setup.sh --phase preflight
#        sudo ./setup.sh --dry-run --phase nvidia
set -eEuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/scripts/lib.sh"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/scripts/wire.sh"

trap 'on_unexpected_err "$LINENO" "$BASH_COMMAND"' ERR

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
                                  (never skips the scratch-disk erase phrase;
                                   existing scratch filesystems are reused)

Phases:
  preflight  nvidia  docker  scratch  nfs  folders  secrets  containers  summary

Logs: ./logs/setup.log  (secret values are stripped)

If a step says reboot (NVIDIA driver), that is normal. After reboot, run the
exact sudo ./setup.sh --phase nvidia command it printed — not a guess.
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

PHASE_BLURB() {
  case "$1" in
    preflight) printf '%s' "check Ubuntu, install helper programs, look at disks/network/GPU" ;;
    nvidia) printf '%s' "install the NVIDIA graphics driver (you may need to reboot once)" ;;
    docker) printf '%s' "install Docker (the program that runs the media apps in containers)" ;;
    scratch) printf '%s' "attach the two SATA SSDs as fast scratch disks" ;;
    nfs) printf '%s' "connect the Synology NAS library over the network (NFS)" ;;
    folders) printf '%s' "create folders and match the NAS user ID numbers" ;;
    secrets) printf '%s' "store passwords and API tokens in a private .env file" ;;
    containers) printf '%s' "download and start the apps (Plex, SABnzbd, Sonarr, …)" ;;
    summary) printf '%s' "print LAN web addresses and re-check health" ;;
    *) printf '%s' "$1" ;;
  esac
}

offer_next() {
  local next="$1"
  if [[ "${PHASE}" != "all" ]]; then
    info "This run was only --phase ${PHASE}. To do the next step (${next}: $(PHASE_BLURB "${next}")):"
    info "  $(next_phase_command "${next}")"
    return 0
  fi
  if ((DRY_RUN)); then
    info "Next phase would be: ${next} ($(PHASE_BLURB "${next}"))"
    return 0
  fi
  if ((ASSUME_YES)); then
    return 0
  fi
  printf '\n'
  info "Next step is '${next}': $(PHASE_BLURB "${next}")"
  info "Type y and Enter to continue, or just Enter to stop here (nothing is lost)."
  if confirm_continue "Run next phase (${next})? [y/N]"; then
    return 0
  fi
  SETUP_HANDLED_EXIT=1
  stop_summary \
    "You chose to stop before '${next}'." \
    "No. This is a normal pause. Finished steps stay done." \
    "$(next_phase_command "${next}")"
  exit 0
}

doc_see() {
  warn "See docs/ubuntu-install.md — $*"
}

preflight_firmware() {
  local sb
  if [[ -d /sys/firmware/efi ]]; then
    ok "Firmware: UEFI"
  else
    warn "Firmware is not UEFI (no /sys/firmware/efi). This project expects UEFI boot."
    doc_see "BIOS/UEFI (HP Omen)"
  fi
  if command -v mokutil >/dev/null 2>&1; then
    sb="$(mokutil --sb-state 2>/dev/null || true)"
    if echo "${sb}" | grep -qi 'SecureBoot enabled'; then
      ok "Secure Boot enabled (ubuntu-drivers installs signed modules by default)"
    elif echo "${sb}" | grep -qi 'SecureBoot disabled'; then
      ok "Secure Boot disabled (unsigned DKMS NVIDIA modules can load)"
    elif [[ -n "${sb}" ]]; then
      info "Secure Boot: ${sb}"
    fi
  fi
}

preflight_ssh() {
  if dpkg -s openssh-server >/dev/null 2>&1; then
    ok "openssh-server installed"
  else
    warn "openssh-server is not installed. Tick Install OpenSSH server in the installer, or apt install it."
    doc_see "Installer choices (SSH)"
  fi
  if systemctl is-active --quiet ssh 2>/dev/null || systemctl is-active --quiet sshd 2>/dev/null; then
    ok "SSH service is active"
  else
    warn "SSH service is not active."
    doc_see "Installer choices (SSH) / First boot"
  fi
}

preflight_disks() {
  python3 - <<'PY' || true
import json, subprocess, sys

def warn(msg, section):
    print(f"WARN|{msg}|{section}", flush=True)

def ok(msg):
    print(f"OK|{msg}", flush=True)

try:
    raw = subprocess.check_output(
        ["lsblk", "-J", "-o", "NAME,TYPE,FSTYPE,MOUNTPOINT,TRAN,SIZE"],
        text=True,
    )
except Exception as e:
    warn(f"lsblk failed: {e}", "Installer choices (disks)")
    sys.exit(0)

data = json.loads(raw).get("blockdevices") or []
sata_disks = []
issues = []

def walk(dev, disk_tran, disk_name):
    tran = dev.get("tran") or disk_tran
    name = dev.get("name")
    dtype = dev.get("type")
    if dtype == "disk":
        disk_tran, disk_name = tran, name
        if disk_tran == "sata":
            sata_disks.append(name)
    if disk_tran == "sata":
        mp = dev.get("mountpoint") or ""
        fs = dev.get("fstype") or ""
        if fs or mp:
            issues.append((disk_name, name, fs, mp))
    for ch in dev.get("children") or []:
        walk(ch, disk_tran, disk_name)

for d in data:
    walk(d, d.get("tran"), d.get("name"))

if not sata_disks:
    warn(
        "No SATA disks visible. Scratch phase expects two ~500 GB SATA SSDs (blank or already formatted).",
        "Installer choices (disks — NVMe only)",
    )
else:
    ok(f"SATA disks: {', '.join(sata_disks)}")
    if len(sata_disks) < 2:
        warn(
            f"Expected two SATA SSDs for scratch; found {len(sata_disks)}.",
            "Installer choices (disks — NVMe only)",
        )

seen = set()
for disk_name, name, fs, mp in issues:
    key = (disk_name, name, fs, mp)
    if key in seen:
        continue
    seen.add(key)
    extra = []
    if fs:
        extra.append(f"fstype={fs}")
    if mp:
        extra.append(f"mounted on {mp}")
    warn(
        f"SATA disk {disk_name} ({name}) is already partitioned or mounted ({', '.join(extra)}). "
        "Scratch phase can reuse an existing filesystem (default) or reformat after ERASE-SCRATCH-DISKS.",
        "Installer choices (disks — NVMe only)",
    )

try:
    src = subprocess.check_output(["findmnt", "-n", "-o", "SOURCE", "/"], text=True).strip()
except Exception:
    src = ""
if src:
    try:
        tree = subprocess.check_output(
            ["lsblk", "-s", "-n", "-o", "NAME,TYPE,TRAN", src],
            text=True,
        )
    except Exception:
        tree = ""
    trans = {line.split()[-1] for line in tree.splitlines() if line.strip()}
    if "nvme" in trans:
        ok(f"Root {src} is on NVMe")
    elif trans:
        warn(
            f"Root {src} does not look like NVMe (lsblk: {tree.strip()!r}). OS should be on the 512 GB NVMe only.",
            "Installer choices (disks — NVMe only)",
        )
PY
}

preflight_nics() {
  python3 - <<'PY' || true
import os, pathlib, subprocess

SECTION = "5G USB-C NIC (UniFi UACC-Adapter-RJ45-USBC-5GE)"

def warn(msg, section=SECTION):
    print(f"WARN|{msg}|{section}", flush=True)

def ok(msg):
    print(f"OK|{msg}", flush=True)

def info(msg):
    print(f"INFO|{msg}", flush=True)

def run(cmd):
    try:
        return subprocess.check_output(cmd, text=True, stderr=subprocess.STDOUT)
    except Exception as e:
        return str(e)

lsusb = run(["lsusb"])
if "0bda:8157" in lsusb.lower():
    ok("lsusb: Realtek RTL8157 UniFi 5G adapter ID 0bda:8157")
else:
    warn(
        "lsusb did not show 0bda:8157 (UniFi 5G Ethernet Adapter / RTL8157). "
        "Plug UACC-Adapter-RJ45-USBC-5GE into a USB 3.2 Gen 2 (10 Gbps) port."
    )
    for line in lsusb.splitlines():
        if "realtek" in line.lower() or "8157" in line.lower():
            info(line.strip())

usb_ifaces = []
for p in pathlib.Path("/sys/class/net").iterdir():
    if p.name == "lo":
        continue
    dev = p / "device"
    if not dev.exists():
        continue
    target = os.path.realpath(dev)
    if "usb" in target.lower():
        usb_ifaces.append(p.name)

default_if = ""
route = run(["ip", "-4", "route", "show", "default"])
first = route.splitlines()[0] if route.strip() else ""
parts = first.split()
if "dev" in parts:
    default_if = parts[parts.index("dev") + 1]

if usb_ifaces:
    ok("USB network interfaces: " + ", ".join(usb_ifaces))
    if default_if and default_if in usb_ifaces:
        ok(f"Default route uses USB NIC {default_if}")
    else:
        warn(
            f"Default IPv4 route is {default_if or '(none)'}, not a USB NIC ({', '.join(usb_ifaces)}). "
            "The UniFi 5G adapter should be the primary LAN path."
        )
else:
    warn(
        "No USB-attached NIC in /sys/class/net. Plug the UniFi 5G adapter into a 10 Gbps USB-C port."
    )

check_ifaces = list(usb_ifaces)
if default_if and default_if not in check_ifaces:
    check_ifaces.append(default_if)

saw_5g = False
for iface in check_ifaces:
    et = run(["ethtool", iface])
    ei = run(["ethtool", "-i", iface])
    driver = speed = ""
    for line in ei.splitlines():
        if line.lower().startswith("driver:"):
            driver = line.split(":", 1)[-1].strip()
            info(f"{iface} driver: {driver}")
    for line in et.splitlines():
        if "Speed:" in line:
            speed = line.split(":", 1)[-1].strip()
            info(f"{iface} {line.strip()}")
    if driver == "cdc_ncm":
        warn(
            f"{iface} is bound to cdc_ncm, not r8152. Stock Ubuntu 26.04 is kernel 7.0; "
            "in-tree RTL8157 support is Linux 7.1+. See docs/ubuntu-install.md fallback (Realtek r8152)."
        )
    if "5000" in speed.replace(" ", ""):
        saw_5g = True
        ok(f"{iface} Ethernet link {speed}")
    elif speed and iface in usb_ifaces:
        warn(
            f"{iface} Ethernet Speed is {speed}, expected 5000Mb/s on a 5G switch/AP "
            "(or 2500Mb/s/1000Mb/s only if the far end is slower)."
        )

if usb_ifaces and not saw_5g:
    warn("UniFi 5G adapter is not reporting a 5000Mb/s Ethernet link.")
PY
}

# --- 1. preflight -----------------------------------------------------------
phase_preflight() {
  CURRENT_PHASE="preflight"
  header "1. Preflight"
  local os_id os_ver ufw_status kind msg section
  phase_intro "Preflight" \
    "This first step only checks the computer and installs small helper programs (curl, python3, disk tools, …)." \
    "It does not format disks, does not install NVIDIA or Docker, and does not change your media files." \
    "You should see [ok] / [warn] lines. Warnings are hints, not a crash." \
    "If a required program is missing, the script uses Ubuntu's package installer (apt) to add it."
  info "Bare-metal Ubuntu 26.04 install (step 0): docs/ubuntu-install.md"
  if [[ ! -f /etc/os-release ]]; then
    phase_fail preflight "/etc/os-release missing (this does not look like a normal Ubuntu install)"
  fi
  # shellcheck disable=SC1091
  source /etc/os-release
  os_id="${ID:-unknown}"
  os_ver="${VERSION_ID:-unknown}"
  info "OS: ${PRETTY_NAME:-${os_id} ${os_ver}}"
  if [[ "${os_id}" != "ubuntu" ]]; then
    warn "Expected Ubuntu; continuing anyway (${os_id})"
    doc_see "Prep / Installer choices"
  fi
  if [[ "${os_ver}" != "26.04" ]]; then
    warn "Target is Ubuntu 26.04; this host reports ${os_ver}"
    doc_see "Prep: ISO, checksum, USB"
  else
    ok "Ubuntu 26.04"
  fi

  ensure_base_packages 1

  if curl -fsS --max-time 10 https://download.docker.com/linux/ubuntu/gpg >/dev/null; then
    ok "Internet: Docker apt repo reachable"
  elif docker_engine_present && docker_compose_present; then
    warn "Cannot reach https://download.docker.com; Docker Engine is already installed, continuing"
  else
    phase_fail preflight "Cannot reach https://download.docker.com (needed for Docker Engine)"
  fi
  if curl -fsS --max-time 10 https://ghcr.io >/dev/null; then
    ok "Internet: ghcr.io reachable"
  else
    warn "ghcr.io not reachable; Recyclarr/Seerr pulls will fail later"
  fi

  preflight_firmware
  preflight_ssh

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
  while IFS='|' read -r kind msg section; do
    [[ -z "${kind}" ]] && continue
    case "${kind}" in
      OK) ok "${msg}" ;;
      WARN) warn "${msg}"; doc_see "${section}" ;;
      INFO) info "${msg}" ;;
    esac
  done < <(preflight_disks)

  info "NICs:"
  if command -v ip >/dev/null 2>&1; then
    ip -br link || true
    ip -br addr || true
  else
    warn "ip (package iproute2) is not on PATH yet — re-run preflight without --dry-run so it can be installed"
  fi
  if command -v lshw >/dev/null 2>&1; then
    lshw -class network -short 2>/dev/null || true
  fi
  if command -v lsusb >/dev/null 2>&1; then
    lsusb || true
  fi
  while IFS='|' read -r kind msg section; do
    [[ -z "${kind}" ]] && continue
    case "${kind}" in
      OK) ok "${msg}" ;;
      WARN) warn "${msg}"; doc_see "${section}" ;;
      INFO) info "${msg}" ;;
    esac
  done < <(preflight_nics)

  info "GPU:"
  if command -v lspci >/dev/null 2>&1; then
    lspci -nn | grep -iE 'vga|3d|nvidia' || warn "No NVIDIA PCI device visible"
  else
    warn "pciutils/lspci not installed yet"
  fi
  if [[ -e /dev/nvidia0 ]] || ls /dev/nvidia* >/dev/null 2>&1; then
    ok "NVIDIA device nodes present"
  else
    warn "No NVIDIA device files yet under /dev/nvidia* (normal before the nvidia phase; they appear after the driver loads)"
  fi
  if command -v ufw >/dev/null 2>&1; then
    ufw_status="$(ufw status 2>/dev/null | head -n1 || true)"
    if echo "${ufw_status}" | grep -qi 'Status: active'; then
      warn "ufw is active on this host. This script does not install, enable, or change ufw or iptables."
      warn "Firewalling is expected upstream (Ubiquiti). If ufw blocks LAN app ports or Plex 32400, adjust it yourself."
    else
      ok "ufw present but not active (unchanged)"
    fi
  fi
  phase_pass preflight
}

# --- 2. nvidia --------------------------------------------------------------
nvidia_smi_ok() {
  command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi >/dev/null 2>&1
}

nvidia_driver_packages_present() {
  dpkg-query -W -f='${Package} ${Status}\n' \
    'nvidia-driver-*' 'linux-modules-nvidia-*' 'nvidia-dkms-*' 'nvidia-kernel-*' 2>/dev/null |
    grep -q 'install ok installed'
}

nvidia_write_reboot_mark() {
  mkdir -p "${LOG_DIR}"
  printf 'BOOT_ID=%s\nKERNEL=%s\nTIME=%s\n' \
    "$(current_boot_id)" "$(uname -r)" "$(date -Iseconds)" >"${NVIDIA_REBOOT_MARK}"
}

nvidia_clear_reboot_mark() {
  rm -f "${NVIDIA_REBOOT_MARK}"
}

nvidia_same_boot_as_mark() {
  local marked current
  [[ -f "${NVIDIA_REBOOT_MARK}" ]] || return 1
  marked="$(awk -F= '/^BOOT_ID=/{print $2; exit}' "${NVIDIA_REBOOT_MARK}")"
  current="$(current_boot_id)"
  [[ -n "${marked}" && -n "${current}" && "${marked}" == "${current}" ]]
}

nvidia_secure_boot_state() {
  if ! command -v mokutil >/dev/null 2>&1; then
    printf '%s' "unknown"
    return 0
  fi
  local sb
  sb="$(mokutil --sb-state 2>/dev/null || true)"
  if echo "${sb}" | grep -qi 'SecureBoot enabled'; then
    printf '%s' "enabled"
  elif echo "${sb}" | grep -qi 'SecureBoot disabled'; then
    printf '%s' "disabled"
  else
    printf '%s' "unknown"
  fi
}

nvidia_mok_pending() {
  command -v mokutil >/dev/null 2>&1 || return 1
  local out
  out="$(mokutil --list-new 2>/dev/null || true)"
  [[ -n "${out}" && ! "${out}" =~ [Nn]o\ new\ keys ]]
}

nvidia_print_reboot_needed() {
  local sb
  sb="$(nvidia_secure_boot_state)"
  nvidia_write_reboot_mark
  info "The NVIDIA driver packages are on disk, but the running kernel has not loaded them yet."
  info "nvidia-smi (the 'is my GPU working?' command) will stay quiet until you reboot."
  info "This is expected. Nothing is broken and no disks were formatted."
  if [[ "${sb}" == "enabled" ]]; then
    info "Secure Boot is ON. That is a firmware lock that only loads signed drivers."
    info "Ubuntu may ask you to enroll a Machine Owner Key (MOK) — a one-time 'yes, trust this Ubuntu key' step."
    info "After you type sudo reboot:"
    info "  1. A blue box titled MokManager / Enroll MOK may appear before Ubuntu starts. That is normal."
    info "  2. Choose Enroll MOK → Continue → Yes. If it asks for a password, use the one the installer just showed you (not your Ubuntu login)."
    info "  3. The machine then boots Ubuntu as usual."
    info "If you never see a blue box, that is also OK when Ubuntu installed a pre-signed driver."
  else
    info "Secure Boot is ${sb}. After reboot the driver should load without a blue MOK screen."
  fi
  info "After Ubuntu is back, SSH in, cd back to this folder, and run the same nvidia step again."
  phase_stop nvidia \
    "NVIDIA driver packages are installed. The GPU tool nvidia-smi cannot work until Linux is restarted (and, if a blue MOK screen appears, you enroll the key)." \
    "No. This is the normal reboot pause after installing graphics drivers." \
    "$(next_phase_command nvidia)"
}

nvidia_print_load_failed() {
  local sb dmesg_hint=""
  sb="$(nvidia_secure_boot_state)"
  info "You already rebooted (or the driver was installed on an earlier boot) and nvidia-smi still does not work."
  info "This is not the 'please reboot' pause. The driver is installed but Linux did not load it."
  info "Secure Boot state: ${sb}"
  if nvidia_mok_pending; then
    warn "A new MOK (Machine Owner Key) is waiting to be enrolled. Reboot again and this time complete the blue Enroll MOK screen."
  fi
  if [[ "${sb}" == "enabled" ]]; then
    info "Most common cause with Secure Boot ON: the NVIDIA module is unsigned or the MOK was skipped."
    info "Pick one of these, then re-run the nvidia phase:"
    info "  A) Reboot again and enroll MOK (blue screen: Enroll MOK → Continue → Yes)."
    info "  B) Turn Secure Boot OFF in the HP/Omen firmware (esc → BIOS/UEFI → Security / Boot Options → Secure Boot), then reboot."
    info "  C) Read docs/ubuntu-install.md — section 'Secure Boot and the NVIDIA driver'."
  else
    info "Secure Boot is not enabled, so MOK is probably not the issue."
    info "Useful checks (copy-paste):"
    info "  lsmod | grep -i nvidia"
    info "  sudo dmesg | grep -iE 'nvidia|secure|mok|lockdown|key'"
    info "  ubuntu-drivers list"
  fi
  if command -v dmesg >/dev/null 2>&1; then
    dmesg_hint="$(dmesg 2>/dev/null | grep -iE 'nvidia.*(denied|required key|lockdown|module verification)' | tail -n 5 || true)"
    if [[ -n "${dmesg_hint}" ]]; then
      warn "Kernel log hint:"
      printf '%s\n' "${dmesg_hint}"
    fi
  fi
  phase_fail nvidia "NVIDIA driver is installed but still not loaded after reboot (often Secure Boot / MOK). See the steps printed above."
}

nvidia_install_kernel_headers() {
  local krel
  krel="$(uname -r)"
  if ((DRY_RUN)); then
    info "[dry-run] apt-get install linux-headers-${krel} build-essential dkms ubuntu-drivers-common"
    return 0
  fi
  apt-get update -y
  if apt-get install -y "linux-headers-${krel}" build-essential dkms ubuntu-drivers-common; then
    ok "Kernel headers for ${krel}"
    return 0
  fi
  warn "No linux-headers-${krel} package. Trying linux-headers-generic (common after a kernel update)."
  apt-get install -y linux-headers-generic build-essential dkms ubuntu-drivers-common || \
    die "Could not install kernel headers. Reboot into a current Ubuntu kernel, then re-run: $(next_phase_command nvidia)"
}

nvidia_install_toolkit() {
  info "Installing NVIDIA Container Toolkit (lets Docker containers use the GPU)."
  ensure_nvidia_toolkit_repo
  run apt-get update -y
  run apt-get install -y nvidia-container-toolkit
  if ! command -v nvidia-ctk >/dev/null 2>&1; then
    warn "nvidia-ctk (toolkit helper) is not on PATH yet"
    return 0
  fi
  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    run nvidia-ctk runtime configure --runtime=docker
    if systemctl is-active --quiet docker 2>/dev/null; then
      run systemctl restart docker
    fi
    ok "Docker is configured to use the NVIDIA runtime"
  else
    warn "Docker is not installed or not reachable yet. The docker phase will finish GPU wiring."
  fi
}

phase_nvidia() {
  CURRENT_PHASE="nvidia"
  header "2. NVIDIA driver + container toolkit"
  local just_installed=0
  phase_intro "NVIDIA" \
    "This step installs the graphics driver for the GTX 1660 Ti so Plex and FileFlows can use the GPU." \
    "Ubuntu's ubuntu-drivers tool picks the right package. You should not download an NVIDIA .run file." \
    "After the packages install, Linux almost always needs a reboot before nvidia-smi works. That is normal." \
    "If Secure Boot is on, you may see a blue 'Enroll MOK' screen once after reboot — that is Ubuntu asking the firmware to trust the driver." \
    "When this step says to reboot, do that, then run the exact command it prints (do not skip it)."
  need_root
  ensure_base_packages 0
  if ((DRY_RUN)); then
    info "[dry-run] would install linux-headers, ubuntu-drivers install, nvidia-container-toolkit,"
    info "[dry-run] nvidia-ctk runtime configure --runtime=docker, then docker run --rm --gpus all ${NVIDIA_TEST_IMAGE} nvidia-smi"
    info "[dry-run] would pause with a reboot/MOK explanation if nvidia-smi was not live yet"
    phase_pass nvidia
    return 0
  fi
  if ! command -v lspci >/dev/null 2>&1; then
    phase_fail nvidia "lspci is missing (package pciutils). Run: $(next_phase_command preflight)"
  fi
  if ! lspci | grep -qi nvidia; then
    phase_fail nvidia "No NVIDIA GPU visible to lspci. This stack expects a GTX 1660 Ti. Power off, reseat the card, or check the BIOS has the GPU enabled."
  fi
  ok "NVIDIA PCI device visible"
  nvidia_install_kernel_headers

  if nvidia_smi_ok; then
    ok "nvidia-smi already works on the host (driver is loaded)"
    nvidia-smi || true
    nvidia_clear_reboot_mark
  else
    if ! nvidia_driver_packages_present; then
      info "Installing the Ubuntu-recommended NVIDIA driver (GTX 1660 Ti / Turing: proprietary or -open both work)"
      # 26.04 removed the deprecated 'autoinstall' alias. 'install' is the
      # supported subcommand on 24.04 and 26.04 (not --gpgpu: that picks -server
      # compute packages). Headless servers without alsa-utils may log a
      # harmless 'aplay: command not found' while probing hardware.
      ubuntu-drivers list || true
      if ! ubuntu-drivers install; then
        die "ubuntu-drivers install failed. See the apt messages above, then re-run: $(next_phase_command nvidia)"
      fi
      just_installed=1
      nvidia_write_reboot_mark
    else
      ok "NVIDIA driver packages are already installed"
    fi

    if nvidia_smi_ok; then
      ok "Host nvidia-smi"
      nvidia-smi || true
      nvidia_clear_reboot_mark
    elif ((just_installed)) || nvidia_same_boot_as_mark || [[ -f /var/run/reboot-required ]] || [[ ! -f "${NVIDIA_REBOOT_MARK}" ]]; then
      # Same boot as the install (or first time we see packages with no live driver): planned reboot.
      nvidia_print_reboot_needed
    else
      nvidia_print_load_failed
    fi
  fi

  nvidia_install_toolkit

  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    info "GPU test container: ${NVIDIA_TEST_IMAGE} (downloads a small NVIDIA CUDA image; first time can take a few minutes)"
    if docker run --rm --gpus all "${NVIDIA_TEST_IMAGE}" nvidia-smi; then
      ok "nvidia-smi inside a container"
    else
      phase_fail nvidia "The GPU works on the host, but a Docker container could not see it. Re-run --phase docker then this nvidia step. Check /etc/docker/daemon.json contains the nvidia runtime."
    fi
  else
    warn "Docker is not installed yet. GPU-in-container test waits until --phase docker. Host nvidia-smi already passed."
  fi
  phase_pass nvidia
}

# --- 3. docker --------------------------------------------------------------
docker_warn_snap() {
  warn "Snap-packaged Docker is present ($(docker_bin_path || echo 'snap package docker'))."
  warn "Snap Docker uses a private mount namespace: host bind mounts (scratch, NFS, ./config) often fail or write to the wrong place."
  warn "NVIDIA Container Toolkit / GPU passthrough (--gpus / nvidia runtime) is not supported with snap Docker."
  warn "Uninstall it (sudo snap remove docker) and use Docker Engine from https://download.docker.com/linux/ubuntu"
}

docker_ensure_apt_repo() {
  run apt-get update -y
  run apt-get install -y ca-certificates curl
  run install -m 0755 -d /etc/apt/keyrings
  if ((DRY_RUN)); then
    info "[dry-run] add Docker apt repo at /etc/apt/sources.list.d/docker.sources"
    return 0
  fi
  if [[ ! -f /etc/apt/keyrings/docker.asc ]]; then
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
  fi
  local docker_suite
  # shellcheck disable=SC1091
  docker_suite="$(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")"
  tee /etc/apt/sources.list.d/docker.sources >/dev/null <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: ${docker_suite}
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF
  apt-get update -y
}

docker_install_packages() {
  local -a pkgs=("$@")
  if ((${#pkgs[@]} == 0)); then
    pkgs=(docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin)
  fi
  docker_ensure_apt_repo
  if ((DRY_RUN)); then
    info "[dry-run] apt-get install -y ${pkgs[*]}"
    return 0
  fi
  apt-get install -y "${pkgs[@]}"
}

ensure_docker_group_user() {
  local invoker="${SUDO_USER:-}"
  local docker_gid=""
  if [[ -z "${invoker}" || "${invoker}" == "root" ]]; then
    info "No sudo invoker; skip docker group membership (root can still use the socket)"
    return 0
  fi
  if ! getent group docker >/dev/null 2>&1; then
    warn "docker group does not exist yet; skip usermod"
    return 0
  fi
  docker_gid="$(getent group docker | cut -d: -f3)"
  if user_in_group "${invoker}" docker; then
    ok "User ${invoker} is already in the docker group"
    if session_has_gid "${docker_gid}"; then
      ok "docker group is already active in this session (no re-login needed)"
    else
      warn "User ${invoker} is in the docker group, but this login session does not have it yet."
      warn "sudo docker still works. To use docker without sudo: log out and back in, or run: newgrp docker"
      warn "(newgrp docker starts a new shell that already has Docker permission. It is not a second install.)"
    fi
    return 0
  fi
  run usermod -aG docker "${invoker}"
  warn "Added ${invoker} to the docker group (permission to talk to Docker without sudo)."
  warn "That extra permission is not in this SSH session yet. sudo ./setup.sh still works."
  warn "Later, log out and back in, or run: newgrp docker"
}

phase_docker() {
  CURRENT_PHASE="docker"
  header "3. Docker Engine + Compose plugin"
  phase_intro "Docker" \
    "Docker is the program that runs each media app in its own container (isolated mini-computer)." \
    "This step installs Docker Engine from Docker's own Ubuntu repository — not the Snap store (Snap Docker breaks bind mounts and the GPU)." \
    "You will still use sudo ./setup.sh later; that always works. Being in the 'docker' group only matters if you want to type docker without sudo." \
    "If the script adds your user to the docker group, that permission applies after you log out and back in (or run: newgrp docker — a new shell with the extra group)."
  need_root
  ensure_base_packages 0
  local snap_pkg=0 snap_path=0 engine_ok=0 compose_ok=0

  if docker_snap_pkg_present; then
    snap_pkg=1
  fi
  if docker_path_is_snap; then
    snap_path=1
  fi
  if ((snap_pkg || snap_path)); then
    docker_warn_snap
  fi
  if ((snap_path)); then
    phase_fail docker "PATH docker is the snap binary. Remove snap Docker before this stack (bind mounts + GPU)."
  fi
  if ((snap_pkg)) && docker_engine_present; then
    warn "Snap package 'docker' is installed alongside a non-snap docker binary. Remove the snap to avoid PATH/socket conflicts."
  fi

  if docker_engine_present; then
    engine_ok=1
    ok "Docker already installed: $(docker --version) ($(docker_bin_path))"
  fi
  if docker_compose_present; then
    compose_ok=1
    ok "Compose already present: $(docker compose version)"
  fi

  if ((engine_ok && compose_ok)); then
    ok "Skipping Docker Engine reinstall"
  elif ((engine_ok)); then
    info "Docker Engine is present; installing the Compose plugin only"
    docker_install_packages docker-compose-plugin
  else
    info "Installing Docker Engine + Compose plugin from https://download.docker.com/linux/ubuntu"
    docker_install_packages docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  fi

  run systemctl enable --now docker
  if ((DRY_RUN)); then
    info "[dry-run] systemctl is-active docker; docker info; docker run --rm hello-world"
  else
    if ! systemctl is-active --quiet docker; then
      phase_fail docker "docker.service is not active"
    fi
    ok "docker.service is enabled and active"
    if docker info >/dev/null 2>&1; then
      ok "docker info (daemon reachable)"
    else
      phase_fail docker "docker daemon is not reachable (docker info failed)"
    fi
    if docker run --rm hello-world >/dev/null; then
      ok "hello-world"
    else
      phase_fail docker "The hello-world test container failed. Docker is installed but could not pull or run an image (network, or the daemon is unhappy). Re-run: $(next_phase_command docker)"
    fi
  fi

  if ((DRY_RUN)); then
    if docker_compose_present; then
      ok "Compose: $(docker compose version)"
    else
      info "[dry-run] would require docker compose plugin"
    fi
  else
    if ! docker_compose_present; then
      phase_fail docker "docker compose plugin missing"
    fi
    ok "$(docker compose version)"
  fi

  if command -v nvidia-ctk >/dev/null 2>&1; then
    run nvidia-ctk runtime configure --runtime=docker
    if ((DRY_RUN)); then
      info "[dry-run] would restart docker after nvidia-ctk and check /etc/docker/daemon.json"
    else
      run systemctl restart docker
      if [[ -f /etc/docker/daemon.json ]]; then
        ok "nvidia-ctk runtime configured ($(nvidia-ctk --version 2>/dev/null | head -n1 || echo daemon.json updated))"
      else
        warn "nvidia-ctk ran but /etc/docker/daemon.json is missing"
      fi
    fi
  else
    warn "nvidia-ctk not found; GPU runtime wiring runs in --phase nvidia (re-run docker after that if needed)"
  fi

  ensure_docker_group_user
  phase_pass docker
}

# --- 4. scratch disks -------------------------------------------------------
# Never call this (or other UI helpers) inside $(...). Prompts and lsblk must
# stay on the terminal; the chosen path is written to the named output variable.
select_disk() {
  local role="$1"
  local var="$2"
  local choice
  [[ -n "${var}" ]] || die "select_disk requires an output variable name"
  info "Pick a stable /dev/disk/by-id/... path for ${role} (not /dev/sda — those letters can swap after reboot)." >&2
  info "by-id is a nickname Ubuntu keeps for the same physical disk every boot." >&2
  info "Available disk IDs (disks and partitions):" >&2
  local id
  for id in /dev/disk/by-id/*; do
    [[ -e "${id}" ]] || continue
    printf '  %s -> %s\n' "${id}" "$(readlink -f "${id}" 2>/dev/null || true)" >&2
  done
  echo >&2
  lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,UUID,MOUNTPOINT,TRAN,MODEL,SERIAL >&2
  echo >&2
  read_value "Stable /dev/disk/by-id path for ${role} (disk or partition)" choice ""
  if [[ -z "${choice}" ]]; then
    die "No disk path entered for ${role}"
  fi
  if [[ "${choice}" == *$'\n'* ]]; then
    die "Disk path for ${role} must be a single line"
  fi
  if [[ ! -e "${choice}" && ${DRY_RUN} -eq 0 ]]; then
    die "Not a device: ${choice}"
  fi
  printf -v "${var}" '%s' "${choice}"
}

# Canonical path for comparing two disk picks. Empty / multiline specs are invalid.
scratch_canonical_path() {
  local spec="$1"
  local resolved
  if [[ -z "${spec}" || "${spec}" == *$'\n'* ]]; then
    printf '%s' ""
    return 0
  fi
  resolved="$(readlink -f "${spec}" 2>/dev/null || true)"
  if [[ -n "${resolved}" ]]; then
    printf '%s' "${resolved}"
  else
    printf '%s' "${spec}"
  fi
}

scratch_require_distinct_disks() {
  local a="$1" b="$2"
  local ra rb
  if [[ -z "${a}" || -z "${b}" ]]; then
    die "Both disk paths are required"
  fi
  if [[ "${a}" == *$'\n'* || "${b}" == *$'\n'* ]]; then
    die "Disk paths must be a single line each (UI text was captured instead of a device path)"
  fi
  if [[ "${a}" == "${b}" ]]; then
    die "Pick two different disks"
  fi
  ra="$(scratch_canonical_path "${a}")"
  rb="$(scratch_canonical_path "${b}")"
  if [[ -z "${ra}" || -z "${rb}" || "${ra}" == "${rb}" ]]; then
    die "Pick two different disks"
  fi
}

# Probe a disk or partition. Sets SCRATCH_FS_DEV, SCRATCH_FS_TYPE, SCRATCH_FS_UUID,
# SCRATCH_FS_MP (empty if no reusable filesystem). Exit 2 from python = multiple FS.
scratch_probe() {
  local spec="$1"
  SCRATCH_FS_DEV=""
  SCRATCH_FS_TYPE=""
  SCRATCH_FS_UUID=""
  SCRATCH_FS_MP=""
  local line
  line="$(python3 - "${spec}" <<'PY'
import json, os, subprocess, sys

spec = sys.argv[1]
real = os.path.realpath(spec) if os.path.exists(spec) else spec
SKIP = {"swap", "LVM2_member", "crypto_LUKS", "iso9660"}


def blkid(dev, key):
    try:
        return subprocess.check_output(
            ["blkid", "-s", key, "-o", "value", dev],
            text=True,
            stderr=subprocess.DEVNULL,
        ).strip()
    except Exception:
        return ""


def collect(nodes, acc):
    for n in nodes:
        fs = n.get("fstype") or ""
        uuid = n.get("uuid") or ""
        path = n.get("path") or ("/dev/" + n["name"])
        mp = n.get("mountpoint") or ""
        if fs and fs not in SKIP:
            acc.append((os.path.realpath(path), fs, uuid, mp))
        collect(n.get("children") or [], acc)


try:
    raw = subprocess.check_output(
        ["lsblk", "-J", "-p", "-o", "NAME,PATH,TYPE,FSTYPE,UUID,MOUNTPOINT", real],
        text=True,
        stderr=subprocess.DEVNULL,
    )
    devices = json.loads(raw).get("blockdevices") or []
except Exception:
    devices = []

found = []
collect(devices, found)

self_fs = blkid(real, "TYPE")
self_uuid = blkid(real, "UUID")
if self_fs and self_fs not in SKIP:
    mp = ""
    for path, fs, uuid, m in found:
        if path == os.path.realpath(real):
            mp = m
            if not self_uuid:
                self_uuid = uuid
            break
    print(f"{real}|{self_fs}|{self_uuid}|{mp}")
    sys.exit(0)

usable = found
if len(usable) == 1:
    path, fs, uuid, mp = usable[0]
    print(f"{path}|{fs}|{uuid}|{mp}")
    sys.exit(0)
if len(usable) == 0:
    print("|||")
    sys.exit(0)
print("MULTI|" + ",".join(p for p, *_ in usable), file=sys.stderr)
sys.exit(2)
PY
)" || {
    local rc=$?
    if [[ ${rc} -eq 2 ]]; then
      die "${spec} has more than one filesystem. Pass a /dev/disk/by-id/…-partN path."
    fi
    die "Failed to probe ${spec}"
  }
  IFS='|' read -r SCRATCH_FS_DEV SCRATCH_FS_TYPE SCRATCH_FS_UUID SCRATCH_FS_MP <<<"${line}"
}

unmount_device_tree() {
  local dev="$1"
  local mp
  while read -r mp; do
    [[ -n "${mp}" ]] || continue
    info "Unmounting ${mp} (${dev})"
    if ((DRY_RUN)); then
      info "[dry-run] umount ${mp}"
      continue
    fi
    umount "${mp}" || umount -l "${mp}" || die "Could not unmount ${mp}"
  done < <(lsblk -nrpo MOUNTPOINT "${dev}" 2>/dev/null | awk 'NF' | sort -r)
}

ensure_fstab_line() {
  local uuid="$1" mountpoint="$2" fstype="${3:-ext4}"
  local line action
  if [[ -z "${uuid}" || "${uuid}" == dry-run-uuid* ]]; then
    if ((DRY_RUN)); then
      info "[dry-run] fstab: UUID=<uuid> ${mountpoint} ${fstype} defaults,noatime,x-systemd.device-timeout=15 0 2 (no nofail)"
      return 0
    fi
    die "No UUID for ${mountpoint}; refusing to write a non-UUID fstab line (would fall back to the root NVMe)"
  fi
  line="UUID=${uuid} ${mountpoint} ${fstype} defaults,noatime,x-systemd.device-timeout=15 0 2"
  if ((DRY_RUN)); then
    info "[dry-run] fstab: ${line}"
    return 0
  fi
  action="$(python3 - "${uuid}" "${mountpoint}" "${line}" <<'PY'
import pathlib, sys

uuid, mountpoint, line = sys.argv[1], sys.argv[2], sys.argv[3]
path = pathlib.Path("/etc/fstab")
raw = path.read_text() if path.exists() else ""
out = []
found = False
action = "ADD"
for orig in raw.splitlines():
    stripped = orig.split("#", 1)[0].strip()
    if not stripped:
        out.append(orig)
        continue
    parts = stripped.split()
    if len(parts) >= 2 and parts[1] == mountpoint:
        found = True
        if orig.strip() == line:
            action = "KEEP"
            out.append(orig)
        else:
            action = "REPLACE"
            out.append(line)
    else:
        out.append(orig)
if not found:
    out.append(line)
    action = "ADD"
if action != "KEEP":
    path.write_text("\n".join(out) + "\n")
print(action)
PY
)"
  case "${action}" in
    KEEP)
      ok "fstab already has UUID=${uuid} ${mountpoint} (no nofail)"
      ;;
    REPLACE)
      ok "fstab updated ${mountpoint} to UUID=${uuid} (no nofail — missing disk must not silently use the root NVMe)"
      ;;
    ADD)
      ok "fstab added ${mountpoint} by UUID (no nofail — missing disk must not silently use the root NVMe)"
      ;;
    *)
      die "fstab helper returned unexpected status: ${action}"
      ;;
  esac
}

scratch_should_reuse() {
  local dev="$1" fstype="$2" uuid="$3" mounted="$4" role="$5"
  local reply=""
  info "${role}: existing ${fstype} filesystem on ${dev} (UUID=${uuid}${mounted:+, mounted at ${mounted}})"
  if ((DRY_RUN)); then
    info "[dry-run] would offer to reuse this filesystem (default: keep it, no wipe/mkfs)"
    return 0
  fi
  if ((ASSUME_YES)); then
    ok "Reusing existing ${fstype} on ${dev} (--yes; will not format)"
    return 0
  fi
  read -r -p "Reuse existing filesystem on ${dev} without formatting? [Y/n] " reply
  [[ -z "${reply}" || "${reply}" =~ ^[Yy]([Ee][Ss])?$ ]]
}

require_erase_phrase() {
  local phrase=""
  if ((DRY_RUN)); then
    info "[dry-run] would require typing ERASE-SCRATCH-DISKS before mkfs"
    return 0
  fi
  read -r -p "Type ERASE-SCRATCH-DISKS to format the disk(s) listed above: " phrase
  if [[ "${phrase}" != "ERASE-SCRATCH-DISKS" ]]; then
    die "Aborted. Phrase did not match. Existing filesystems were not touched."
  fi
}

format_scratch_device() {
  local dev="$1" label="$2"
  unmount_device_tree "${dev}"
  if ((DRY_RUN)); then
    info "[dry-run] wipefs -a ${dev} && mkfs.ext4 -F -L ${label} ${dev}"
    return 0
  fi
  wipefs -a "${dev}" || true
  mkfs.ext4 -F -L "${label}" "${dev}"
}

# Sets PREPARE_ACTION (reuse|format), PREPARE_UUID, PREPARE_FSTYPE, PREPARE_DEV, PREPARE_SELECTED.
prepare_scratch_disk() {
  local role="$1" selected="$2"
  local reuse=0
  PREPARE_ACTION="format"
  PREPARE_UUID=""
  PREPARE_FSTYPE="ext4"
  PREPARE_DEV="${selected}"
  PREPARE_SELECTED="${selected}"

  if [[ ! -e "${selected}" ]]; then
    if ((DRY_RUN)); then
      info "[dry-run] ${role}: device ${selected} not present; would format or reuse after you pick a real by-id path"
      PREPARE_UUID="dry-run-uuid"
      PREPARE_ACTION="format"
      return 0
    fi
    die "Not a device: ${selected}"
  fi

  scratch_probe "${selected}"
  if [[ -n "${SCRATCH_FS_DEV}" && -n "${SCRATCH_FS_TYPE}" ]]; then
    lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,UUID,MOUNTPOINT "${SCRATCH_FS_DEV}" || true
    if scratch_should_reuse "${SCRATCH_FS_DEV}" "${SCRATCH_FS_TYPE}" "${SCRATCH_FS_UUID}" "${SCRATCH_FS_MP}" "${role}"; then
      reuse=1
    fi
  else
    info "${role}: no filesystem on ${selected} (will format ext4)"
    lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,UUID,MOUNTPOINT "${selected}" || true
  fi

  if ((reuse)); then
    PREPARE_ACTION="reuse"
    PREPARE_DEV="${SCRATCH_FS_DEV}"
    PREPARE_FSTYPE="${SCRATCH_FS_TYPE}"
    PREPARE_UUID="${SCRATCH_FS_UUID}"
    if [[ -z "${PREPARE_UUID}" ]]; then
      die "Reused filesystem on ${PREPARE_DEV} has no UUID; cannot write a safe fstab line"
    fi
    if [[ -n "${SCRATCH_FS_MP}" && "${SCRATCH_FS_MP}" != "${SCRATCH_INCOMPLETE}" && "${SCRATCH_FS_MP}" != "${SCRATCH_TEMP}" ]]; then
      warn "${PREPARE_DEV} is mounted at ${SCRATCH_FS_MP}; will remount at the scratch path"
      unmount_device_tree "${PREPARE_DEV}"
    fi
    ok "${role}: reusing ${PREPARE_FSTYPE} on ${PREPARE_DEV} (UUID=${PREPARE_UUID})"
    return 0
  fi

  PREPARE_ACTION="format"
  PREPARE_DEV="${selected}"
  PREPARE_FSTYPE="ext4"
  PREPARE_UUID=""
  info "Queued FORMAT (erase all data) for ${role}: ${selected}"
}

apply_scratch_format() {
  local selected="$1" label="$2"
  format_scratch_device "${selected}" "${label}"
  PREPARE_UUID="$(blkid -s UUID -o value "${selected}" 2>/dev/null || true)"
  if [[ -z "${PREPARE_UUID}" ]]; then
    if ((DRY_RUN)); then
      PREPARE_UUID="dry-run-uuid"
    else
      die "mkfs succeeded but blkid has no UUID for ${selected}"
    fi
  fi
}

scratch_mount_and_verify() {
  local mountpoint="$1" token="$2"
  if ((DRY_RUN)); then
    info "[dry-run] mount ${mountpoint}, assert not rootfs, write-test, sentinel ${token}"
    return 0
  fi
  mount_fstab_target "${mountpoint}"
  assert_not_rootfs "${mountpoint}"
  local f h
  f="${mountpoint}/.write-test"
  dd if=/dev/urandom of="${f}" bs=1M count=32 status=none
  sync
  h="$(sha256sum "${f}" | awk '{print $1}')"
  dd if="${f}" of=/dev/null bs=1M status=none
  [[ "$(sha256sum "${f}" | awk '{print $1}')" == "${h}" ]] || die "${mountpoint} write test failed"
  rm -f "${f}"
  ok "Write test passed on ${mountpoint}"
  write_sentinel "${mountpoint}" "${token}"
}

scratch_ensure_mountpoints() {
  run mkdir -p "${SCRATCH_INCOMPLETE}" "${SCRATCH_TEMP}"
}

scratch_seed_dirs() {
  if ((DRY_RUN)); then
    info "[dry-run] mkdir plex-transcode/fileflows on ${SCRATCH_TEMP} (only after a real mount)"
    return 0
  fi
  assert_not_rootfs "${SCRATCH_TEMP}"
  mkdir -p "${SCRATCH_TEMP}/plex-transcode" "${SCRATCH_TEMP}/fileflows"
  write_sentinel "${SCRATCH_TEMP}/plex-transcode" "scratch-temp"
  write_sentinel "${SCRATCH_TEMP}/fileflows" "scratch-temp"
  if [[ -n "${PUID:-}" && -n "${PGID:-}" ]]; then
    chown "${PUID}:${PGID}" "${SCRATCH_INCOMPLETE}" "${SCRATCH_TEMP}" \
      "${SCRATCH_TEMP}/plex-transcode" "${SCRATCH_TEMP}/fileflows" 2>/dev/null || true
  fi
}

scratch_dry_run_report() {
  info "[dry-run] host scratch devices (SATA / existing filesystems):"
  python3 - <<'PY' || true
import json, subprocess

def run(cmd):
    try:
        return subprocess.check_output(cmd, text=True, stderr=subprocess.DEVNULL)
    except Exception:
        return ""

raw = run(["lsblk", "-J", "-o", "NAME,TYPE,FSTYPE,UUID,MOUNTPOINT,TRAN,SIZE,LABEL"])
if not raw:
    print("  (lsblk failed)")
    raise SystemExit(0)
data = json.loads(raw).get("blockdevices") or []

def walk(dev, disk_tran, disk_name, indent="  "):
    tran = dev.get("tran") or disk_tran
    name = dev.get("name")
    dtype = dev.get("type")
    if dtype == "disk":
        disk_tran, disk_name = tran, name
    if disk_tran == "sata" or dtype in ("disk", "part"):
        fs = dev.get("fstype") or "-"
        uuid = dev.get("uuid") or "-"
        mp = dev.get("mountpoint") or "-"
        size = dev.get("size") or ""
        label = dev.get("label") or ""
        extra = f" fstype={fs} uuid={uuid} mount={mp}"
        if label:
            extra += f" label={label}"
        print(f"{indent}{name} ({dtype} {size}{(' ' + (tran or '')) if tran else ''}){extra}")
        if fs not in ("-", "", None) and fs not in ("swap", "LVM2_member"):
            print(f"{indent}  -> would offer to reuse this filesystem (default) or format after ERASE-SCRATCH-DISKS")
    for ch in dev.get("children") or []:
        walk(ch, disk_tran, disk_name, indent + "  ")

for d in data:
    walk(d, d.get("tran"), d.get("name"))
PY
  info "[dry-run] would prompt for two /dev/disk/by-id paths, reuse existing FS by default, mkdir mountpoints,"
  info "[dry-run] write fstab by UUID (no nofail), mount, write-test, sentinels, scratch dirs, docker drop-in"
}

phase_scratch() {
  CURRENT_PHASE="scratch"
  header "4. Scratch disks"
  phase_intro "Scratch disks" \
    "The two SATA SSDs are fast workspace disks (in-progress downloads, Plex transcode, FileFlows temp). Your movies stay on the NAS." \
    "You will paste two /dev/disk/by-id/... paths (stable names). Do not pick the NVMe that holds Ubuntu." \
    "If a disk already has a filesystem, the default is to keep it. Formatting happens only if you type ERASE-SCRATCH-DISKS." \
    "The script writes /etc/fstab (Ubuntu's 'attach these disks at boot' list) by UUID, without nofail." \
    "nofail would mean 'if the SSD is missing, boot anyway' — then Docker could silently write onto the main NVMe. We do not want that."
  need_root
  ensure_base_packages 0
  load_env
  local d1 d2 uuid1 uuid2 fs1 fs2 action1 action2 sel1 sel2

  if is_mount "${SCRATCH_INCOMPLETE}" && is_mount "${SCRATCH_TEMP}"; then
    if ((DRY_RUN)); then
      info "[dry-run] scratch mountpoints are already mounted; would verify not-rootfs, sentinels, fstab UUIDs"
    else
      assert_not_rootfs "${SCRATCH_INCOMPLETE}"
      assert_not_rootfs "${SCRATCH_TEMP}"
    fi
    if check_sentinel "${SCRATCH_INCOMPLETE}" "scratch-incomplete" && \
       check_sentinel "${SCRATCH_TEMP}" "scratch-temp"; then
      ok "Scratch mounts already present with sentinels"
      uuid1="$(findmnt -n -o UUID "${SCRATCH_INCOMPLETE}" 2>/dev/null || true)"
      uuid2="$(findmnt -n -o UUID "${SCRATCH_TEMP}" 2>/dev/null || true)"
      fs1="$(findmnt -n -o FSTYPE "${SCRATCH_INCOMPLETE}" 2>/dev/null || echo ext4)"
      fs2="$(findmnt -n -o FSTYPE "${SCRATCH_TEMP}" 2>/dev/null || echo ext4)"
      ensure_fstab_line "${uuid1}" "${SCRATCH_INCOMPLETE}" "${fs1}"
      ensure_fstab_line "${uuid2}" "${SCRATCH_TEMP}" "${fs2}"
      scratch_seed_dirs
      write_scratch_dropin
      phase_pass scratch
      return 0
    fi
    warn "Scratch paths are mounted but sentinels are missing; continuing so fstab/sentinels can be repaired (will not format unless you opt in)"
  fi

  if ((DRY_RUN)); then
    scratch_dry_run_report
    uuid1="$(findmnt -n -o UUID "${SCRATCH_INCOMPLETE}" 2>/dev/null || echo dry-run-uuid1)"
    uuid2="$(findmnt -n -o UUID "${SCRATCH_TEMP}" 2>/dev/null || echo dry-run-uuid2)"
    ensure_fstab_line "${uuid1}" "${SCRATCH_INCOMPLETE}" ext4
    ensure_fstab_line "${uuid2}" "${SCRATCH_TEMP}" ext4
    scratch_ensure_mountpoints
    scratch_seed_dirs
    write_scratch_dropin
    phase_pass scratch
    return 0
  fi

  info "Disk 1 = SABnzbd incomplete. Disk 2 = FileFlows temp + Plex transcode."
  info "These are the two 2.5\" SATA SSDs, not the NVMe root, not RAID."
  info "If a disk already has a filesystem (whole-disk or partition, mounted or not), you can keep it."
  select_disk "SABnzbd incomplete (disk 1)" d1
  select_disk "FileFlows temp + Plex transcode (disk 2)" d2
  scratch_require_distinct_disks "${d1}" "${d2}"

  prepare_scratch_disk "SABnzbd incomplete (disk 1)" "${d1}"
  action1="${PREPARE_ACTION}"
  sel1="${PREPARE_SELECTED}"
  uuid1="${PREPARE_UUID}"
  fs1="${PREPARE_FSTYPE}"
  d1="${PREPARE_DEV}"

  prepare_scratch_disk "FileFlows temp + Plex transcode (disk 2)" "${d2}"
  action2="${PREPARE_ACTION}"
  sel2="${PREPARE_SELECTED}"
  uuid2="${PREPARE_UUID}"
  fs2="${PREPARE_FSTYPE}"
  d2="${PREPARE_DEV}"

  if [[ "${action1}" == "format" || "${action2}" == "format" ]]; then
    info "Disks that will be erased:"
    [[ "${action1}" == "format" ]] && info "  ${sel1} (SABnzbd incomplete)"
    [[ "${action2}" == "format" ]] && info "  ${sel2} (FileFlows temp + Plex transcode)"
    require_erase_phrase
    if [[ "${action1}" == "format" ]]; then
      apply_scratch_format "${sel1}" "scratch-inc"
      uuid1="${PREPARE_UUID}"
      fs1="ext4"
      d1="${sel1}"
    fi
    if [[ "${action2}" == "format" ]]; then
      apply_scratch_format "${sel2}" "scratch-tmp"
      uuid2="${PREPARE_UUID}"
      fs2="ext4"
      d2="${sel2}"
    fi
  fi

  if [[ "$(scratch_canonical_path "${d1}")" == "$(scratch_canonical_path "${d2}")" ]]; then
    die "Both roles resolved to the same block device"
  fi

  scratch_ensure_mountpoints
  ensure_fstab_line "${uuid1}" "${SCRATCH_INCOMPLETE}" "${fs1}"
  ensure_fstab_line "${uuid2}" "${SCRATCH_TEMP}" "${fs2}"
  scratch_mount_and_verify "${SCRATCH_INCOMPLETE}" "scratch-incomplete"
  scratch_mount_and_verify "${SCRATCH_TEMP}" "scratch-temp"
  scratch_seed_dirs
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

ensure_nfs_fstab() {
  local nas_ip="$1" nas_export="$2" mountpoint="$3"
  local var="${4:-}"
  local line action
  line="${nas_ip}:${nas_export} ${mountpoint} nfs vers=4.0,rw,_netdev,hard,timeo=600,retrans=2,noatime,rsize=1048576,wsize=1048576,x-systemd.after=network-online.target,x-systemd.requires=network-online.target 0 0"
  if ((DRY_RUN)); then
    info "[dry-run] fstab: ${line}"
    if [[ -n "${var}" ]]; then
      printf -v "${var}" '%s' "ADD"
    fi
    return 0
  fi
  action="$(python3 - "${mountpoint}" "${line}" <<'PY'
import pathlib, sys

mountpoint, line = sys.argv[1], sys.argv[2]
path = pathlib.Path("/etc/fstab")
raw = path.read_text() if path.exists() else ""
out, found, action = [], False, "ADD"
for orig in raw.splitlines():
    stripped = orig.split("#", 1)[0].strip()
    if not stripped:
        out.append(orig)
        continue
    parts = stripped.split()
    if len(parts) >= 2 and parts[1] == mountpoint:
        found = True
        if orig.strip() == line:
            action = "KEEP"
            out.append(orig)
        else:
            action = "REPLACE"
            out.append(line)
    else:
        out.append(orig)
if not found:
    out.append(line)
    action = "ADD"
if action != "KEEP":
    path.write_text("\n".join(out) + "\n")
print(action)
PY
)"
  if [[ -n "${var}" ]]; then
    printf -v "${var}" '%s' "${action}"
  else
    printf '%s' "${action}"
  fi
}

# --- 5. nfs -----------------------------------------------------------------
phase_nfs() {
  CURRENT_PHASE="nfs"
  header "5. NFS (Synology NFSv4.0)"
  local nas_ip nas_export nfs_domain fstab_action t i1 i2
  phase_intro "NFS" \
    "NFS is how this Ubuntu box uses a folder on the Synology NAS as if it were a local disk." \
    "You will type the NAS IP (no default — look in the Synology UI or your router), the share path (often /volume1/media), and the NFSv4 domain." \
    "The NFSv4 domain is a short name that must match DSM: Control Panel → File Services → NFS → Advanced Settings. Typical value: localdomain." \
    "idmapd is the helper that maps user names over NFS; we set Domain= in /etc/idmapd.conf to match the NAS." \
    "On Ubuntu 26.04 that file may live as a template until we create /etc/idmapd.conf — the script handles that."
  need_root
  ensure_base_packages 0
  if ((DRY_RUN)); then
    info "[dry-run] would prompt for NAS IP (blank default), set idmapd Domain, mount vers=4.0, test read/write/hardlink"
    phase_pass nfs
    return 0
  fi
  run apt-get install -y nfs-common
  load_env
  info "Type the Synology's LAN IP, like 192.168.1.10 — not a website URL. Leave nothing blank."
  read_value "Synology IP address (no default)" nas_ip "${NAS_IP:-}"
  if [[ -z "${nas_ip}" ]]; then
    die "NAS IP is required. Re-run: $(next_phase_command nfs)"
  fi
  read_value "Export path (example /volume1/media)" nas_export "${NAS_EXPORT:-/volume1/media}"
  read_value "NFSv4 domain (must match DSM Control Panel > File Services > NFS > Advanced Settings)" nfs_domain "${NFS_DOMAIN:-localdomain}"
  env_set NAS_IP "${nas_ip}"
  env_set NAS_EXPORT "${nas_export}"
  env_set NFS_DOMAIN "${nfs_domain}"

  ensure_idmapd_domain "${nfs_domain}"
  systemctl enable --now nfs-idmapd.service 2>/dev/null || systemctl start nfs-idmapd.service 2>/dev/null || \
    systemctl enable --now nfs-client.target 2>/dev/null || true
  mkdir -p "${MEDIA_ROOT}"
  ensure_nfs_fstab "${nas_ip}" "${nas_export}" "${MEDIA_ROOT}" fstab_action
  case "${fstab_action}" in
    KEEP) ok "fstab already has ${MEDIA_ROOT} for this NAS export" ;;
    REPLACE) ok "fstab updated ${MEDIA_ROOT} to ${nas_ip}:${nas_export}" ;;
    ADD) ok "fstab added ${MEDIA_ROOT} (NFS attach-at-boot line)" ;;
    *) warn "fstab helper returned: ${fstab_action}" ;;
  esac
  mount_fstab_target "${MEDIA_ROOT}"
  findmnt "${MEDIA_ROOT}" || true
  if findmnt -n -o OPTIONS --target "${MEDIA_ROOT}" 2>/dev/null | grep -Eq 'vers=4(\.0)?|nfsvers=4'; then
    ok "NFSv4 mount"
  else
    warn "Mount options do not clearly show NFSv4.0; check findmnt output above"
  fi
  t="${MEDIA_ROOT}/.media-stack-nfs-test"
  rm -f "${t}" "${t}.hl"
  echo "nfs-write-test" >"${t}" || die "Could not write to ${MEDIA_ROOT}. Check Synology NFS permissions (AUTH_SYS, no squashing) and that the share is exported to this IP."
  grep -qx "nfs-write-test" "${t}" || die "NFS write/read failed"
  ln "${t}" "${t}.hl" || die "Hardlink failed on NFS. Sonarr/Radarr would copy instead of hardlink. Check the Synology share allows hard links."
  i1="$(stat -c '%i' "${t}")"
  i2="$(stat -c '%i' "${t}.hl")"
  if [[ "${i1}" != "${i2}" ]]; then
    die "Hardlink test failed (inodes ${i1} vs ${i2}). Imports would copy instead of hardlink."
  fi
  rm -f "${t}" "${t}.hl"
  ok "NFS read, write, and hardlink"
  write_scratch_dropin
  phase_pass nfs
}

# --- 6. folders -------------------------------------------------------------
phase_folders() {
  CURRENT_PHASE="folders"
  header "6. Folders and permissions"
  need_root
  load_env
  phase_intro "Folders" \
    "PUID and PGID are just numbers: the user ID and group ID of the media account on the Synology." \
    "On the NAS, open SSH/Terminal and type: id YOUR_MEDIA_USERNAME  — use uid= for PUID and gid= for PGID." \
    "Those numbers must match on Ubuntu and the NAS so file ownership is the same person." \
    "Synology ignores custom permissions for UIDs 0–1023 (system accounts). Do not use 1000:1000 against this NAS." \
    "Defaults 1026:65536 are only a typical first extra DSM user + first local group. Prefer the real id output." \
    "https://kb.synology.com/en-us/DSM/tutorial/UID_GID_reserved_by_Synology"
  info "Match PUID/PGID to the Synology media user. On the NAS run: id <media user>"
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
    local existing_gid
    existing_gid="$(getent group "${MEDIA_GROUP}" | cut -d: -f3)"
    if [[ "${existing_gid}" != "${PGID}" ]]; then
      die "Group ${MEDIA_GROUP} already exists as GID ${existing_gid}, but PGID is ${PGID}. Pick a different Linux group name, or use PGID ${existing_gid} if that is the NAS group."
    fi
    ok "group ${MEDIA_GROUP} exists"
  fi
  if ! getent group "${PGID}" >/dev/null; then
    die "GID ${PGID} does not exist after group setup. Re-run this phase or create the group by hand."
  fi
  if ! id -u "${MEDIA_USER}" >/dev/null 2>&1; then
    if getent passwd "${PUID}" >/dev/null; then
      die "UID ${PUID} is already used by $(getent passwd "${PUID}" | cut -d: -f1). Choose that account name, or pick a free PUID."
    fi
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
    die "${MEDIA_ROOT} is not mounted. Finish NFS first: $(next_phase_command nfs)"
  fi
  if ! is_mount "${SCRATCH_INCOMPLETE}" || ! is_mount "${SCRATCH_TEMP}"; then
    die "Scratch disks are not attached. Finish scratch first: $(next_phase_command scratch)"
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
  CURRENT_PHASE="secrets"
  header "7. Secrets (.env mode 600)"
  need_root
  load_env
  phase_intro "Secrets" \
    "This writes passwords and tokens into .env in this folder. The file is mode 600 (only root can read it)." \
    "Typing is hidden for secrets (you will not see dots). Press Enter on a blank Plex claim if you will paste it later." \
    "A Plex claim token from https://plex.tv/claim expires in about four minutes — get it immediately before you start Plex, or leave it blank."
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
  env_set SAB_PORT "${SAB_PORT:-8085}"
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
  local status=""
  info "Starting ${service} (image pull + create; first start can take several minutes)"
  if ((DRY_RUN)); then
    info "[dry-run] docker compose up -d ${service}"
    return 0
  fi
  # Recreates the container when compose config changed (e.g. SAB_PORT host mapping).
  if ! compose up -d "${service}"; then
    docker logs --tail 80 "${service}" 2>/dev/null || true
    die "${service} failed to start (docker compose up). Check image pull, .env, and: docker logs ${service}"
  fi
  if wait_healthy "${service}" 300; then
    ok "${service} container is up"
  else
    status="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "${service}" 2>/dev/null || true)"
    docker logs --tail 80 "${service}" 2>/dev/null || true
    warn "${service} did not become healthy (status=${status:-unknown}). Remaining apps will still start. Check: docker logs ${service}"
  fi
  if [[ -n "${url}" ]]; then
    if wait_http "${url}" 120; then
      ok "${service} HTTP ${url}"
    else
      warn "${service} HTTP check did not succeed for ${url} (401 on a keyed API path can still mean the UI is up). Remaining apps will still start."
    fi
  fi
}

ensure_media_library_dirs() {
  local tv="${MEDIA_ROOT}/tv" movies="${MEDIA_ROOT}/movies"
  if ((DRY_RUN)); then
    info "[dry-run] mkdir -p ${tv} ${movies}"
    return 0
  fi
  if [[ ! -d "${MEDIA_ROOT}" ]]; then
    warn "${MEDIA_ROOT} is missing; Sonarr/Radarr cannot add /data/tv or /data/movies"
    return 1
  fi
  if ! mkdir -p "${tv}" "${movies}"; then
    warn "Could not create ${tv} and ${movies} (Sonarr/Radarr root-folder POST will 400)"
    return 1
  fi
  if [[ -n "${PUID:-}" && -n "${PGID:-}" ]]; then
    chown "${PUID}:${PGID}" "${tv}" "${movies}" 2>/dev/null || true
  fi
  if [[ ! -d "${tv}" || ! -d "${movies}" ]]; then
    warn "Library folders ${tv} / ${movies} are still missing"
    return 1
  fi
  ok "Host library folders ${tv} and ${movies} exist (container paths /data/tv /data/movies)"
}

ensure_recyclarr_config() {
  if ((DRY_RUN)); then
    info "[dry-run] ensure recyclarr.yml + settings.yml under ${CONFIG_ROOT}/recyclarr"
    return 0
  fi
  mkdir -p "${CONFIG_ROOT}/recyclarr"
  local recyc_yml="${CONFIG_ROOT}/recyclarr/recyclarr.yml"
  if [[ -f "${recyc_yml}" ]] && grep -qE 'sonarr-quality-definition-series|replace_existing_custom_formats' "${recyc_yml}"; then
    info "Legacy Recyclarr config detected; backing up to ${recyc_yml}.bak and installing the v9 template"
    cp "${recyc_yml}" "${recyc_yml}.bak" || true
    cp "${ROOT}/templates/recyclarr/recyclarr.yml" "${recyc_yml}" || true
    if [[ -n "${PUID:-}" && -n "${PGID:-}" ]]; then
      chown "${PUID}:${PGID}" "${recyc_yml}" "${recyc_yml}.bak" 2>/dev/null || true
    fi
  elif [[ ! -f "${recyc_yml}" ]]; then
    cp "${ROOT}/templates/recyclarr/recyclarr.yml" "${recyc_yml}" || true
    if [[ -n "${PUID:-}" && -n "${PGID:-}" ]]; then
      chown "${PUID}:${PGID}" "${recyc_yml}" 2>/dev/null || true
    fi
  fi
  heal_recyclarr_settings
  if [[ ! -f "${CONFIG_ROOT}/recyclarr/settings.yml" ]]; then
    cp "${ROOT}/templates/recyclarr/settings.yml" "${CONFIG_ROOT}/recyclarr/settings.yml" || true
    if [[ -n "${PUID:-}" && -n "${PGID:-}" ]]; then
      chown "${PUID}:${PGID}" "${CONFIG_ROOT}/recyclarr/settings.yml" 2>/dev/null || true
    fi
  fi
}

phase_containers() {
  CURRENT_PHASE="containers"
  header "8. Containers (one at a time)"
  need_root
  load_env
  phase_intro "Containers" \
    "This downloads the app images and starts them one at a time (SABnzbd, Prowlarr, Sonarr, Radarr, Bazarr, Recyclarr, FileFlows, Plex, Seerr)." \
    "First start can take several minutes on a slow link. The script waits until each app answers HTTP." \
    "You must run this with sudo so Docker and the private .env file are reachable."
  if ((DRY_RUN)); then
    info "[dry-run] would start sabnzbd, prowlarr, sonarr, radarr, bazarr, recyclarr, fileflows, plex, seerr"
    info "[dry-run] would wait for healthchecks and wire APIs (keys never logged)"
    print_manual_steps
    phase_pass containers
    return 0
  fi
  if [[ ! -f "${ENV_FILE}" ]]; then
    die "No .env file yet. Run: $(next_phase_command secrets)"
  fi
  if ! is_mount "${MEDIA_ROOT}" || ! is_mount "${SCRATCH_INCOMPLETE}" || ! is_mount "${SCRATCH_TEMP}"; then
    die "Library or scratch disks are not attached. Run: $(next_phase_command scratch) and $(next_phase_command nfs)"
  fi
  assert_not_rootfs "${SCRATCH_INCOMPLETE}"
  assert_not_rootfs "${SCRATCH_TEMP}"
  if ! check_sentinel "${SCRATCH_INCOMPLETE}" "scratch-incomplete"; then
    die "Missing scratch-incomplete sentinel"
  fi
  # Re-install the docker.service drop-in so a git pull + --phase containers
  # replaces a broken media-stack-mounts.conf (unescaped .mount unit names).
  write_scratch_dropin
  if ! systemctl is-active --quiet docker.service; then
    info "docker.service is not running; starting it"
    if ! systemctl start docker.service; then
      die "Could not start docker.service (often a bad drop-in or missing scratch/NFS mounts). See: sudo systemctl status docker.service"
    fi
  fi
  cd "${ROOT}"
  if ((DRY_RUN)); then
    info "[dry-run] docker compose config"
  else
    # Hide the rendered YAML on stdout; die()/compose errors go to stderr.
    if ! compose config >/dev/null; then
      die "docker compose config failed. Check compose.yaml and .env, then: sudo systemctl status docker.service"
    fi
    ok "docker compose config"
  fi

  ensure_media_library_dirs || true

  start_one sabnzbd "http://127.0.0.1:${SAB_PORT:-8085}/api?mode=version"
  try_wire "SABnzbd folders/server" \
    "Set complete=/data/usenet/complete and incomplete=/incomplete in the SABnzbd UI (Settings > Folders), and add the Usenet server under Servers." \
    wire_sabnzbd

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
      try_wire "Sonarr root folder /data/tv" \
        "Add /data/tv in Sonarr Settings > Media Management (host path ${MEDIA_ROOT}/tv)." \
        wire_root_folder "http://127.0.0.1:8989" "${sonarr_key}" "/data/tv"
      try_wire "Sonarr SABnzbd download client" \
        "Add SABnzbd in Sonarr Settings > Download Clients (host sabnzbd, port 8080, API key from SABnzbd)." \
        wire_download_client "http://127.0.0.1:8989" "${sonarr_key}" "${sab_key}"
    else
      warn "Could not read Sonarr/SABnzbd API keys; add the root folder and SABnzbd in the Sonarr UI"
    fi
    if [[ -n "${radarr_key}" && -n "${sab_key}" ]]; then
      try_wire "Radarr root folder /data/movies" \
        "Add /data/movies in Radarr Settings > Media Management (host path ${MEDIA_ROOT}/movies)." \
        wire_root_folder "http://127.0.0.1:7878" "${radarr_key}" "/data/movies"
      try_wire "Radarr SABnzbd download client" \
        "Add SABnzbd in Radarr Settings > Download Clients (host sabnzbd, port 8080, API key from SABnzbd)." \
        wire_download_client "http://127.0.0.1:7878" "${radarr_key}" "${sab_key}"
    else
      warn "Could not read Radarr/SABnzbd API keys; add the root folder and SABnzbd in the Radarr UI"
    fi
    if [[ -n "${prow_key}" && -n "${sonarr_key}" && -n "${radarr_key}" ]]; then
      try_wire "Prowlarr -> Sonarr" \
        "Add Sonarr under Prowlarr Settings > Apps (URL http://sonarr:8989, full sync)." \
        wire_prowlarr_app "${prow_key}" "Sonarr" "Sonarr" "SonarrSettings" "http://sonarr:8989" "${sonarr_key}" "5000,5010,5020,5030,5040,5045,5050"
      try_wire "Prowlarr -> Radarr" \
        "Add Radarr under Prowlarr Settings > Apps (URL http://radarr:7878, full sync)." \
        wire_prowlarr_app "${prow_key}" "Radarr" "Radarr" "RadarrSettings" "http://radarr:7878" "${radarr_key}" "2000,2010,2020,2030,2040,2045,2050,2060,2070,2080"
    else
      warn "Could not read Prowlarr/Sonarr/Radarr API keys; add apps in the Prowlarr UI"
    fi
  fi

  # Compose healthcheck uses / (200). /api/system/health is keyed and returns 401 on a fresh start.
  start_one bazarr "http://127.0.0.1:6767/"
  baz_key="$(read_bazarr_key || true)"
  if [[ -n "${baz_key}" && -n "${sonarr_key}" && -n "${radarr_key}" ]]; then
    try_wire "Bazarr -> Sonarr/Radarr" \
      "Set Sonarr (sonarr:8989) and Radarr (radarr:7878) in Bazarr Settings." \
      wire_bazarr "${baz_key}" "${sonarr_key}" "${radarr_key}"
  else
    warn "Bazarr key not found; set Sonarr/Radarr in the Bazarr UI"
  fi

  if [[ -n "${sonarr_key}" && -n "${radarr_key}" ]]; then
    write_recyclarr_secrets "${sonarr_key}" "${radarr_key}" || \
      warn "Could not write ${CONFIG_ROOT}/recyclarr/secrets.yml"
  fi
  ensure_recyclarr_config
  # Recyclarr v9 is a long-running server (optional cron under server.schedule in settings.yml).
  start_one recyclarr ""
  start_one fileflows "http://127.0.0.1:19200/"
  start_one plex "http://127.0.0.1:32400/identity"
  start_one seerr "http://127.0.0.1:5055/api/v1/settings/public"
  seerr_key="$(read_seerr_key || true)"
  if [[ -n "${seerr_key}" && -n "${sonarr_key}" && -n "${radarr_key}" ]]; then
    try_wire "Seerr -> Sonarr/Radarr" \
      "Finish the Seerr wizard, then add Sonarr/Radarr in Settings, or re-run: sudo ./setup.sh --phase containers" \
      wire_seerr_arrs "${seerr_key}" "${sonarr_key}" "${radarr_key}"
  else
    warn "Seerr Plex + admin account must be completed in the wizard"
  fi
  print_manual_steps
  phase_pass containers
}

# --- 9. summary -------------------------------------------------------------
phase_summary() {
  CURRENT_PHASE="summary"
  header "9. Summary"
  load_env
  phase_intro "Summary" \
    "This only prints LAN web addresses and re-checks mounts and HTTP. It does not change the system."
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
  SABnzbd     http://${ip}:${SAB_PORT:-8085}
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
  local src root_src
  root_src="$(root_source)"
  if is_mount "${SCRATCH_INCOMPLETE}"; then
    src="$(findmnt -n -o SOURCE --target "${SCRATCH_INCOMPLETE}" 2>/dev/null || true)"
    if [[ -n "${src}" && -n "${root_src}" && "${src}" == "${root_src}" ]]; then
      fail "${SCRATCH_INCOMPLETE} is on the root filesystem (${src})"
    elif check_sentinel "${SCRATCH_INCOMPLETE}" "scratch-incomplete"; then
      ok "incomplete sentinel"
    else
      fail "incomplete sentinel"
    fi
  fi
  if is_mount "${SCRATCH_TEMP}"; then
    src="$(findmnt -n -o SOURCE --target "${SCRATCH_TEMP}" 2>/dev/null || true)"
    if [[ -n "${src}" && -n "${root_src}" && "${src}" == "${root_src}" ]]; then
      fail "${SCRATCH_TEMP} is on the root filesystem (${src})"
    elif check_sentinel "${SCRATCH_TEMP}" "scratch-temp"; then
      ok "temp sentinel"
    else
      fail "temp sentinel"
    fi
  fi
  echo
  info "Container health"
  if command -v docker >/dev/null 2>&1; then
    docker ps --filter "label=com.docker.compose.project=media-stack" --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}' || \
      docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}' || \
      warn "docker ps failed (engine down or no containers yet)"
  else
    warn "docker is not on PATH; skip container list"
  fi
  echo
  info "HTTP checks"
  local svc url code
  for svc in \
    "plex|http://127.0.0.1:32400/identity" \
    "sabnzbd|http://127.0.0.1:${SAB_PORT:-8085}/api?mode=version" \
    "prowlarr|http://127.0.0.1:9696/ping" \
    "sonarr|http://127.0.0.1:8989/ping" \
    "radarr|http://127.0.0.1:7878/ping" \
    "bazarr|http://127.0.0.1:6767/" \
    "fileflows|http://127.0.0.1:19200/" \
    "seerr|http://127.0.0.1:5055/api/v1/settings/public"; do
    url="${svc#*|}"
    svc="${svc%%|*}"
    code="$(http_status "${url}" 5)"
    if http_is_up "${code}"; then
      ok "${svc} ${url} (${code})"
    else
      fail "${svc} ${url} (HTTP ${code})"
    fi
  done
  print_manual_steps
  phase_pass summary
}

next_after() {
  case "$1" in
    preflight) printf '%s' nvidia ;;
    nvidia) printf '%s' docker ;;
    docker) printf '%s' scratch ;;
    scratch) printf '%s' nfs ;;
    nfs) printf '%s' folders ;;
    folders) printf '%s' secrets ;;
    secrets) printf '%s' containers ;;
    containers) printf '%s' summary ;;
    *) printf '%s' "" ;;
  esac
}

run_named_phase() {
  local name="$1"
  local nxt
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
    *) die "Unknown phase: ${name}" ;;
  esac
  nxt="$(next_after "${name}")"
  if [[ -n "${nxt}" ]]; then
    info "Phase '${name}' finished. Next is '${nxt}' ($(PHASE_BLURB "${nxt}")):"
    info "  $(next_phase_command "${nxt}")"
  fi
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  if [[ "${PHASE}" != "all" ]]; then
    run_named_phase "${PHASE}"
    exit 0
  fi

  phase_preflight
  offer_next nvidia
  phase_nvidia
  offer_next docker
  phase_docker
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
fi
