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

The two 500 GB SSDs are **plain SATA**, not RAID. If the firmware offers **Storage Options** / **SATA** / **SATA emulation**, set it to **AHCI**, not RAID/Intel RST. HP’s generic desktop BIOS lists **Storage → Storage Options**: “Change from SATA emulation to AHCI.” Omen models that use **UEFI HII Configuration** may instead talk about Intel Rapid Storage / RAID — **do not** build a RAID of those two SSDs; the setup script treats them as two independent ext4 disks (format or reuse). If you cannot find a SATA-mode item, leave defaults and confirm in Linux with `lsblk -d -o NAME,TRAN,MODEL` (`sata` on both scratch disks).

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

- Plug the **UniFi 5G Ethernet Adapter** (`UACC-Adapter-RJ45-USBC-5GE`) into a **USB 3.2 Gen 2 (10 Gbps)** USB-C port and use **that** interface, not the onboard 1G, if both appear. See [§5](#5-unifi-usb-c-5gbe-adapter-uacc-adapter-rj45-usbc-5ge).
- **DHCP** is fine if the Ubiquiti gateway has a **DHCP reservation** for this MAC (Plex Remote Access needs a stable LAN IP). Or set a **static** IPv4 on the same screen (method **Manual**: subnet, address, gateway, nameservers — wording from the installer’s network editor).

Do not create a bond of 5G + onboard 1G. Leave proxy empty unless you need one. Keep the default archive mirror if it passes tests.

### Disks — NVMe only

On **Guided storage configuration**, select **Use an entire disk**, and choose **only the ~512 GB NVMe**. That **replaces any partitions or data already there**. Leave both SATA SSDs **untouched** if you can. `setup.sh --phase scratch` formats them as independent ext4 disks after you type `ERASE-SCRATCH-DISKS`. If they already have a filesystem (whole-disk or a partition, mounted or not, in `/etc/fstab` or not), the scratch phase **offers to keep it** (default; `--yes` also reuses) and only writes mount points, UUID fstab lines (no `nofail`), permissions, and sentinels.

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

**Featured Server Snaps**: leave them **unticked**, then **Done**. Do **not** install the Docker snap. `--phase docker` installs Docker Engine from [Docker’s apt repository](https://docs.docker.com/engine/install/ubuntu/) (lists Ubuntu 26.04 Resolute). If Engine + the Compose plugin are already installed and working, that phase skips the reinstall but still enables the service, wires NVIDIA Container Toolkit if `nvidia-ctk` is present, and ensures the invoking user is in the `docker` group. Snap Docker is detected and refused: it breaks this stack’s bind mounts and GPU passthrough.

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

## 5. UniFi USB-C 5GbE adapter (UACC-Adapter-RJ45-USBC-5GE)

This stack expects Dave’s **UniFi 5G Ethernet Adapter**, SKU **UACC-Adapter-RJ45-USBC-5GE** (USB-C to one 5 GbE RJ45). Sources: [tech specs](https://techspecs.ui.com/unifi/accessories/uacc-adapter-rj45-usbc-5ge), [store](https://store.ui.com/us/en/category/accessories-cables-dacs/collections/pro-store-ethernet-adapter/products/uacc-adapter-rj45-usbc-5ge).

**Chipset:** Ubiquiti’s adapter guide lists the **5G Adapter** (and AirWire) as **Realtek RTL8157**. Source: [UniFi AirWire, USB-C, and Thunderbolt Ethernet Adapters (5G & 10G)](https://help.ui.com/hc/en-us/articles/30604639280919-UniFi-AirWire-USB-C-and-Thunderbolt-Ethernet-Adapters-5G-10G). Realtek’s own product line for that chip is “USB 3.2 Gen2” 5G. Source: [Realtek USB NIC software](https://www.realtek.com/Download/List?cate_id=585).

**USB ID:** Ubiquiti does **not** publish a VID:PID. RTL8157 dongles use Realtek’s **`0bda:8157`**. A UniFi Community report for this 5G Ethernet Adapter on Linux saw `8157 Realtek Semiconductor Corp. 5G Ethernet Adapter`; the same user’s kernel bug report shows `ID 0bda:8157`. Sources: [Community thread](https://community.ui.com/questions/Praise-and-feedback-for-the-5G-Ethernet-Adapter/28005555-0208-4a12-82f9-e4eb714cbc94), [oracle/linux-uek#43](https://github.com/oracle/linux-uek/issues/43). Confirm on the Omen:

```bash
lsusb | grep -iE '0bda:8157|Realtek'
```

If the ID is different, use whatever `lsusb` prints; do not assume Ubiquiti rebadged the VID.

### In-kernel driver vs Ubuntu 26.04

The kernel module is **`r8152`** (`CONFIG_USB_RTL8152`), not a separate `r8157` driver.

- Mainline added RTL8157 / **`0bda:8157`** to `drivers/net/usb/r8152.c` in **Linux 7.1**. Sources: [LKDDb for 0bda:8157](https://linux-hardware.org/?id=usb%3A0bda-8157) (“supported by kernel versions **7.1** and newer”), Brostrend’s RTL8157-CG table (minimum kernel **7.1**, 2026-06-14) [USB to Ethernet adapters](https://linux.brostrend.com/r8152/).
- Ubuntu **26.04 LTS ships Linux 7.0**, not 7.1. Sources: [Ubuntu 26.04 changes — Linux kernel 7.0](https://documentation.ubuntu.com/release-notes/26.04/changes-since-previous-interim/index.html.md), [`linux-image-generic` on resolute](https://packages.ubuntu.com/resolute/linux-image-generic) (7.0.0-x).

So on a **stock 26.04 generic kernel, in-tree `r8152` is not documented as supporting this ID yet**. Older kernels typically bind **`cdc_ncm`**, which can leave the link at half duplex / well below 5 GbE. Sources: UniFi Community + [oracle/linux-uek#43](https://github.com/oracle/linux-uek/issues/43); Brostrend (cdc_ncm “compatibility” driver). Ubiquiti’s Linux note says recent distros use a “built-in Realtek driver” and that `ethtool` may look wrong until you install Realtek’s own driver (they call that cosmetic). That does **not** override the 7.0 vs 7.1 gap — **check the bound driver**.

Healthy on a USB 10 Gbps port, with `r8152`, and a 5G switch/AP:

```text
lsusb -t          # the adapter’s node: Driver=r8152, parent hub 10000M (not 480M)
ethtool -i <iface>
  driver: r8152
  bus-info: usb-...
ethtool <iface>
  Speed: 5000Mb/s
  Duplex: Full
  Link detected: yes
```

`Speed:` is the **Ethernet** link (should be **5000Mb/s** to a 5G port; 2500Mb/s or 1000Mb/s if the far end is slower). The **USB** rate is the `lsusb -t` number on that device (`10000M` = USB 3.2 Gen 2). If `Driver=cdc_ncm`, you are on the compatibility path — see fallback below.

### USB port on the Omen (need 10 Gbps USB for a solid 5G)

Ubiquiti: the 5G adapter needs a **USB-C 3.1 Gen 1 (5 Gbps) or higher** port “to reach full speeds”; slower ports “may limit performance or may not work at all.” Source: [same Help Center article](https://help.ui.com/hc/en-us/articles/30604639280919-UniFi-AirWire-USB-C-and-Thunderbolt-Ethernet-Adapters-5G-10G).

USB 3.1/3.2 **Gen 1 is only 5 Gbps on the wire**, which is the same order as 5GbE after protocol overhead. Independent RTL8157 reports: on a **5000M** USB hub the Ethernet throughput sits around ~3 Gbps and can be unstable; on a **10000M** (USB 3.2 Gen 2) hub it is solid. Prefer a **10 Gbps** USB-C port even though Ubiquiti’s minimum is Gen 1.

HP Omen I/O **varies by SKU**. Several 9th-gen Obelisk (875-xxxx) and later Omen desktop specs list a **rear motherboard USB Type-C 3.1/3.2 Gen 2 (10 Gbps)** plus a separate GPU **VirtualLink** USB-C that is **not** a general data port. Example: [OMEN Obelisk 875-1010 datasheet](https://www.hp.com/content/dam/hpi/press/press-kits/2018/hp-at-ces-2019/datasheets/875-1010_r1_jr_40710_12-18-18.pdf) (“1 USB 3.1 Gen 2 Type-C™” rear). Do **not** assume your chassis matches that. Plug the UniFi adapter into a motherboard USB-C, then:

```bash
lsusb -t
```

The adapter should hang off a hub line ending in **`10000M`**, not `5000M` or `480M`. If you only see `5000M`, try the other USB-C (rear vs front) until `lsusb -t` shows `10000M`.

### Autosuspend / link drops

USB autosuspend can idle the dongle (`power/control` = `auto`). Kernel: write **`on`** to disable autosuspend for that device. Source: [USB power management](https://www.kernel.org/doc/Documentation/usb/power-management.txt).

```bash
# After lsusb, find the device path under /sys/bus/usb/devices/*/idProduct == 8157
echo on | sudo tee /sys/bus/usb/devices/<bus-id>/power/control
```

Persist (udev, same IDs as above — change if `lsusb` differs):

```
ACTION=="add", SUBSYSTEM=="usb", ATTR{idVendor}=="0bda", ATTR{idProduct}=="8157", ATTR{power/control}="on"
```

Save as `/etc/udev/rules.d/99-rtl8157-no-autosuspend.rules`, then `sudo udevadm control --reload` and replug.

Also check USB autosuspend is not forced globally (`usbcore.autosuspend`). If the link dies after idle or suspend, this is the first fix to try.

### Predictable names and netplan (pin by MAC)

USB NICs often appear as **`enx` + MAC** under systemd’s [predictable interface names](https://www.freedesktop.org/wiki/Software/systemd/PredictableNetworkInterfaceNames/). The name can still change if you move ports. Pin by **permanent MAC** in Netplan (`match.macaddress` + optional `set-name`). Sources: [Netplan YAML — match](https://netplan.readthedocs.io/en/stable/netplan-yaml/), [Match by MAC](https://netplan.readthedocs.io/en/latest/matching-interface-by-mac-address/).

```bash
ip link show
# use the link/ether of the USB NIC, not a locally administered / random MAC
```

Example (`aa:bb:cc:dd:ee:ff` is a placeholder). DHCP reservation on Ubiquiti is enough for addressing; this only keeps the *name* stable:

```yaml
network:
  version: 2
  renderer: networkd
  ethernets:
    unifi5g:
      match:
        macaddress: aa:bb:cc:dd:ee:ff
      set-name: unifi5g
      dhcp4: true
```

Optional static (same `match`; `gateway4` is obsolete — use `routes`). Source: [Configuring networks](https://ubuntu.com/server/docs/explanation/networking/configuring-networks/):

```yaml
      dhcp4: false
      addresses:
        - 192.0.2.10/24
      routes:
        - to: default
          via: 192.0.2.1
      nameservers:
        addresses: [192.0.2.1]
```

`sudo netplan try` over SSH. Onboard 1G should not hold the default route. The reservation/static address is what you port-forward to **32400** ([`network.md`](network.md#plex-remote-access-manual)).

### Fallback: Realtek out-of-tree driver (only if in-tree fails)

Use this **only** if `lsusb -t` shows `cdc_ncm` (or no ethernet iface) on kernel 7.0.

1. Official tarball: [Realtek USB NIC Linux driver](https://www.realtek.com/Download/List?cate_id=585) — as of 2026-06-10, **2.22.1**, “USB NIC Linux driver for kernel **up to 7.0**” (matches 26.04).
2. Follow Realtek’s `readme` in that archive (`make` / `make install`). Ubuntu’s NVIDIA/Secure Boot story applies: a DKMS/out-of-tree module may need a **MOK** if Secure Boot stays on.
3. Blacklist `cdc_ncm` if it keeps grabbing the device (same UniFi Community / UEK reports).
4. Replug; confirm `Driver=r8152` and `Speed: 5000Mb/s`.

Ubiquiti also links “Download Realtek Linux Driver” from the Help Center article above. Do not use an NVIDIA-style `.run` from a random mirror.

```bash
lsusb
lsusb -t
ip -br link
ip route show default
sudo ethtool -i unifi5g
sudo ethtool unifi5g
```

`--phase preflight` warns if `0bda:8157` is missing or the USB NIC is not linked at **5000Mb/s**.

## 6. Hand-off: script vs still-manual

Clone this repo and run `sudo ./setup.sh` (see the README). Prefer not to pre-install Docker (especially not the snap), NVIDIA, or format the SATA disks — but the script is safe if you already did the last two: it reuses an existing Docker Engine/Compose install and existing scratch filesystems unless you opt to format.

| Already done / stays manual | `setup.sh` does this |
|---|---|
| Ubuntu 26.04 on the NVMe, UEFI, SSH, apt upgrade, hostname/timezone, unattended-upgrades | **preflight** — OS, packages, disks, NICs, GPU, SSH, ufw warning only |
| Secure Boot choice / optional MOK enroll at next reboot | **nvidia** — `ubuntu-drivers autoinstall`, NVIDIA Container Toolkit ([toolkit install](https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/install-guide.html)), GPU test container. **`nvidia-smi` usually does not work until you reboot.** The script treats that as a planned pause (not a crash): reboot, complete a blue **Enroll MOK** screen if Secure Boot shows one, then run the exact `sudo ./setup.sh --phase nvidia` command it prints. If you already rebooted and `nvidia-smi` still fails, it prints Secure Boot / MOK next steps instead of asking for another blind reboot. |
| Optional: Docker Engine already installed (not the snap); user already in `docker` group | **docker** — skip reinstall if Engine + Compose work; still enable the service, `nvidia-ctk`, hello-world; skip `usermod` if the user is already in `docker` |
| Leave SATA blank, **or** SSDs already formatted | **scratch** — reuse existing filesystems (default) or format after `ERASE-SCRATCH-DISKS`; fstab **by UUID without** `nofail`; Docker drop-in |
| Synology NFS share + IDs ([`synology-setup.md`](synology-setup.md)) | **nfs** then **folders** (prompts for NAS `PUID`/`PGID`) |
| Ubiquiti firewall, DHCP reservation, Plex port-forward | **secrets** / **containers** / **summary** — compose stack, API wiring |
| Plex claim, libraries, NVENC, Remote Access UI; Prowlarr indexers; Seerr wizard; FileFlows flows | Still manual (README) |

Firewalling stays on Ubiquiti. This stack does not configure ufw.
