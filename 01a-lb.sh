#!/bin/bash
# ============================================================
# 01a-高可用负载均衡 (3 台 master 上执行)
#   - haproxy: 监听 VIP:6443, 轮询转发到 3 台 master 的 apiserver
#   - keepalived: VRRP 提供 VIP, 主 master 故障自动漂移 (单播模式)
# 依赖: 00 已执行 (主机名/hosts/内核参数)
# ============================================================
if [ "$(id -u)" != "0" ]; then exec sudo bash "$0" "$@"; fi
set -euo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -f /tmp/vars.sh ]; then source /tmp/vars.sh; else source "$SRC_DIR/vars.sh"; fi

# ---------- 0. 本机 IP / 角色 ----------
MY_IP="${1:-}"
if [ -z "$MY_IP" ]; then
  # 注意排除 VIP (keepalived 绑到本机后会被误判为本机 IP)
  MY_IP=$(ip -4 addr show | grep -oP '10\.10\.250\.\d+' | grep -v "^${VIP}$" | sort -u | head -1 || true)
fi

# 检查 VIP: 本机 keepalived 已持有(重跑场景) / 外部占用 / 空闲
if ip -4 addr show | grep -q "${VIP}/"; then
  log "VIP ${VIP} 已由本机 keepalived 持有 (重跑场景, 正常)"
elif ping -c 1 -W 1 "$VIP" >/dev/null 2>&1; then
  warn "VIP $VIP 能 ping 通但不是本机持有! 可能被其他机器占用, 请确认后再继续 (或用 ctrl-C 中止)"
  sleep 3
else
  log "VIP $VIP 无回应, 可安全使用"
fi
case "$MY_IP" in
  "${MASTER_IPS[0]}") STATE=MASTER; PRIO=200 ;;
  "${MASTER_IPS[1]}") STATE=BACKUP; PRIO=150 ;;
  *)                 STATE=BACKUP; PRIO=140 ;;
esac
# 其余 master 的 IP (单播 peer)
PEERS="    unicast_peer {"
for ip in "${MASTER_IPS[@]}"; do
  [ "$ip" = "$MY_IP" ] && continue
  PEERS="$PEERS"$'\n'"        $ip"
done
PEERS="$PEERS"$'\n'"    }"

# 主网卡
IFACE=$(ip -4 route show default | awk '{print $5; exit}')
[ -z "$IFACE" ] && IFACE=$(ip -o -4 addr show | awk '/10\.10\.250\./{print $2; exit}' | cut -d: -f1)
[ -z "$IFACE" ] && { echo "错误: 无法识别主网卡"; exit 1; }
log "本机=$MY_IP 角色=$STATE 优先级=$PRIO 网卡=$IFACE"

# ---------- 1. 安装 keepalived + haproxy ----------
apt-get update -qq >/dev/null 2>&1 || true
apt-get install -y -qq keepalived haproxy

# 允许绑定非本地 IP (haproxy 需在 VIP 尚未漂移时也能 bind)
echo "net.ipv4.ip_nonlocal_bind=1" > /etc/sysctl.d/99-haproxy.conf
sysctl -w net.ipv4.ip_nonlocal_bind=1 >/dev/null

# ufw 放行 VRRP(单播 112/udp) 和 6443
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
  ufw allow 112/udp >/dev/null 2>&1 || true
  ufw allow 6443/tcp >/dev/null 2>&1 || true
  ufw reload >/dev/null 2>&1 || true
fi

# ---------- 2. haproxy (备用入口: 本机 16443; VIP:6443 由 apiserver 直接监听, 避免同机端口冲突) ----------
cat > /etc/haproxy/haproxy.cfg <<EOF
global
    log /dev/log local0
    maxconn 4096

defaults
    mode tcp
    log global
    option tcplog
    option dontlognull
    timeout connect 5s
    timeout client 50s
    timeout server 50s

frontend k8s-apiserver
    bind 0.0.0.0:16443
    default_backend k8s-masters

backend k8s-masters
    balance roundrobin
EOF
for ip in "${MASTER_IPS[@]}"; do
  echo "    server $(hostname_for "$ip") ${ip}:${VIP_PORT} check inter 2s fall 3 rise 2" >> /etc/haproxy/haproxy.cfg
done

# ---------- 3. keepalived ----------
cat > /etc/keepalived/keepalived.conf <<EOF
global_defs {
    router_id LVS_K8S_${MY_IP##*.}
}

vrrp_script chk_apiserver {
    script "/bin/bash -c 'echo >/dev/tcp/${MY_IP}/${VIP_PORT}'"
    interval 2
    weight -20
    rise 2
    fall 2
}

vrrp_instance VI_K8S {
    state $STATE
    interface $IFACE
    virtual_router_id 51
    priority $PRIO
    advert_int 1
    authentication {
        auth_type PASS
        auth_pass k8s_ha51
    }
    unicast_src_ip $MY_IP
$(printf '%s' "$PEERS")
    virtual_ipaddress {
        ${VIP}/24 dev $IFACE
    }
    track_script {
        chk_apiserver
    }
}
EOF

systemctl daemon-reload
systemctl enable --now keepalived haproxy >/dev/null 2>&1 || true
systemctl restart keepalived haproxy
sleep 3

log "========== 本机负载均衡状态 =========="
ip -4 addr show "$IFACE" | grep -A1 "${VIP}" >/dev/null && log "VIP ${VIP} 已在本机" || warn "VIP ${VIP} 不在本机 (属正常, 当前由其他 master 持有)"
systemctl is-active keepalived haproxy
