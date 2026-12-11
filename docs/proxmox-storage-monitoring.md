# Proxmox storage monitoring: which source sees what

Background for deciding where CT/VM disk space is monitored. Checked 2026-12-11 against PVE 9 (OpenZFS 2.4) and Zabbix 8.0.

## What each source can see

| Source | CT root disk | CT mount points | Ceph-backed CT disks | Notes |
|---|---|---|---|---|
| Proxmox VE by HTTP (7.0/template_app_proxmox.yaml) | yes, every CT, with CT name | **no**, the API reports only rootfs usage (`status/current` `disk`/`maxdisk`) | rootfs only | Backend-independent. |
| PVE agent on the node (8.0/template_os_proxmox.yaml, FS discovery) | ZFS/dir only | ZFS/dir only | **no**, a node shows no Ceph disks in `df` | Sees every mounted ZFS subvol, but not which one is rootfs. |
| Linux CT by Zabbix agent (agent inside the CT) | yes | yes | yes | Only important CTs get it. |
| ZFS by Zabbix agent (8.0/template_os_zfs.yaml) | dataset used/available/snapshots, no alerts | same | no | ZFS view, not filesystem view. |
| Ceph by Zabbix agent 2 (official) | no | no | pool fill level only | 8.0: use native (librados) mode; restful mode stops working with Ceph 20 (Tentacle). The plugin is a separate loadable plugin since 8.0. |
| Proxmox VE by OTLP (official 8.0) | no | no | no | Node items only (CPU, memory, swap, the node's root FS, ARC size): no guests, no storage, no discovery. It needs a proxy APM collector (gRPC) with ClickHouse, and PVE sends OTLP over HTTP/JSON only, so a collector is needed in between. |

**Conclusion:** filesystem usage of a CT mount point on Ceph is visible only from inside the CT. No node-side template (HTTP, OTLP, Ceph, agent) closes that gap.

## Pitfalls

- PVE volume names don't tell rootfs from mount point: `subvol-<id>-disk-<n>` numbers are assigned in order, and a move or restore takes the next free number. Only the CT config (`rootfs:` / `mpN:` in `/etc/pve/lxc/<id>.conf`, readable by root and www-data only) says which is which.
- Custom-named volumes exist too (e.g. `subvol-104-disk-data`).
- For ZFS subvols with a size set in PVE, the node's `df` reports the `refquota` as total, so FS discovery shows the same usage as the CT itself.
