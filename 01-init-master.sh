#!/bin/bash
# ============================================================
# 01-初始化第一台 master (10.10.250.151 上执行)
#   - kubeadm init, 使用 VIP 作为 control-plane-endpoint (HA 入口)
#   - 配置 kubectl (root + ubuntu)
#   - 安装 flannel CNI
#   - 移除 control-plane 污点 (GPU 节点可调度)
# 依赖: 01a (keepalived/haproxy) 已就绪, VIP 可访问
# ============================================================
if [ "$(id -u)" != "0" ]; then exec sudo bash "$0" "$@"; fi
set -euo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -f /tmp/vars.sh ]; then source /tmp/vars.sh; else source "$SRC_DIR/vars.sh"; fi
export KUBECONFIG=/etc/kubernetes/admin.conf

# ---------- 1. 校验 VIP 可访问 ----------
if ! timeout 3 bash -c "echo >/dev/tcp/${VIP}/${VIP_PORT}" 2>/dev/null; then
  warn "警告: VIP ${VIP}:${VIP_PORT} 暂时不通, 请确认 01a 阶段已执行且 keepalived 正常"
fi

# ---------- 2. kubeadm init ----------
if ! kubectl get nodes >/dev/null 2>&1; then
  K8S_VER=$(kubeadm version -o short)
  log "kubeadm init v$K8S_VER, 入口 ${VIP}:${VIP_PORT} ..."
  kubeadm init \
    --control-plane-endpoint="${VIP}:${VIP_PORT}" \
    --pod-network-cidr="$POD_CIDR" \
    --image-repository="$IMAGE_REPO" \
    --kubernetes-version="$K8S_VER" \
    --cri-socket=unix:///run/containerd/containerd.sock \
    --upload-certs \
    --ignore-preflight-errors=Swap,FileExisting-crictl,CRI
  log "kubeadm init 完成"
else
  log "检测到集群已初始化, 跳过 init"
fi

# ---------- 3. kubectl 配置 ----------
mkdir -p /root/.kube
cp -f /etc/kubernetes/admin.conf /root/.kube/config
chmod 600 /root/.kube/config
if id ubuntu >/dev/null 2>&1; then
  mkdir -p /home/ubuntu/.kube
  cp -f /etc/kubernetes/admin.conf /home/ubuntu/.kube/config
  chown -R ubuntu:ubuntu /home/ubuntu/.kube
fi

# ---------- 4. CNI: flannel ----------
if ! kubectl get daemonset -n kube-flannel kube-flannel-ds >/dev/null 2>&1; then
  log "安装 flannel CNI ..."
  FLANNEL_YML=/tmp/kube-flannel.yml
  download_file "$FLANNEL_YML" \
    "https://raw.githubusercontent.com/flannel-io/flannel/v0.25.0/Documentation/kube-flannel.yml" \
    "https://cdn.jsdelivr.net/gh/flannel-io/flannel@v0.25.0/Documentation/kube-flannel.yml"
  kubectl apply -f "$FLANNEL_YML"
fi

# ---------- 5. 移除 control-plane 污点 ----------
kubectl taint nodes --all node-role.kubernetes.io/control-plane- 2>/dev/null || true

# ---------- 6. 等待本机 Ready ----------
kubectl wait --for=condition=Ready node/"$(hostname)" --timeout=240s 2>/dev/null || true
kubectl get nodes -o wide
log "第一台 master 初始化完成"
