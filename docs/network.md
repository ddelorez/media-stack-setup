# Network notes (5G NIC, LACP, Plex remote)

*arr, SABnzbd, FileFlows, and Seerr are LAN-only (`0.0.0.0` published ports). There is no reverse proxy in this stack. Plex Remote Access is a **manual** router port forward plus Plex settings (below). Firewalling is expected on the **Ubiquiti** gear, not on the Omen.

## Omen: 5G USB-C NIC

The media host uses a **UniFi 5G Ethernet Adapter** (`UACC-Adapter-RJ45-USBC-5GE`, Realtek **RTL8157**). Detection, kernel/`r8152` vs `cdc_ncm`, USB 10 Gbps port, autosuspend, and netplan-by-MAC are in [`ubuntu-install.md` §5](ubuntu-install.md#5-unifi-usb-c-5gbe-adapter-uacc-adapter-rj45-usbc-5ge).

- Identify the interface after boot: `ip -br link`, `lsusb`, `ethtool -i <iface>`, and `lshw -class network -short`.
- Prefer a USB 3.x / USB4 port that is wired to a high-speed controller; a USB 2.0 fallback will cap well below 1G.
- Configure IPv4 with netplan (`/etc/netplan/`) or NetworkManager. Give the host a **static DHCP reservation** or a static address on the same subnet as the Synology.
- Do not bond the 5G NIC with a slower onboard NIC unless you know the hashing implications. For a single client talking to a 2x1G NAS bond, one extra 1G path on the Omen does not raise a single TCP stream.

If the 5G adapter drops after suspend or reboot, check `dmesg | grep -iE 'usb|r815|aqc|realtek'` and that the NIC is not power-managed off (`powertop` / USB autosuspend).

## Synology DS1813+: 2x1G LACP

On DSM, combine the two 1G ports with **IEEE 802.3ad Dynamic Link Aggregation** (LACP). Official steps:

- [Link Aggregation](https://kb.synology.com/en-us/DSM/help/DSM/AdminCenter/connection_network_linkaggr?version=7) — Control Panel > Network > Network Interface > Create > Create Bond > IEEE 802.3ad Dynamic Link Aggregation.
- [Cannot create an 802.3ad bond](https://kb.synology.com/en-us/DSM/tutorial/Why_cant_I_create_LACP8023_ad_bond) — one switch, LACP enabled, STP off on those ports, ports in dynamic mode.

On the Ubiquiti switch, create an LACP/802.3ad LAG with the two Synology ports **before** or immediately as you create the DSM bond, or you can lock yourself out of DSM.

## Throughput you should expect

IEEE 802.3ad hashes flows (typically src/dst MAC+IP+port). **One NFS TCP connection uses one member of the bond**, so a single copy or a single SABnzbd unpack-to-library import tops out around **1 Gbps**, not 2 Gbps.

What LACP *does* buy you:

- ~2 Gbps **aggregate** when two different flows hash onto different ports (for example Plex streaming + a second client, or two concurrent copies).
- Failover if one cable or SFP dies.

The Omen’s 5G NIC does not change that single-flow ceiling toward the DS1813+. It mainly keeps the host from being the bottleneck when several LAN clients talk to Plex at once, or when the host also uses a faster path to other devices.

For NFS, the mount uses `vers=4.0` (the DS1813+ maximum), `rsize`/`wsize` 1 MiB, `hard`, and `_netdev`. See `docs/synology-setup.md`.

## Plex Remote Access (manual)

Do not automate this. Match Dave’s own server: a **custom external port** on the upstream router, forwarded to **32400** on the Plex host, then Plex Remote Access with that public port entered by hand.

Plex documents this in:

- [Remote Streaming (Setting Up Remote Access)](https://support.plex.tv/articles/200289506-remote-access/) — **Settings > Server > Remote Access** in Plex Web App; forward an external port of your choice to internal **32400**; if you already forwarded, enable **Manually specify public port**, enter that external port, then **Retry**.
- [Troubleshooting Remote Access](https://support.plex.tv/articles/200931138-troubleshooting-remote-access/) — static LAN IP / DHCP reservation, WAN port (any valid, often 20000–50000) → LAN **32400/tcp**, then the Plex UI steps.

### Router

1. Give the Omen a **DHCP reservation** (Plex: “generally the more elegant solution”) or a static address on the host so the forward does not break when DHCP changes. ([Troubleshooting Remote Access](https://support.plex.tv/articles/200931138-troubleshooting-remote-access/))
2. On Ubiquiti, forward **WAN/external TCP port** (your choice) to the Omen’s LAN IP, **LAN/internal port 32400**. Plex: internal must always be 32400.

### Plex Web App

From [Troubleshooting Remote Access](https://support.plex.tv/articles/200931138-troubleshooting-remote-access/):

1. Open Plex Web App and make sure you’re signed in to your Plex account on the server under **Settings > Server > General**.
2. Go to **Settings > Server > Remote Access**.
3. If needed, toggle the **Show Advanced** button.
4. Enable the **Manually specify public port** checkbox.
5. Enter the WAN/External Port from the router into the box.
6. Use the **Retry** or **Apply** button.

Plex: if you do not enable **Manually specify public port**, the server will not use the specified port. The overview article also notes that if Remote Access is disabled, use **Enable Remote Access** first. ([Remote Access](https://support.plex.tv/articles/200289506-remote-access/))

This stack does not configure ufw. If preflight reports ufw active, leave policy to you and to Ubiquiti.
