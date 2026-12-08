# Step 0: Ubuntu Server 26.04 on the HP Omen

This is a **fresh bare-metal** install. Do it before `setup.sh`. Menu names below come from current official docs (linked). BIOS labels **vary by Omen model**; HP says available settings vary. Look for the phrases quoted here rather than assuming a path.

`setup.sh --phase preflight` checks several of these items and points back at the matching heading if something was skipped.

## 1. Prep: ISO, checksum, USB

Download the **64-bit PC (AMD64) server install image** for **Ubuntu 26.04 LTS** (Resolute) from [releases.ubuntu.com/26.04](https://releases.ubuntu.com/26.04/). Use the current point release (for example `ubuntu-26.04.1-live-server-amd64.iso` when that is what the directory lists). Also download `SHA256SUMS` and `SHA256SUMS.gpg` from the same directory.

Verify the image the way Ubuntu documents: [How to verify your Ubuntu download](https://ubuntu.com/tutorials/how-to-verify-ubuntu) and [Ubuntu image integrity verification](https://documentation.ubuntu.com/security/software-integrity/image-verification/).

1. `gpg --keyid-format long --verify SHA256SUMS.gpg SHA256SUMS`  
   If GnuPG has no Ubuntu CD Image key, fetch it from `hkp://keyserver.ubuntu.com` using the key IDs in the error, as that tutorial shows.
2. You want a **Good signature** from **Ubuntu CD Image Automatic Signing Key**.
3. Put the ISO next to those files and run `sha256sum -c SHA256SUMS 2>&1 | grep OK` (or `sha256sum -c --ignore-missing ./SHA256SUMS`). The ISO line must print `OK`.

Write the ISO to a USB stick with an image writer, not by copying the file. This **erases the stick**. Ubuntu’s current guide: [Create a bootable USB stick](https://ubuntu.com/desktop/docs/en/latest/how-to/create-a-bootable-usb-stick/) (Disks → **Drive Options** → **Restore Disk Image…** on Ubuntu Desktop; Windows/macOS options are on that page). Older tutorials: [on Ubuntu](https://ubuntu.com/tutorials/create-a-usb-stick-on-ubuntu), [on Windows](https://ubuntu.com/tutorials/create-a-usb-stick-on-windows).

## 2. BIOS/UEFI on the HP Omen

HP: turn the machine off, wait five seconds, power on, press **esc** repeatedly until the **Startup Menu** opens. On many HP desktops, **F10** opens BIOS Setup. On Omen, HP says press the **appropriate function key** from that menu — the key can differ by model. Sources: [HP Desktop PCs — BIOS Setup Utility](https://support.hp.com/us-en/document/ish_3912651-2318005-16) (menus “vary by computer model”), [HP PCs — OMEN BIOS setup utility](https://support.hp.com/us-en/document/ish_9767626-9767684-16).

### UEFI boot

Ubuntu Server on amd64 can boot UEFI or legacy BIOS; this project expects **UEFI**. In the HP/Omen firmware, look under **Boot Options** / **Secure Boot Configuration** for anything named **Legacy Boot** / **Legacy Support**. HP: newer PCs after 2020 often no longer offer Legacy mode. Leave the machine in UEFI. Confirm later with `test -d /sys/firmware/efi && echo UEFI`.

To boot the USB, use the firmware boot menu (Ubuntu notes the key may be Escape, F2, F10, or F12; HP Omen: **esc** then often **F9** for boot devices on consumer HP). Pick the USB device. Source: [Basic server installation](https://canonical-subiquity.readthedocs-hosted.com/en/latest/howto/basic-server-installation.html).

### Secure Boot and the NVIDIA driver

The GTX 1660 Ti needs the NVIDIA kernel module. Two supported approaches:

| Choice | What it means | What `--phase nvidia` does |
|---|---|---|
| **Keep Secure Boot on** (HP default on Windows 11 machines) | Firmware only loads signed bootloaders. Ubuntu’s `ubuntu-drivers` tool **by default only installs pre-built, signed drivers** that work with Secure Boot. | The script runs `ubuntu-drivers autoinstall` (same tool as `ubuntu-drivers install` in current Ubuntu docs). Prefer this. |
| **Turn Secure Boot off** | Unsigned modules can load. You lose the firmware check HP describes as blocking untrusted boot media. | The same NVIDIA phase still runs. DKMS-built modules can load without a MOK. |

Ubuntu: installing NVIDIA from outside Ubuntu packages can **break Secure Boot**. Use Ubuntu packages, not an NVIDIA `.run` file. Source: [NVIDIA drivers installation](https://ubuntu.com/server/docs/how-to/graphics/install-nvidia-drivers/).

If a **DKMS** NVIDIA package is used instead of the pre-built signed modules, Ubuntu says the installer **may automatically guide you through creating and enrolling a new key**. On reboot, `shim` can start **MokManager**. Ubuntu’s Secure Boot doc: you set a **one-time password**, then enroll the Machine Owner Key. A Canonical QA case uses **Enroll MOK** → **Continue** → **Yes** and that password. Sources: [UEFI Secure Boot](https://documentation.ubuntu.com/security/security-features/platform-protections/secure-boot/), [ubuntu-drivers DKMS notes](https://ubuntu.com/server/docs/how-to/graphics/install-nvidia-drivers/).

**Do not** install NVIDIA in the Ubuntu installer. Let `--phase nvidia` do it, after `apt` is fully upgraded.

HP Secure Boot toggle, when present: desktop-style **Security → Secure Boot Configuration**, or Omen **Boot Options**. Labels differ; search for **Secure Boot**. [HP Secure Boot (Windows 11)](https://support.hp.com/us-en/document/ish_6930187-6931079-16) (written for Windows; the firmware switch is the same).

### SATA mode (AHCI)

The two 500 GB SSDs are **plain SATA**, not RAID. If the firmware offers **Storage Options** / **SATA** / **SATA emulation**, set it to **AHCI**, not RAID/Intel RST. HP’s generic desktop BIOS lists **Storage → Storage Options**: “Change from SATA emulation to AHCI.” Omen models that use **UEFI HII Configuration** may instead talk about Intel Rapid Storage / RAID — **do not** build a RAID of those two SSDs; the setup script formats them as two independent ext4 disks. If you cannot find a SATA-mode item, leave defaults and confirm in Linux with `lsblk -d -o NAME,TRAN,MODEL` (`sata` on both scratch disks).

### Power-on after power loss

Headless media box: if the firmware has **Advanced → Power-On Options** (“what happens after the computer loses power”, HP desktop BIOS), pick the restore/always-on style option **if it exists**. HP does not publish one name for every Omen. Skip it if the menu is absent.

## 3. Installer choices (Subiquity)

Official walkthroughs:

- [Ubuntu Server — Basic installation](https://ubuntu.com/server/docs/tutorial/basic-installation/)
- [Subiquity — Basic server installation](https://canonical-subiquity.readthedocs-hosted.com/en/latest/howto/basic-server-installation.html)
- [Screen-by-screen](https://canonical-subiquity.readthedocs-hosted.com/en/latest/tutorial/screen-by-screen.html)
- [Configuring storage](https://canonical-subiquity.readthedocs-hosted.com/en/latest/howto/configure-storage.html)

Accept language / installer refresh / keyboard as usual.

### Network during install

The installer configures a **subset of Netplan** (DHCP, static, VLAN, bonds). Wired ports try **DHCP**. For this host, prefer:

- Plug the **5G USB-C NIC** into a USB 3.x/USB4 port and use **that** interface, not the onboard 1G, if both appear.
- **DHCP** is fine if the Ubiquiti gateway has a **DHCP reservation** for this MAC (Plex Remote Access needs a stable LAN IP). Or set a **static** IPv4 on the same screen (method **Manual**: subnet, address, gateway, nameservers — wording from the installer’s network editor).

Do not create a bond of 5G + onboard 1G. Leave proxy empty unless you need one. Keep the default archive mirror if it passes tests.

### Disks — NVMe only

On **Guided storage configuration**, select **Use an entire disk**, and choose **only the ~512 GB NVMe**. That **replaces any partitions or data already there**. Leave both SATA SSDs **untouched**. `setup.sh --phase scratch` will `wipefs`/`mkfs.ext4` them after you type `ERASE-SCRATCH-DISKS`.

**LVM:** Subiquity’s default layout on a single disk is **LVM**. Keep LVM (easy resize). Do **not** encrypt with LUKS on a headless box (Ubuntu: LUKS asks for a passphrase **every boot**).

**Size:** the default LVM `sizing-policy` is **scaled**. Autoinstall reference (same installer): on a VG larger than **200 GiB**, the root LV is only **100 GiB**; the rest stays free in `ubuntu-vg` for snapshots/growth. A 512 GB NVMe hits that rule. Either:

- On the storage summary, grow the root logical volume before confirming, **or**
- After first boot, extend it (Ubuntu LVM): `sudo lvextend -l +100%FREE /dev/ubuntu-vg/ubuntu-lv` then grow the filesystem (`sudo resize2fs` on ext4, which the guided layout uses unless you changed it).

Confirm **Done**, then the destructive-action prompt. Only the NVMe should be in that plan.

### Identity (user)

**Identity** screen: your name, **hostname**, username, password. That user is an **administrator** (`sudo`). Ubuntu: a password is still required for sudo even if you import SSH keys next. This is **not** the Synology media `PUID`/`PGID` user — that comes later in `--phase folders` from `id <media user>` on the NAS.

### SSH

**SSH Setup** (Subiquity and the s390x walkthrough use this title):

- Tick **Install OpenSSH server** (off by default; a default Ubuntu install has **no open ports**).
- Optionally **Import SSH identity** from **GitHub** or **Launchpad**. If you import a key, **password authentication is disabled by default**.
- **Allow password authentication over SSH** is available; keep it until key login works, then you can turn passwords off in `sshd` later.

Sources: [Screen-by-screen — SSH](https://canonical-subiquity.readthedocs-hosted.com/en/latest/tutorial/screen-by-screen.html), [OpenSSH server](https://ubuntu.com/server/docs/how-to/security/openssh-server/).

### Featured snaps

**Featured Server Snaps**: leave them **unticked**, then **Done**. Do **not** install the Docker snap. `--phase docker` installs Docker Engine from [Docker’s apt repository](https://docs.docker.com/engine/install/ubuntu/) (lists Ubuntu 26.04 Resolute).

If a “type of installation” / third-party drivers screen appears, keep the default **Ubuntu Server** (not minimized) and **do not** install NVIDIA there.

Finish with **Reboot** / **Reboot Now**, remove the USB.

## 4. First boot

SSH in with the key (or password). Then:

```bash
sudo apt update
sudo apt full-upgrade
```

Package management: [Managing your software](https://ubuntu.com/server/docs/tutorial/managing-software/). Reboot if the kernel or NVIDIA-related packages require it **before** `--phase nvidia`.

Hostname (if you want to change it):

```bash
hostnamectl
sudo hostnamectl hostname your-hostname
```

[`hostnamectl`](https://www.freedesktop.org/software/systemd/man/latest/hostnamectl.html): `hostname NAME` sets pretty/static/transient names.

Timezone:

```bash
timedatectl status
timedatectl list-timezones
sudo timedatectl set-timezone Area/City
```

Ubuntu: [`timedatectl` / `timesyncd`](https://ubuntu.com/server/docs/how-to/networking/timedatectl-and-timesyncd/). From 25.10, Ubuntu may use **chrony** instead of `systemd-timesyncd`; `timedatectl` still sets the zone.

**unattended-upgrades** is installed by default and applies **security** updates daily. Confirm:

```bash
dpkg -s unattended-upgrades
cat /etc/apt/apt.conf.d/20auto-upgrades
```

You want `Update-Package-Lists` and `Unattended-Upgrade` set to `"1"`. Source: [Automatic updates](https://ubuntu.com/server/docs/how-to/software/automatic-updates/). This script does not change that file.

Confirm SSH key login from another machine before you disable passwords. `ssh -o PreferredAuthentications=publickey user@omen`.

## 5. 5G USB-C NIC

Expected LAN path is the USB-C 5 GbE adapter (see also [`network.md`](network.md)).

```bash
lsusb
ip -br link
ip -br addr
ip route show default
sudo ethtool -i <iface>          # driver, firmware, bus-info
sudo ethtool <iface>             # Speed / Link detected
```

`bus-info` should look like a **USB** path for the 5G stick. `Speed` should be **2500Mb/s** or **5000Mb/s** (or the adapter’s rated speed), not 1000 because it fell back to USB 2.0. Use a USB 3.x/USB4 port.

If there is no new interface:

- Re-seat the dongle; try another USB 3 port.
- `dmesg -T | grep -iE 'usb|r815|cdc_ncm|aqc|atlantic|realtek'`
- If the kernel has no driver, Ubuntu may need a newer `linux-modules-extra` / OEM kernel, or the vendor’s Linux package. Do **not** guess a `.run` blob. Check `lsusb` IDs against the kernel’s USB ethernet drivers.

**Primary interface:** the **default route** should use the 5G NIC. Onboard 1G can stay unconfigured or disconnected so it does not win DHCP.

**Netplan** ([Configuring networks](https://ubuntu.com/server/docs/explanation/networking/configuring-networks/)): files in `/etc/netplan/*.yaml`, `sudo netplan apply`. If Ubiquiti holds a DHCP reservation, `dhcp4: true` on that iface is enough. Optional static example (replace names; `gateway4` is obsolete — use `routes`):

```yaml
network:
  version: 2
  renderer: networkd
  ethernets:
    enx1234abcd:
      dhcp4: false
      addresses:
        - 192.0.2.10/24
      routes:
        - to: default
          via: 192.0.2.1
      nameservers:
        addresses: [192.0.2.1]
```

Interface names are examples only. Prefer `sudo netplan try` over SSH so a bad file rolls back. Match the reservation/static address you will port-forward to **32400** (see [`network.md`](network.md#plex-remote-access-manual)).

## 6. Hand-off: script vs still-manual

Clone this repo and run `sudo ./setup.sh` (see the README). **Do not** pre-install Docker, NVIDIA, or format the SATA disks.

| Already done / stays manual | `setup.sh` does this |
|---|---|
| Ubuntu 26.04 on the NVMe, UEFI, SSH, apt upgrade, hostname/timezone, unattended-upgrades | **preflight** — OS, packages, disks, NICs, GPU, SSH, ufw warning only |
| Secure Boot choice / optional MOK enroll at next reboot | **nvidia** — `ubuntu-drivers autoinstall`, NVIDIA Container Toolkit ([toolkit install](https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/install-guide.html)), GPU test container. Reboot if `nvidia-smi` is not live yet, then re-run the phase. |
| — | **docker** — Docker Engine + Compose plugin from Docker’s apt repo, not the snap |
| Leave SATA blank | **scratch** — format the two SSDs, fstab **without** `nofail`, Docker drop-in |
| Synology NFS share + IDs ([`synology-setup.md`](synology-setup.md)) | **nfs** then **folders** (prompts for NAS `PUID`/`PGID`) |
| Ubiquiti firewall, DHCP reservation, Plex port-forward | **secrets** / **containers** / **summary** — compose stack, API wiring |
| Plex claim, libraries, NVENC, Remote Access UI; Prowlarr indexers; Seerr wizard; FileFlows flows | Still manual (README) |

Firewalling stays on Ubiquiti. This stack does not configure ufw.
