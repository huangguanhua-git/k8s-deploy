#!/bin/bash
# ============================================================
# 新增监控机器脚本: 在目标服务器部署 node_exporter + 接入 Prometheus + 导入仪表盘
# 用法 (在工具机 79 上执行):
#   ./monitor-node.sh <目标IP> [SSH用户] [SSH密码] [目标SSH端口]
#   例: ./monitor-node.sh 10.10.250.232 root '密码' 22
# 前提: 79 可 SSH 到目标机; k8s 集群监控已部署 (kube-prometheus-stack)
# 监控指标: CPU/内存/负载/磁盘容量/磁盘IO/网卡流量/网络连接等 (node_exporter 全量)
# ============================================================
set -uo pipefail
cd "$(dirname "$0")"
source ./vars.sh

TARGET="${1:?用法: $0 <目标IP> [SSH用户] [SSH密码] [目标SSH端口]}"
TGT_USER="${2:-root}"
TGT_PASS="${3:-}"
TGT_PORT="${4:-22}"          # 目标机 SSH 端口 (不要覆盖 vars.sh 的 SSH_PORT=集群用)

[ "$TARGET" = "${VIP}" ] && { echo "错误: 目标 IP 不能是集群 VIP"; exit 1; }
M="${MASTER_IPS[0]}"
INV=hosts.txt
A() { ansible "$M" -i "$INV" -e "ansible_port=$SSH_PORT" "${@:2}"; }
# base64 方式在 master 上执行远程命令 (避免引号解析问题)
master_run() { # $1=命令字符串
  local B64
  B64=$(printf '%s' "$1" | base64 -w0)
  A "$M" -m shell -a "echo $B64 | base64 -d | bash"
}

echo "========== 目标: $TARGET (user=$TGT_USER port=$TGT_PORT) =========="

# ---------- 0. SSH 通道 ----------
if [ -n "$TGT_PASS" ]; then
  command -v sshpass >/dev/null || { echo "79 上缺少 sshpass, 请先安装"; exit 1; }
  SSH="sshpass -p $TGT_PASS ssh -p $TGT_PORT -o StrictHostKeyChecking=no"
  SCP="sshpass -p $TGT_PASS scp -P $TGT_PORT -o StrictHostKeyChecking=no"
else
  SSH="ssh -p $TGT_PORT -o StrictHostKeyChecking=no"
  SCP="scp -P $TGT_PORT -o StrictHostKeyChecking=no"
fi
$SSH ${TGT_USER}@${TARGET} "true" 2>/dev/null || { echo "错误: 无法 SSH 到 $TARGET (检查用户/密码/端口)"; exit 1; }
echo "SSH OK"

# ---------- 0.5 判断提权方式 (root 直接用, 其他用户需免密 sudo) ----------
SUDO=""
if [ "$TGT_USER" != "root" ]; then
  if $SSH ${TGT_USER}@${TARGET} "sudo -n true" 2>/dev/null; then
    SUDO="sudo"
    echo "提权: sudo (免密)"
  else
    echo "错误: 用户 $TGT_USER 非 root 且 sudo 需要密码, 请用 root 或配免密 sudo"; exit 1
  fi
fi

# ---------- 1. 部署 node_exporter ----------
echo "[1/4] 拷贝并安装 node_exporter ..."
$SCP manifests/node_exporter.tar.gz ${TGT_USER}@${TARGET}:/tmp/ >/dev/null 2>&1 || { echo "拷贝失败"; exit 1; }
$SSH ${TGT_USER}@${TARGET} "${SUDO} bash -s" <<'EOF'
set -e
cd /tmp && tar -xzf node_exporter.tar.gz
install -m 755 node_exporter-*/node_exporter /usr/local/bin/node_exporter
rm -rf /tmp/node_exporter-* /tmp/node_exporter.tar.gz
cat > /etc/systemd/system/node_exporter.service <<'UNIT'
[Unit]
Description=Prometheus Node Exporter
After=network.target

