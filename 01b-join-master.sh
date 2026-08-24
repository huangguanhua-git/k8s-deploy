#!/bin/bash
# ============================================================
# 01b-其余 master 加入控制面 (152/153 上执行)
# 用法: bash 01b-join-master.sh "<kubeadm join ... --control-plane ...>"
#   或由 deploy.sh 自动获取 certificate-key 后调用 (命令写入 /tmp/join_master_cmd)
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
elif [ -f /tmp/join_master_cmd ]; then
  JOIN_CMD=$(cat /tmp/join_master_cmd)
else
  echo "错误: 请提供 control-plane join 命令, 例如:"
  echo "  bash 01b-join-master.sh \"kubeadm join 10.10.250.200:6443 --control-plane --certificate-key xxx --token xxx --discovery-token-ca-cert-hash sha256:xxx\""
  exit 1
fi

log "执行: $JOIN_CMD"
bash -c "$JOIN_CMD"
log "控制面 join 完成 (etcd 加入集群需要一点时间)"

# 配置 kubectl (control-plane join 已生成 admin.conf, 但不会自动写 kubeconfig)
if [ -f /etc/kubernetes/admin.conf ]; then
  mkdir -p /root/.kube
  cp -f /etc/kubernetes/admin.conf /root/.kube/config
  chmod 600 /root/.kube/config
  if id ubuntu >/dev/null 2>&1; then
    mkdir -p /home/ubuntu/.kube
    cp -f /etc/kubernetes/admin.conf /home/ubuntu/.kube/config
    chown -R ubuntu:ubuntu /home/ubuntu/.kube
  fi
  log "kubectl 配置完成"
fi
