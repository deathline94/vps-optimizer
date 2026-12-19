#!/bin/bash
# ==============================================================================
# Universal VPS Network Stack, Sysctl & Resource Optimization Script
# Anti-Censorship, Low Latency, Anti-Fragmentation, BBR, ZRAM & Hygiene
# Suitable for Linux VPSs (Ubuntu, Debian, CentOS, AlmaLinux, RockyLinux, Arch)
# ==============================================================================

set -euo pipefail

SYSCTL_CUSTOM="/etc/sysctl.d/99-vps-network-tuning.conf"
MODULES_CONF="/etc/modules-load.d/bbr.conf"
JOURNALD_CONF="/etc/systemd/journald.conf.d/99-vps-optimizer.conf"
RESOLVED_CONF="/etc/systemd/resolved.conf.d/99-vps-optimizer-dns.conf"
ZRAM_CONF="/etc/systemd/zram-generator.conf"
NET_SERVICE="/etc/systemd/system/vps-optimizer-net.service"
STATE_DIR="/var/lib/vps-optimizer"
ORIG_MTU_FILE="${STATE_DIR}/orig-mtu"
ZRAM_MARKER="${STATE_DIR}/zram-managed"
DISABLED_SVCS_FILE="${STATE_DIR}/disabled-services"

DO_ROLLBACK=0
ZRAM_MODE="auto"   # auto | on | off
DO_DNS=0
DO_DEBLOAT=0

usage() {
    cat << 'EOF'
Usage: bash optimize.sh [OPTIONS]

Options:
  --zram           Force-enable zram compressed swap regardless of RAM size
  --no-zram        Skip zram setup even on VPSs with <= 2 GB RAM
  --dns            Configure systemd-resolved with the fastest 2 DNS servers
                   (benchmarks 9.9.9.9, 1.1.1.1, 8.8.8.8)
  --debloat        Disable unused headless VPS services (multipathd, atop,
                   packagekit, and snapd only if no user snaps are installed)
  -r, --rollback   Revert all changes applied by this script
  -h, --help       Show this help message and exit
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        -r|--rollback)
            DO_ROLLBACK=1
            shift
            ;;
        --zram)
            ZRAM_MODE="on"
            shift
            ;;
        --no-zram)
            ZRAM_MODE="off"
            shift
            ;;
        --dns)
            DO_DNS=1
            shift
            ;;
        --debloat)
            DO_DEBLOAT=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "ERROR: Unknown option: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

# Check root
if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: This script must be run as root." >&2
    exit 1
fi

persist_iptables() {
    if command -v netfilter-persistent >/dev/null 2>&1; then
        netfilter-persistent save >/dev/null 2>&1 || true
    elif command -v iptables-save >/dev/null 2>&1 && [ -d /etc/iptables ]; then
        iptables-save > /etc/iptables/rules.v4 2>/dev/null || true
        if command -v ip6tables-save >/dev/null 2>&1; then
            ip6tables-save > /etc/iptables/rules.v6 2>/dev/null || true
        fi
    fi
}

clear_tcpmss_rules() {
    if command -v iptables >/dev/null 2>&1; then
        while iptables -t mangle -D POSTROUTING -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1360 2>/dev/null; do :; done
        while iptables -t mangle -D FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1360 2>/dev/null; do :; done
        while iptables -t mangle -D PREROUTING -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1360 2>/dev/null; do :; done
    fi

    if command -v ip6tables >/dev/null 2>&1; then
        while ip6tables -t mangle -D POSTROUTING -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1340 2>/dev/null; do :; done
        while ip6tables -t mangle -D FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1340 2>/dev/null; do :; done
        while ip6tables -t mangle -D PREROUTING -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1340 2>/dev/null; do :; done
    fi
}

install_pkg() {
    local pkg="$1"
    if command -v apt-get >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get update -y >/dev/null 2>&1 || true
        DEBIAN_FRONTEND=noninteractive apt-get install -y "$pkg"
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y "$pkg"
    elif command -v yum >/dev/null 2>&1; then
        yum install -y "$pkg"
    elif command -v pacman >/dev/null 2>&1; then
        pacman -Sy --noconfirm "$pkg"
    else
        return 1
    fi
}