[Service]
Type=simple
User=root
ExecStart=/usr/local/bin/node_exporter --web.listen-address=:9100
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable --now node_exporter
sleep 2
systemctl is-active node_exporter
curl -s -m 5 http://127.0.0.1:9100/metrics | grep -q node_exporter_build_info && echo "node_exporter INSTALL_OK" || echo "node_exporter INSTALL_FAIL"
EOF

# ufw 放行 9100 (若启用)
$SSH ${TGT_USER}@${TARGET} "command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q active && ${SUDO} ufw allow 9100/tcp >/dev/null 2>&1; true" 2>/dev/null

# ---------- 2. 验证集群侧可达 ----------
echo "[2/4] 验证 Prometheus 侧能访问 ${TARGET}:9100 ..."
master_run "curl -s -m 5 http://${TARGET}:9100/metrics | grep -q node_exporter_build_info && echo TARGET_9100_OK || echo TARGET_9100_FAIL" 2>&1 | tail -2

# ---------- 3. 接入 Prometheus ----------
echo "[3/4] 接入 Prometheus scrape 配置 ..."
cat > /tmp/scrape-${TARGET}.yaml <<EOF
- job_name: node-${TARGET}
  static_configs:
    - targets: ["${TARGET}:9100"]
      labels:
        host: "${TARGET}"
EOF
A "$M" -m copy -a "src=/tmp/scrape-${TARGET}.yaml dest=/tmp/scrape-${TARGET}.yaml mode=0644" >/dev/null
# 合并已有配置 (避免覆盖之前添加的机器), 已存在则跳过
master_run "
export KUBECONFIG=/etc/kubernetes/admin.conf
kubectl -n monitoring get secret additional-scrape-configs -o jsonpath='{.data.prometheus-additional\.yaml}' 2>/dev/null | base64 -d > /tmp/scrape-merged.yaml 2>/dev/null || true
if ! grep -q '${TARGET}:9100' /tmp/scrape-merged.yaml 2>/dev/null; then
  cat /tmp/scrape-${TARGET}.yaml >> /tmp/scrape-merged.yaml
  echo MERGED_ADDED
else
  echo MERGED_EXISTS
fi
kubectl -n monitoring create secret generic additional-scrape-configs --from-file=prometheus-additional.yaml=/tmp/scrape-merged.yaml --dry-run=client -o yaml | kubectl apply -f -
kubectl -n monitoring patch prometheus monitoring-kube-prometheus-prometheus --type merge -p '{\"spec\":{\"additionalScrapeConfigs\":{\"name\":\"additional-scrape-configs\",\"key\":\"prometheus-additional.yaml\"}}}'
echo SCRAPE_CONFIG_DONE" 2>&1 | tail -5

# ---------- 4. Grafana 仪表盘 ----------
echo "[4/4] 导入 Grafana Node Exporter Full 仪表盘 ..."
A "$M" -m copy -a "src=manifests/node-exporter-dashboard.yaml dest=/tmp/node-exporter-dashboard.yaml mode=0644" >/dev/null
master_run "
export KUBECONFIG=/etc/kubernetes/admin.conf
kubectl apply --server-side -f /tmp/node-exporter-dashboard.yaml 2>&1 | tail -1
echo DASHBOARD_DONE" 2>&1 | tail -2

echo
echo "========== 完成! 验证方式 =========="
echo "1) Prometheus 查询 (经隧道): http://127.0.0.1:30301/api/v1/query?query=node_load1%7Bhost%3D%22${TARGET}%22%7D"
echo "2) Grafana 登录后 Dashboards 选: Node Exporter Full (网卡流量/磁盘IO/负载/CPU/内存全都有)"
echo "3) 指标采样说明: node_load1/5/15=负载, node_network_receive_bytes_total=网卡流量,"
echo "   node_disk_read_bytes_total / node_disk_written_bytes_total=磁盘IO"
echo "注: Prometheus 约 30-60 秒后开始采集, 首次查询为空属正常"
