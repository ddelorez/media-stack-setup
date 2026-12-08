# Synology DS1813+ (DSM 7.1) checklist

Do this **before** the Ubuntu `nfs` setup phase. Menu names below are taken from Synology Knowledge Center articles for DSM 7, not guessed. The DS1813+ stops at DSM 7.1.1; its NFS maximum is **NFSv4.0**, so the Linux mount must use `vers=4.0`.

## 1. Shared folder

[Create a Shared Folder](https://kb.synology.com/en-us/DSM/help/DSM/AdminCenter/file_share_create?version=7)

1. Go to **Control Panel > Shared Folder**.
2. Click **Create > Create Shared Folder**.
3. Specify a name (for example `media`) and description.
4. In **Location**, select the volume that holds the library.
5. Recycle Bin is optional. Do **not** enable shared-folder encryption or WriteOnce for this library (encryption complicates NFS; WriteOnce blocks *arr imports).
6. Finish the wizard.

The NFS mount path is shown later on the NFS Permissions tab as `/[volume name]/[shared folder name]` (for example `/volume1/media`).  
Tutorial that states the same Control Panel path for DSM 7.0+: [How to access files via NFS on the local network](https://kb.synology.com/en-us/DSM/tutorial/How_to_access_files_on_Synology_NAS_within_the_local_network_NFS).

## 2. NFS service, maximum protocol, NFSv4 domain

[NFS](https://kb.synology.com/en-global/DSM/help/DSM/AdminCenter/file_winmacnfs_nfs?version=7)

1. Go to **Control Panel > File Services > NFS**.
2. Tick **Enable NFS service**.
3. Set **Maximum NFS protocol** to **NFSv4** (not NFSv4.1). Synology documents NFSv4.1 as unsupported on several package architectures; the DS1813+ in this design is limited to NFSv4.0 anyway.
4. Click **Advanced Settings**.
5. Enter a custom name in the **NFSv4 domain** field. Pick a stable string (for example `lan` or `localdomain`) and use **exactly the same** value in `/etc/idmapd.conf` on Ubuntu (`Domain = …`). Synology’s note: if the client idmapd domain does not match, “file operations associated with the username will fail.” The field is optional on the NAS, but leaving both sides blank is how idmap surprises happen; set it explicitly on both.
6. Click **Apply**.

Related: [How can I configure a NFS shared folder to use Kerberos?](https://kb.synology.com/en-global/DSM/tutorial/how_to_set_up_kerberized_NFS) also shows DSM 7.0+ **Control Panel > File Services > NFS**, **Maximum NFS protocol** = NFSv4, and **Advanced Settings > NFSv4 domain**. This stack uses **AUTH_SYS**, not Kerberos; skip Kerberos Settings.

## 3. NFS permission rule (squash and security)

[Assign NFS Permissions](https://kb.synology.com/en-global/DSM/help/DSM/AdminCenter/file_share_privilege_nfs?version=7)

1. **Control Panel > Shared Folder**, select the media folder, **Edit > NFS Permissions**.
2. **Create**.
3. **Hostname or IP:** the Omen’s LAN address (single host) or your LAN CIDR (for example `192.168.1.0/24`). Prefer the single host.
4. **Privilege:** Read/Write.
5. **Security:** **AUTH_SYS** (UID/GID from the NFS client).
6. **Squash:** **No mapping** so the container `PUID`/`PGID` are preserved. Synology: with AUTH_SYS, “the client must have exactly the same numerical UID and GID on the NFS client and Synology NAS, or else the client will be assigned the permissions of others.”
7. **Enable asynchronous:** optional (faster, slightly less safe on power loss).
8. **Allow connections from non-privileged ports (ports higher than 1024):** enable. Docker and the Ubuntu userland NFS client use ports > 1024.
9. **Allow users to access mounted subfolders:** enable.
10. **OK**, then **OK**. Copy the mount path from the bottom-left of the NFS Permissions tab.

Do **not** choose “Map all users to admin” unless you are stuck debugging permissions. That maps everyone to the DSM admin and hides UID mismatches.

## 4. User and group ID match

[Create a User](https://kb.synology.com/en-global/DSM/help/DSM/AdminCenter/file_user_create?version=7)  
[What are the UID and GID ranges reserved by Synology?](https://kb.synology.com/en-us/DSM/tutorial/UID_GID_reserved_by_Synology) (updated 8 Apr 2026)

1. **Control Panel > User & Group > User > Create** (User Creation Wizard).
2. Name the user `media` (or anything you will remember). Do not put this user in **administrators** unless you have a reason.
3. On **Assign shared folders permissions**, grant that user **Read/Write** on the media shared folder.
4. DSM **does not offer a UID field in the wizard**. Local users land in **1024–20,000**. UIDs **0–1023 are system accounts**: quotas are not calculated and **custom permissions are ignored**. Do **not** run the stack as Linux UID 1000 against this NAS.
5. Local groups land in **65,536–95,536**.

After creating the user, SSH to the NAS (or use **Control Panel > Terminal & SNMP** if you enable it) and run:

```bash
id media
```

Example output: `uid=1027(media) gid=65536(media) groups=65536(media)`. Those two numbers are what Ubuntu must use.

`sudo ./setup.sh --phase folders` **prompts** for PUID and PGID (defaults `1026:65536` if you press Enter). Type the values from `id <media user>` on the NAS rather than assuming the default. The script writes them to `.env` and creates a matching Linux account. UIDs below 1024 are rejected.

Also grant the same user Read/Write in **Control Panel > Shared Folder > Edit > Permissions** ([Assign Shared Folder Permissions](https://kb.synology.com/en-us/DSM/help/DSM/AdminCenter/file_share_privilege?version=7)).

Also grant the same user Read/Write in **Control Panel > Shared Folder > Edit > Permissions** ([Assign Shared Folder Permissions](https://kb.synology.com/en-us/DSM/help/DSM/AdminCenter/file_share_privilege?version=7)).

## 5. Bond / LACP

[Link Aggregation](https://kb.synology.com/en-us/DSM/help/DSM/AdminCenter/connection_network_linkaggr?version=7)

1. On the Ubiquiti switch, create an LACP LAG on the two Synology 1G ports first (or you risk losing DSM access).
2. On DSM: **Control Panel > Network > Network Interface > Create > Create Bond**.
3. Mode: **IEEE 802.3ad Dynamic Link Aggregation**.
4. Select both LAN interfaces, set IPv4, **Apply**.
5. You should see **Bond 1** in the interface list.

If the bond will not create: [I can't create an IEEE 802.3ad Dynamic Link Aggregation bond](https://kb.synology.com/en-us/DSM/tutorial/Why_cant_I_create_LACP8023_ad_bond) — one switch, LACP (802.1AX) on the switch, STP off, ports in dynamic mode.

A single NFS/TCP flow still tops out around 1G. See `docs/network.md`.

## 6. What the Ubuntu script will do

`sudo ./setup.sh --phase nfs` asks for NAS IP (no default), export path, and the NFSv4 domain, writes `Domain` in `/etc/idmapd.conf`, and mounts:

```text
vers=4.0,rw,_netdev,hard,timeo=600,retrans=2,noatime,rsize=1048576,wsize=1048576
```

It then checks read, write, and `ln` hardlink inside the share. If hardlink fails, *arr will copy instead of import-by-link.