record_disabled_service() {
    local svc="$1"
    mkdir -p "${STATE_DIR}"
    touch "${DISABLED_SVCS_FILE}"
    if ! grep -Fxq "$svc" "${DISABLED_SVCS_FILE}"; then
        echo "$svc" >> "${DISABLED_SVCS_FILE}"
    fi
}

# ------------------------------------------------------------------------------
# Rollback Routine
# ------------------------------------------------------------------------------
if [ "${DO_ROLLBACK}" -eq 1 ]; then
    echo "======================================================================"
    echo " Rolling Back VPS Optimizations"
    echo "======================================================================"

    # 1. Remove sysctl and module auto-load files
    if [ -f "${SYSCTL_CUSTOM}" ]; then
        rm -f "${SYSCTL_CUSTOM}"
        echo "  [OK] Removed ${SYSCTL_CUSTOM}"
    fi

    if [ -f "${MODULES_CONF}" ]; then
        rm -f "${MODULES_CONF}"
        echo "  [OK] Removed ${MODULES_CONF}"
    fi

    # 2. Remove journald cap drop-in
    if [ -f "${JOURNALD_CONF}" ]; then
        rm -f "${JOURNALD_CONF}"
        if command -v systemctl >/dev/null 2>&1; then
            systemctl restart systemd-journald 2>/dev/null || true
        fi
        echo "  [OK] Removed ${JOURNALD_CONF}"
    fi

    # 3. Remove DNS drop-in
    if [ -f "${RESOLVED_CONF}" ]; then
        rm -f "${RESOLVED_CONF}"
        if command -v systemctl >/dev/null 2>&1; then
            systemctl restart systemd-resolved 2>/dev/null || true
        fi
        echo "  [OK] Removed ${RESOLVED_CONF}"
    fi

    # 4. Remove live net/qdisc persistence unit and restore original MTU
    if [ -f "${NET_SERVICE}" ]; then
        if command -v systemctl >/dev/null 2>&1; then
            systemctl disable --now vps-optimizer-net.service 2>/dev/null || true
        fi
        rm -f "${NET_SERVICE}"
        if command -v systemctl >/dev/null 2>&1; then
            systemctl daemon-reload 2>/dev/null || true
        fi
        echo "  [OK] Removed ${NET_SERVICE}"
    fi

    if [ -f "${ORIG_MTU_FILE}" ]; then
        read -r saved_iface saved_mtu < "${ORIG_MTU_FILE}" || true
        if [ -n "${saved_iface:-}" ] && [ -n "${saved_mtu:-}" ] && [ -d "/sys/class/net/${saved_iface}" ]; then
            ip link set dev "${saved_iface}" mtu "${saved_mtu}" 2>/dev/null || true
            tc qdisc del dev "${saved_iface}" root 2>/dev/null || true
            echo "  [OK] Restored ${saved_iface} MTU to ${saved_mtu} and reset root qdisc"
        fi
    else
        default_iface=$(ip route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' || true)
        if [ -n "${default_iface}" ] && command -v tc >/dev/null 2>&1; then
            tc qdisc del dev "${default_iface}" root 2>/dev/null || true
        fi
    fi

    # 5. Revert managed zram config
    if [ -f "${ZRAM_MARKER}" ]; then
        if command -v systemctl >/dev/null 2>&1; then
            systemctl stop dev-zram0.swap 2>/dev/null || true
            systemctl stop systemd-zram-setup@zram0.service 2>/dev/null || true
        fi
        swapoff /dev/zram0 2>/dev/null || true
        rm -f "${ZRAM_CONF}"
        if command -v systemctl >/dev/null 2>&1; then
            systemctl daemon-reload 2>/dev/null || true
        fi
        echo "  [OK] Removed managed zram configuration (${ZRAM_CONF})"
    fi

    # 6. Re-enable services disabled by --debloat
    if [ -f "${DISABLED_SVCS_FILE}" ] && command -v systemctl >/dev/null 2>&1; then
        while IFS= read -r svc; do
            [ -n "$svc" ] || continue
            systemctl enable --now "$svc" 2>/dev/null || true
            echo "  [OK] Re-enabled ${svc}"
        done < "${DISABLED_SVCS_FILE}"
    fi

    # 7. Remove state directory
    if [ -d "${STATE_DIR}" ]; then
        rm -rf "${STATE_DIR}"
        echo "  [OK] Removed ${STATE_DIR}"
    fi

    # 8. Reload system default sysctl
    sysctl --system >/dev/null 2>&1 || true
    echo "  [OK] Reloaded system default sysctl parameters"

    # 9. Remove iptables TCPMSS clamping rules
    clear_tcpmss_rules
    persist_iptables
    echo "  [OK] Removed TCPMSS clamping rules"

    echo "======================================================================"
    echo " Rollback Complete. System settings restored to defaults."
    echo "======================================================================"
    exit 0
fi

echo "======================================================================"
echo " Applying Universal VPS Network, Latency & Resource Optimization"
echo "======================================================================"
mkdir -p "${STATE_DIR}"

# ------------------------------------------------------------------------------
# 1. Enable BBR & FQ Kernel Modules
# ------------------------------------------------------------------------------
echo "[1/6] Loading BBR and FQ kernel modules..."
modprobe tcp_bbr 2>/dev/null || true
modprobe sch_fq 2>/dev/null || true

mkdir -p /etc/modules-load.d
cat << 'EOF' > "${MODULES_CONF}"
tcp_bbr
sch_fq
EOF

BBR_AVAILABLE=0
if [ -r /proc/sys/net/ipv4/tcp_available_congestion_control ] && \
   grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control; then
    BBR_AVAILABLE=1
    echo "  [OK] BBR is available and modules set to load on boot"
else
    echo "  [WARN] TCP BBR is not available in this kernel; leaving default congestion control"
fi

# ------------------------------------------------------------------------------
# 2. Dynamic Memory Envelope (Decoupled UDP/TCP) & Port Auto-Discovery
# ------------------------------------------------------------------------------
echo "[2/6] Detecting VPS memory profile and active listening ports..."

TOTAL_RAM_KB=$(awk '/MemTotal/ {print $2}' /proc/meminfo)
if [ "${TOTAL_RAM_KB}" -lt 2097152 ]; then
    # Less than 2 GB RAM: cap TCP ceiling to protect RAM, keep UDP high for QUIC/WireGuard
    TCP_MAX_BUF=8388608    # 8 MB
    UDP_MAX_BUF=20971520   # 20 MB
    DEF_BUF=262144         # 256 KB
elif [ "${TOTAL_RAM_KB}" -lt 8388608 ]; then
    # 2 GB to 8 GB RAM
    TCP_MAX_BUF=16777216   # 16 MB
    UDP_MAX_BUF=26214400   # 25 MB
    DEF_BUF=262144         # 256 KB
else
    # 8 GB+ RAM
    TCP_MAX_BUF=33554432   # 32 MB
    UDP_MAX_BUF=33554432   # 32 MB
    DEF_BUF=524288         # 512 KB
fi

ENABLE_ZRAM=0
if [ "${ZRAM_MODE}" = "on" ]; then
    ENABLE_ZRAM=1
elif [ "${ZRAM_MODE}" = "auto" ] && [ "${TOTAL_RAM_KB}" -le 2097152 ]; then
    ENABLE_ZRAM=1
fi

if [ "${ENABLE_ZRAM}" -eq 1 ]; then
    SWAPPINESS=30
else
    SWAPPINESS=10
fi

echo "  [OK] RAM: $((TOTAL_RAM_KB / 1024)) MB | TCP max: $((TCP_MAX_BUF / 1024 / 1024)) MB | UDP max: $((UDP_MAX_BUF / 1024 / 1024)) MB | default: $((DEF_BUF / 1024)) KB"

# Reserve TCP LISTEN ports plus fixed UDP listeners (skipping ephemeral UDP spray)
ACTIVE_PORTS="22,80,443,2053,4433,8080,8443"
if command -v ss >/dev/null 2>&1; then
    TCP_PORTS=$(ss -tlpn 2>/dev/null | awk 'NR>1 {print $4}' | grep -oE '[0-9]+$' || true)
    UDP_PORTS=$(ss -ulpn 2>/dev/null | awk '
        NR>1 {
            n = split($4, a, ":")
            port = a[n]
            if (port !~ /^[0-9]+$/) next
            pid = "none"
            if (match($0, /pid=[0-9]+/)) {
                pid = substr($0, RSTART+4, RLENGTH-4)
            }
            ports[NR] = port
            pids[NR] = pid
            cnt[pid]++
            total = NR
        }
        END {
            for (i = 2; i <= total; i++) {
                if (ports[i] != "" && (ports[i] + 0 < 10240 || (pids[i] != "none" && cnt[pids[i]] <= 4))) {
                    print ports[i]
                }
            }
        }
    ' || true)
    DETECTED_PORTS=$(printf '%s\n%s\n%s\n' "${ACTIVE_PORTS}" "${TCP_PORTS}" "${UDP_PORTS}" | \
        tr ',' '\n' | grep -E '^[0-9]+$' | sort -nu | tr '\n' ',' | sed 's/,$//')
    if [ -n "${DETECTED_PORTS}" ]; then
        ACTIVE_PORTS="${DETECTED_PORTS}"
    fi
fi
echo "  [OK] Reserved listening ports: ${ACTIVE_PORTS}"

# ------------------------------------------------------------------------------
# 3. Write Kernel Sysctl Optimizations
# ------------------------------------------------------------------------------
echo "[3/6] Writing kernel sysctl optimizations (${SYSCTL_CUSTOM})..."
mkdir -p /etc/sysctl.d

{
    cat << 'EOF'
# ==============================================================================
# Universal VPS Network, Latency & Memory Optimization Configuration
# ==============================================================================

# Fair Queueing
net.core.default_qdisc = fq
EOF

    if [ "${BBR_AVAILABLE}" -eq 1 ]; then
        echo "net.ipv4.tcp_congestion_control = bbr"
    fi

    cat << EOF

# TCP Fast Open: enable for incoming (1) and outgoing (2) = 3
net.ipv4.tcp_fastopen = 3

# Keep CWND warm across idle periods for proxy and multiplexed streams
net.ipv4.tcp_slow_start_after_idle = 0

# Limit unsent socket buffer to reduce bufferbloat on multiplexed HTTP/2 & XHTTP
net.ipv4.tcp_notsent_lowat = 16384

# Core/UDP buffers (decoupled from TCP ceiling to avoid QUIC/WireGuard drops)
net.core.rmem_max = ${UDP_MAX_BUF}
net.core.wmem_max = ${UDP_MAX_BUF}
net.core.rmem_default = ${DEF_BUF}
net.core.wmem_default = ${DEF_BUF}
net.core.optmem_max = 2097152

# TCP auto-tuning buffers (capped by RAM tier)
net.ipv4.tcp_rmem = 4096 87380 ${TCP_MAX_BUF}
net.ipv4.tcp_wmem = 4096 65536 ${TCP_MAX_BUF}

# UDP minimum buffers
net.ipv4.udp_rmem_min = 16384
net.ipv4.udp_wmem_min = 16384

# Socket backlog queues and file descriptor limits
net.core.netdev_max_backlog = 16384
net.core.somaxconn = 8192
net.ipv4.tcp_max_syn_backlog = 8192
net.ipv4.tcp_max_tw_buckets = 1440000
fs.file-max = 2097152
fs.nr_open = 2097152

# Connection state and timeout management
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_keepalive_time = 300
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 5

# Path MTU discovery (aligned with 1360-byte TCP MSS clamp)
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_base_mss = 1360

# Ephemeral port range and inbound port reservation
net.ipv4.ip_local_port_range = 10240 65535
net.ipv4.ip_local_reserved_ports = ${ACTIVE_PORTS}

# Virtual memory tuning
vm.swappiness = ${SWAPPINESS}
vm.vfs_cache_pressure = 50
EOF
} > "${SYSCTL_CUSTOM}"

sysctl --system >/dev/null 2>&1 || true
echo "  [OK] Sysctl parameters applied"

# ------------------------------------------------------------------------------
# 4. Jumbo-Frame MTU Guard (> 1500 -> 1500) & Live FQ Qdisc
# ------------------------------------------------------------------------------
echo "[4/6] Configuring interface MTU and live FQ pacing qdisc..."

DEFAULT_IFACE=$(ip route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' || true)
IP_BIN=$(command -v ip || echo "/sbin/ip")
TC_BIN=$(command -v tc || echo "/sbin/tc")
MTU_CLAMPED=0

if [ -n "${DEFAULT_IFACE}" ] && [ -r "/sys/class/net/${DEFAULT_IFACE}/mtu" ]; then
    CUR_MTU=$(cat "/sys/class/net/${DEFAULT_IFACE}/mtu")
    if [ "${CUR_MTU}" -gt 1500 ]; then
        if [ ! -f "${ORIG_MTU_FILE}" ]; then
            echo "${DEFAULT_IFACE} ${CUR_MTU}" > "${ORIG_MTU_FILE}"
        fi
        if "${IP_BIN}" link set dev "${DEFAULT_IFACE}" mtu 1500 2>/dev/null; then
            MTU_CLAMPED=1
            echo "  [OK] Clamped ${DEFAULT_IFACE} MTU from ${CUR_MTU} to 1500"
        else
            echo "  [WARN] Failed to clamp ${DEFAULT_IFACE} MTU (current: ${CUR_MTU})"
        fi
    elif [ -f "${ORIG_MTU_FILE}" ]; then
        MTU_CLAMPED=1
        echo "  [OK] ${DEFAULT_IFACE} MTU already clamped to ${CUR_MTU}"
    else
        echo "  [OK] ${DEFAULT_IFACE} MTU is ${CUR_MTU} (no jumbo-frame clamp needed)"
    fi

    if command -v tc >/dev/null 2>&1; then
        if "${TC_BIN}" qdisc replace dev "${DEFAULT_IFACE}" root fq 2>/dev/null; then
            echo "  [OK] Applied live fq qdisc on ${DEFAULT_IFACE}"
        else
            echo "  [WARN] Could not apply live fq qdisc on ${DEFAULT_IFACE}"
        fi
    fi

    if command -v systemctl >/dev/null 2>&1; then
        if [ "${MTU_CLAMPED}" -eq 1 ]; then
            EXEC_CMD="${IP_BIN} link set dev ${DEFAULT_IFACE} mtu 1500; ${TC_BIN} qdisc replace dev ${DEFAULT_IFACE} root fq"
        else
            EXEC_CMD="${TC_BIN} qdisc replace dev ${DEFAULT_IFACE} root fq"
        fi
        cat << EOF > "${NET_SERVICE}"
[Unit]
Description=VPS Optimizer interface MTU and FQ qdisc
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c '${EXEC_CMD}'

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload 2>/dev/null || true
        systemctl enable vps-optimizer-net.service >/dev/null 2>&1 || true
        echo "  [OK] Enabled persistence unit (${NET_SERVICE})"
    fi
else
    echo "  [WARN] Could not detect default-route interface; skipping live MTU/qdisc setup"
fi

# ------------------------------------------------------------------------------
# 5. Anti-Fragmentation TCP MSS Clamping via Netfilter
# ------------------------------------------------------------------------------
echo "[5/6] Configuring netfilter MSS clamping for mobile / PPPoE transit..."

clear_tcpmss_rules

if command -v iptables >/dev/null 2>&1; then
    if iptables -t mangle -A POSTROUTING -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1360 2>/dev/null && \
       iptables -t mangle -A FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1360 2>/dev/null; then
        echo "  [OK] IPv4 MSS clamped to 1360 bytes"
    else
        echo "  [WARN] Could not add IPv4 TCPMSS rules (kernel module may be unavailable)"
    fi
fi

if command -v ip6tables >/dev/null 2>&1; then
    if ip6tables -t mangle -A POSTROUTING -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1340 2>/dev/null && \
       ip6tables -t mangle -A FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1340 2>/dev/null; then
        echo "  [OK] IPv6 MSS clamped to 1340 bytes"
    else
        echo "  [WARN] Could not add IPv6 TCPMSS rules (kernel module may be unavailable)"
    fi
fi

persist_iptables

# ------------------------------------------------------------------------------
# 6. RAM/CPU Hygiene (Journald Cap, ZRAM, Optional --dns & --debloat)
# ------------------------------------------------------------------------------
echo "[6/6] Applying RAM/CPU hygiene..."

# 6a. Always-on systemd-journald cap
if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files systemd-journald.service >/dev/null 2>&1; then
    mkdir -p /etc/systemd/journald.conf.d
    cat << 'EOF' > "${JOURNALD_CONF}"
[Journal]
SystemMaxUse=100M
RuntimeMaxUse=32M
EOF
    systemctl restart systemd-journald 2>/dev/null || true
    if command -v journalctl >/dev/null 2>&1; then
        journalctl --vacuum-size=100M >/dev/null 2>&1 || true
    fi
    echo "  [OK] Capped systemd-journald (100M disk, 32M runtime)"
fi

# 6b. ZRAM compressed swap (auto on <= 2 GB RAM, or controlled via --zram / --no-zram)
if [ "${ENABLE_ZRAM}" -eq 1 ]; then
    if swapon --show 2>/dev/null | grep -q zram; then
        echo "  [OK] zram swap already active, skipping"
    elif command -v systemctl >/dev/null 2>&1; then
        # Install extra modules first on Debian/Ubuntu so depmod completes before zram-generator postinst
        if ! modinfo zram >/dev/null 2>&1 && command -v apt-get >/dev/null 2>&1; then
            echo "  [INFO] Installing linux-modules-extra-$(uname -r) for zram module..."
            install_pkg "linux-modules-extra-$(uname -r)" >/dev/null 2>&1 || true
        fi

        if [ ! -x /lib/systemd/system-generators/systemd-zram-generator ] && \
           [ ! -x /usr/lib/systemd/system-generators/systemd-zram-generator ]; then
            echo "  [INFO] Installing systemd-zram-generator..."
            install_pkg systemd-zram-generator >/dev/null 2>&1 || true
            if command -v dpkg >/dev/null 2>&1; then
                DEBIAN_FRONTEND=noninteractive dpkg --configure -a >/dev/null 2>&1 || true
            fi
        fi

        modprobe zram 2>/dev/null || true
        if [ -d /sys/module/zram ] && { \
            [ -x /lib/systemd/system-generators/systemd-zram-generator ] || \
            [ -x /usr/lib/systemd/system-generators/systemd-zram-generator ]; \
        }; then
            {
                echo "[zram0]"
                echo "zram-size = ram / 2"
                if [ -r /sys/block/zram0/comp_algorithm ] && grep -qw lzo-rle /sys/block/zram0/comp_algorithm; then
                    echo "compression-algorithm = lzo-rle"
                fi
                echo "swap-priority = 100"
            } > "${ZRAM_CONF}"
            touch "${ZRAM_MARKER}"
            systemctl daemon-reload 2>/dev/null || true
            systemctl start systemd-zram-setup@zram0.service 2>/dev/null || true
            systemctl start dev-zram0.swap 2>/dev/null || true
            if swapon --show 2>/dev/null | grep -q zram; then
                echo "  [OK] Enabled zram compressed swap (ram / 2, priority 100)"
            else
                echo "  [WARN] Configured ${ZRAM_CONF}; reboot may be required to activate /dev/zram0"
            fi
        else
            echo "  [WARN] zram module or systemd-zram-generator unavailable; skipping zram"
        fi
    else
        echo "  [WARN] systemd not detected; skipping zram setup"
    fi
else
    echo "  [INFO] zram skipped (RAM > 2 GB or --no-zram passed)"
fi

# 6c. Optional --dns (fast DNS drop-in for systemd-resolved)
if [ "${DO_DNS}" -eq 1 ]; then
    if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet systemd-resolved 2>/dev/null; then
        FAST1="9.9.9.9"
        FAST2="1.1.1.1"
        if command -v dig >/dev/null 2>&1; then
            DNS_RESULTS=""
            for ns in 9.9.9.9 1.1.1.1 8.8.8.8; do
                qt=$(dig @"${ns}" google.com +tries=1 +time=2 +noall +stats 2>/dev/null | awk '/Query time:/{print $4}')
                if [ -n "${qt}" ]; then
                    DNS_RESULTS="${DNS_RESULTS}${qt} ${ns}"$'\n'
                fi
            done
            SORTED=$(printf '%s' "${DNS_RESULTS}" | sed '/^$/d' | sort -n | awk '{print $2}')
            PICK1=$(printf '%s\n' "${SORTED}" | sed -n '1p')
            PICK2=$(printf '%s\n' "${SORTED}" | sed -n '2p')
            if [ -n "${PICK1}" ] && [ -n "${PICK2}" ]; then
                FAST1="${PICK1}"
                FAST2="${PICK2}"
            fi
        fi
        mkdir -p /etc/systemd/resolved.conf.d
        cat << EOF > "${RESOLVED_CONF}"
[Resolve]
DNS=${FAST1} ${FAST2}
FallbackDNS=1.0.0.1 149.112.112.112
EOF
        systemctl restart systemd-resolved 2>/dev/null || true
        echo "  [OK] Configured systemd-resolved DNS: ${FAST1}, ${FAST2}"
    else
        echo "  [WARN] systemd-resolved is not active; skipping --dns"
    fi
fi

# 6d. Optional --debloat (disable unused headless VPS services)
if [ "${DO_DEBLOAT}" -eq 1 ]; then
    if command -v systemctl >/dev/null 2>&1; then
        for svc in multipathd.service multipathd.socket atop.service atopacct.service packagekit.service; do
            if systemctl is-active --quiet "${svc}" 2>/dev/null || systemctl is-enabled --quiet "${svc}" 2>/dev/null; then
                record_disabled_service "${svc}"
                systemctl disable --now "${svc}" >/dev/null 2>&1 || true
                echo "  [OK] Disabled ${svc}"
            fi
        done

        if systemctl is-active --quiet snapd.service 2>/dev/null || systemctl is-enabled --quiet snapd.service 2>/dev/null; then
            USER_SNAPS=""
            if command -v snap >/dev/null 2>&1; then
                USER_SNAPS=$(snap list 2>/dev/null | awk 'NR>1 {print $1}' | grep -vE '^(bare|core[0-9]*|snapd)$' || true)
            fi
            if [ -z "${USER_SNAPS}" ]; then
                for svc in snapd.service snapd.socket; do
                    if systemctl is-active --quiet "${svc}" 2>/dev/null || systemctl is-enabled --quiet "${svc}" 2>/dev/null; then
                        record_disabled_service "${svc}"
                        systemctl disable --now "${svc}" >/dev/null 2>&1 || true
                        echo "  [OK] Disabled ${svc} (no user snaps installed)"
                    fi
                done
            else
                echo "  [INFO] Leaving snapd running (user snaps detected: $(printf '%s' "${USER_SNAPS}" | tr '\n' ' '))"
            fi
        fi
    else
        echo "  [WARN] systemd not detected; skipping --debloat"
    fi
fi

# ------------------------------------------------------------------------------
# Verification Summary
# ------------------------------------------------------------------------------
echo "======================================================================"
echo " Verification:"
echo "   TCP Congestion Control: $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo 'N/A')"
echo "   Default Queue Disc:     $(sysctl -n net.core.default_qdisc 2>/dev/null || echo 'N/A')"
if [ -n "${DEFAULT_IFACE}" ]; then
    echo "   Interface (${DEFAULT_IFACE}) MTU:   $(cat "/sys/class/net/${DEFAULT_IFACE}/mtu" 2>/dev/null || echo 'N/A')"
    echo "   Live Qdisc (${DEFAULT_IFACE}):     $(tc qdisc show dev "${DEFAULT_IFACE}" 2>/dev/null | head -n 1 || echo 'N/A')"
fi
echo "   TCP / UDP Max Buffer:   $(sysctl -n net.ipv4.tcp_rmem 2>/dev/null | awk '{print $3}') / $(sysctl -n net.core.rmem_max 2>/dev/null) bytes"
echo "   TCP base_mss / lowat:   $(sysctl -n net.ipv4.tcp_base_mss 2>/dev/null || echo 'N/A') / $(sysctl -n net.ipv4.tcp_notsent_lowat 2>/dev/null || echo 'N/A') bytes"
echo "   Swappiness / VFS Press: $(sysctl -n vm.swappiness 2>/dev/null || echo 'N/A') / $(sysctl -n vm.vfs_cache_pressure 2>/dev/null || echo 'N/A')"
ZRAM_INFO=$(swapon --show 2>/dev/null | awk '/zram/{print $1 " (" $3 ", prio " $5 ")"}' || true)
echo "   ZRAM Swap:              ${ZRAM_INFO:-not active}"
if [ -f "${JOURNALD_CONF}" ]; then
    echo "   Journald Cap:           100M disk / 32M runtime"
fi
if [ "${DO_DNS}" -eq 1 ] && [ -f "${RESOLVED_CONF}" ]; then
    echo "   DNS Override:           $(awk -F= '/^DNS=/{print $2}' "${RESOLVED_CONF}")"
fi
echo "======================================================================"
echo " Optimization Applied Successfully!"
echo " (To revert at any time, run: bash optimize.sh --rollback)"
echo "======================================================================"
