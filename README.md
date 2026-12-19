# VPS Network & Latency Optimizer

<p align="center">
  <img src="https://img.shields.io/badge/OS-Linux%20(Universal)-blue?logo=linux&logoColor=white" alt="Linux" />
  <img src="https://img.shields.io/badge/Shell-Bash-4EAA25?logo=gnu-bash&logoColor=white" alt="Bash" />
  <img src="https://img.shields.io/badge/Congestion%20Control-BBR%20%2B%20FQ-success" alt="BBR" />
  <img src="https://img.shields.io/badge/Anti--Bufferbloat-Tuned-blueviolet" alt="Anti-Bufferbloat" />
  <img src="https://img.shields.io/badge/License-MIT-green.svg" alt="License" />
  <img src="https://img.shields.io/badge/PRs-Welcome-brightgreen.svg" alt="PRs Welcome" />
</p>

A universal Linux kernel tuning and lightweight RAM hygiene script for VPSs. It enables TCP BBR with live `fq` pacing, fixes common jumbo-frame MTU and UDP buffer bottlenecks for WireGuard/QUIC/Hysteria2, caps journald bloat, enables zram on small servers, and supports a full rollback.

---

## Quick Start

Run directly as `root`:

```bash
curl -sSL https://raw.githubusercontent.com/deathline94/vps-optimizer/main/optimize.sh | sudo bash
```

With optional flags:

```bash
# Also configure fastest DNS (9.9.9.9 / 1.1.1.1 / 8.8.8.8) and disable idle headless services
bash <(curl -fsSL https://raw.githubusercontent.com/deathline94/vps-optimizer/main/optimize.sh) --dns --debloat

# Skip automatic zram on <= 2 GB RAM VPSs
bash <(curl -fsSL https://raw.githubusercontent.com/deathline94/vps-optimizer/main/optimize.sh) --no-zram
```

### Flags

| Flag | Description |
| :--- | :--- |
| `--zram` | Force-enable zram compressed swap regardless of RAM size |
| `--no-zram` | Skip zram setup even on VPSs with `<= 2 GB` RAM |
| `--dns` | Benchmark `9.9.9.9`, `1.1.1.1`, and `8.8.8.8` and apply the fastest two via a `systemd-resolved` drop-in |
| `--debloat` | Disable unused headless services (`multipathd`, `atop`, `atopacct`, `packagekit`, and `snapd` only if no user snaps are installed) |
| `-r`, `--rollback` | Revert all changes applied by the script |
| `-h`, `--help` | Print CLI usage and exit |

---

## Clean Rollback

To revert all sysctl, qdisc, MTU, TCPMSS, journald, zram, DNS, and debloat changes made by this script:

```bash
curl -sSL https://raw.githubusercontent.com/deathline94/vps-optimizer/main/optimize.sh | sudo bash -s -- --rollback
```

---

## What It Applies

### Network Stack & Sysctl

| Parameter / Action | Optimized Value | Purpose |
| :--- | :--- | :--- |
| `net.ipv4.tcp_congestion_control` | `bbr` *(if supported)* | Low-latency congestion control |
| `net.core.default_qdisc` | `fq` *(applied live too)* | Fair Queuing with packet pacing without needing a reboot |
| `net.core.rmem_max` / `wmem_max` | `20 MB` / `25 MB` / `32 MB` | Decoupled from TCP ceiling to stop UDP drops on QUIC, Hysteria2, and WireGuard |
| `net.ipv4.tcp_rmem` / `tcp_wmem` max | `8 MB` / `16 MB` / `32 MB` | Scaled by total RAM (`<2 GB`, `2-8 GB`, `8 GB+`) |
| `net.core.rmem_default` / `wmem_default` | `256 KB` (`512 KB` on 8 GB+) | Prevents small default socket buffers from dropping bursts |
| `net.ipv4.tcp_notsent_lowat` | `16384` (16 KB) | Reduces bufferbloat in multiplexed HTTP/2 and XHTTP streams |
| `net.ipv4.tcp_fastopen` | `3` | Enables TCP Fast Open for client and server |
| `net.ipv4.tcp_slow_start_after_idle` | `0` | Keeps CWND warm across idle periods |
| `net.ipv4.tcp_base_mss` | `1360` | Aligned with the IPv4 `TCPMSS` clamp to avoid slow 1024-byte fallbacks |
| Interface MTU guard | `1500` *(if `> 1500`)* | Stops jumbo-frame stalls and oversized `fq` pacing quantums, persisted via `vps-optimizer-net.service` |
| `net.ipv4.ip_local_reserved_ports` | TCP listeners + fixed UDP | Reserves listening ports without capturing ephemeral outbound UDP sockets |
| `net.ipv4.tcp_tw_reuse` / `tcp_fin_timeout` | `1` / `15` | Faster recycling of closed sockets |
| `net.core.somaxconn` / `tcp_max_syn_backlog` | `8192` | Larger connection backlog for concurrent traffic |
| `fs.file-max` / `fs.nr_open` | `2097152` | Prevents "Too many open files" errors |

### RAM & CPU Hygiene

| Change | Default | Purpose |
| :--- | :--- | :--- |
| `systemd-journald` cap | Always on | Limits logs to `100M` disk / `32M` runtime and vacuums old logs |
| `vm.swappiness` / `vm.vfs_cache_pressure` | Always on | `30` with zram (`10` without) and `50` VFS cache pressure |
| `zram` compressed swap (`lzo-rle`, prio `100`) | Auto on `<= 2 GB` RAM | Absorbs memory spikes in RAM instead of thrashing disk swap (override with `--zram` / `--no-zram`) |
| Fast DNS (`systemd-resolved` drop-in) | Opt-in (`--dns`) | Sets the fastest two resolvers from `9.9.9.9`, `1.1.1.1`, `8.8.8.8` |
| Headless service debloat | Opt-in (`--debloat`) | Disables unused daemons and records them in `/var/lib/vps-optimizer/disabled-services` for rollback |

---

## Compatibility

- Ubuntu 20.04 / 22.04 / 24.04 LTS
- Debian 10 / 11 / 12
- CentOS 7 / 8 / 9
- AlmaLinux & Rocky Linux 8 / 9
- Arch Linux

---

## Verification

```bash
# 1. Verify BBR and FQ
sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc

# 2. Verify live qdisc and MTU on your default interface
ip link show eth0
tc qdisc show dev eth0

# 3. Verify MSS clamping rules
iptables -t mangle -L -n -v | grep TCPMSS

# 4. Verify zram swap (when enabled)
swapon --show
```

---

## Contributing

Pull requests and issues are welcome.

---

## License

This project is licensed under the [MIT License](LICENSE).
