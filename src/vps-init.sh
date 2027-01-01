#!/bin/bash
set -e

# 1. Normalisasi MTU interface ke 1500 (mencegah MTU jumbo 65520 dari rootless runtime yang memicu packet drop)
for iface in $(ip -o link show | awk -F': ' '{split($2, iface, /[[:space:]@]/); print iface[1]}' | grep -E '^eth|^ens|^enp'); do
    ip link set "$iface" mtu 1500 2>/dev/null || true
done

# 2. Prioritaskan routing internet keluar lewat interface bridge (eth1; fallback antarmuka ethernet terakhir)
BRIDGE_IF="eth1"
ip link show "$BRIDGE_IF" >/dev/null 2>&1 || BRIDGE_IF=$(ip -o link show | awk -F': ' '{split($2, iface, /[[:space:]@]/); print iface[1]}' | grep -E '^(eth|ens|enp)' | tail -n1)
BRIDGE_GW=$(ip route show dev "$BRIDGE_IF" | awk '/default/ {print $3; exit}')
if [ -n "$BRIDGE_GW" ]; then
    ip route replace default via "$BRIDGE_GW" dev "$BRIDGE_IF" metric 50 2>/dev/null || true
fi

# 3. TCP MSS Clamping (mencegah koneksi unduhan stall/drop di Macvlan & Docker DinD)
iptables -t mangle -C FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || \
iptables -t mangle -A FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu

iptables -t mangle -C POSTROUTING -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || \
iptables -t mangle -A POSTROUTING -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu

# 4. Inisialisasi file skeleton jika bind mount ./data/home atau ./data/root di host kosong
if [ ! -f /home/ubuntu/.bashrc ]; then
    cp -rT /etc/skel /home/ubuntu
    chown -R ubuntu:ubuntu /home/ubuntu
fi

if [ ! -f /root/.bashrc ]; then
    cp -rT /etc/skel /root
    # Root default prompt: polos tanpa warna (standar VPS)
    sed -i 's/xterm-color|\*-256color) color_prompt=yes/#xterm-color|\*-256color) color_prompt=yes/' /root/.bashrc
fi

if [ -n "${SSH_AUTHORIZED_KEY:-}" ]; then
    if [[ "$SSH_AUTHORIZED_KEY" == *$'\n'* || "$SSH_AUTHORIZED_KEY" == *$'\r'* ]] ||
        ! ssh-keygen -l -f /dev/stdin <<< "$SSH_AUTHORIZED_KEY" >/dev/null; then
        echo "SSH_AUTHORIZED_KEY harus berisi satu SSH public key yang valid" >&2
        exit 1
    fi

    for user in ubuntu root; do
        runuser -u "$user" -- bash -ec '
            umask 077
            mkdir -p "$HOME/.ssh"
            chmod 700 "$HOME/.ssh"
            keys="$HOME/.ssh/authorized_keys"
            touch "$keys"
            chmod 600 "$keys"
            if ! grep -Fxq -- "$1" "$keys"; then
                printf "\n%s\n" "$1" >> "$keys"
            fi
        ' bash "$SSH_AUTHORIZED_KEY"
    done
    printf 'AuthenticationMethods publickey\nPasswordAuthentication no\nPermitRootLogin prohibit-password\n' > /etc/ssh/sshd_config.d/00-vps-key-only.conf
fi

