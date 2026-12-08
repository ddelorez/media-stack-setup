# Network notes (5G NIC and LACP)

This stack is **LAN only**. No tunnels, reverse proxies, or published internet ports are configured.

## Omen: 5G USB-C NIC

The media host is expected to use a 5 Gbps USB-C Ethernet adapter as its LAN path to the rest of the network.

- Identify the interface after boot: `ip -br link` and `lshw -class network -short`.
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

## Firewall (ufw and Docker)

`sudo ./setup.sh --phase firewall` prompts for a LAN CIDR. It:

1. Allows that subnet to SSH **before** enabling ufw, and refuses to enable if that rule is missing (also keeps the current SSH client if it sits outside the CIDR).
2. Allows that subnet to the app TCP ports: 32400, 8080, 9696, 8989, 7878, 6767, 19200, 5055.
3. Installs a oneshot unit that fills Docker’s **DOCKER-USER** chain: established flows, RETURN for the LAN CIDR, DROP otherwise.

**Why DOCKER-USER exists.** Docker publishes container ports with DNAT in the `nat` table. That traffic never hits ufw’s `INPUT`/`OUTPUT` rules. Docker’s own docs: [Packet filtering and firewalls](https://docs.docker.com/engine/network/packet-filtering-firewalls/) (“Docker and ufw”) and [Docker with iptables](https://docs.docker.com/engine/network/firewall-iptables/) (`DOCKER-USER` is the place for user policy; example: allow only a subnet).

Plex uses `network_mode: host`, so 32400 **does** go through ufw INPUT. FileFlows, Seerr, and the *arrs are published on `0.0.0.0` and need DOCKER-USER.

`--dry-run` prints this phase without enabling ufw. Re-run `--phase firewall` is idempotent (old `media-stack` iptables comments are removed first).
