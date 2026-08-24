#!/bin/bash
# ============================================================
# 02-worker 加入集群 (152/153/154/155 上执行)
# 用法: bash 02-join-workers.sh "<kubeadm join 完整命令>"
#   或由 deploy.sh 自动获取 join 命令后调用 (命令写入 /tmp/join_cmd)
# ============================================================
if [ "$(id -u)" != "0" ]; then exec sudo bash "$0" "$@"; fi
set -euo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -f /tmp/vars.sh ]; then source /tmp/vars.sh; else source "$SRC_DIR/vars.sh"; fi

# 已加入则跳过
if [ -f /etc/kubernetes/kubelet.conf ]; then
  log "该节点已加入集群, 跳过"
  exit 0
fi

if [ $# -ge 1 ]; then
  JOIN_CMD="$*"
elif [ -f /tmp/join_cmd ]; then
  JOIN_CMD=$(cat /tmp/join_cmd)
else
  echo "错误: 请提供 join 命令, 例如:"
  echo "  bash 02-join-workers.sh \"kubeadm join 10.10.250.151:6443 --token xxx --discovery-token-ca-cert-hash sha256:xxx\""
  exit 1
fi

log "执行: $JOIN_CMD"
bash -c "$JOIN_CMD"
log "join 完成"
