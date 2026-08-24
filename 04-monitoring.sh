#!/bin/bash
# ============================================================
# 04-部署监控 (master 10.10.250.151 上执行)
#   - 部署 local-path-provisioner (默认 StorageClass, 数据持久化)
#   - 安装 helm
#   - 给 GPU 节点打标签 gpu=true
#   - 部署 kube-prometheus-stack (Prometheus + Alertmanager + Grafana + node-exporter + kube-state-metrics)
#   - 部署 dcgm-exporter (GPU 指标) + ServiceMonitor
# 依赖: 集群已就绪, /tmp/values-monitoring.yaml 和 /tmp/dcgm-exporter.yaml 已上传
# ============================================================
if [ "$(id -u)" != "0" ]; then exec sudo bash "$0" "$@"; fi
set -euo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -f /tmp/vars.sh ]; then source /tmp/vars.sh; else source "$SRC_DIR/vars.sh"; fi
export KUBECONFIG=/etc/kubernetes/admin.conf

# ---------- 0. 前置检查 ----------
kubectl get nodes >/dev/null 2>&1 || { echo "错误: kubectl 不可用/集群未就绪, 请先执行 01/02"; exit 1; }

# ---------- 1. helm ----------
if ! command -v helm >/dev/null 2>&1; then
  log "安装 helm ..."
  HELM_VER="${HELM_VERSION:-v3.15.4}"
  download_file /tmp/helm.tgz \
    "https://get.helm.sh/helm-${HELM_VER}-linux-amd64.tar.gz" \
    "https://mirrors.huaweicloud.com/helm/${HELM_VER}/helm-${HELM_VER}-linux-amd64.tar.gz"
  tar -C /tmp -xzf /tmp/helm.tgz
  install -m 755 /tmp/linux-amd64/helm /usr/local/bin/helm
fi
helm version --short

# ---------- 2. GPU 节点标签 ----------
for ip in "${GPU_IPS[@]}"; do
  h=$(hostname_for "$ip")
  if kubectl get node "$h" >/dev/null 2>&1; then
    kubectl label node "$h" gpu=true --overwrite >/dev/null
    log "已打标签: $h gpu=true"
  fi
done

# ---------- 2.1 持久化: local-path-provisioner (默认 StorageClass) ----------
if ! kubectl get storageclass local-path >/dev/null 2>&1; then
  log "部署 local-path-provisioner (默认 StorageClass) ..."
  LP_YML=/tmp/local-path-provisioner.yaml
  if [ ! -f "$LP_YML" ] && [ -f "$SRC_DIR/manifests/local-path-provisioner.yaml" ]; then
    LP_YML="$SRC_DIR/manifests/local-path-provisioner.yaml"
  fi
  if [ ! -f "$LP_YML" ]; then
    download_file "$LP_YML" \
      "https://raw.githubusercontent.com/rancher/local-path-provisioner/v0.0.26/deploy/manifest.yaml" \
      "https://cdn.jsdelivr.net/gh/rancher/local-path-provisioner@v0.0.26/deploy/manifest.yaml"
  fi
  kubectl apply -f "$LP_YML"
  kubectl -n kube-system rollout status deploy/local-path-provisioner --timeout=180s || true
fi
kubectl get sc

# ---------- 3. kube-prometheus-stack ----------
if ! kubectl get ns monitoring >/dev/null 2>&1; then kubectl create ns monitoring; fi

helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1 || true
# 清理上次失败的 pending 安装 (helm 锁): 删除 release secret 强制解锁
kubectl -n monitoring delete secret -l owner=helm --ignore-not-found >/dev/null 2>&1 || true
kubectl -n monitoring delete secret sh.helm.release.v1.monitoring.v1 --ignore-not-found >/dev/null 2>&1 || true
helm uninstall monitoring -n monitoring --ignore-not-found --no-hooks >/dev/null 2>&1 || true
if [ -f /tmp/kube-prometheus-stack.tgz ]; then
  log "使用本地 chart 包安装 kube-prometheus-stack ..."
  helm upgrade --install monitoring /tmp/kube-prometheus-stack.tgz \
    -n monitoring --create-namespace -f /tmp/values-monitoring.yaml --wait --timeout 15m
elif helm repo update prometheus-community >/dev/null 2>&1; then
  log "安装 kube-prometheus-stack (helm 仓库源) ..."
  helm upgrade --install monitoring prometheus-community/kube-prometheus-stack \
    -n monitoring --create-namespace -f /tmp/values-monitoring.yaml --wait --timeout 15m
else
  warn "helm 仓库不可用, 尝试下载 chart 包"
  CHART=""
  for v in 66.3.0 65.8.0 62.7.0 61.9.0; do
    for pre in "" "https://ghfast.top/" "https://mirror.ghproxy.com/"; do
      u="${pre}https://github.com/prometheus-community/helm-charts/releases/download/kube-prometheus-stack-${v}/kube-prometheus-stack-${v}.tgz"
      if curl -fsSL --connect-timeout 15 -o /tmp/kps.tgz "$u" 2>/dev/null; then
        log "chart 下载成功: kube-prometheus-stack-${v}"
        CHART=/tmp/kps.tgz; break 2
      fi
    done
  done
  [ -n "$CHART" ] || { echo "错误: 无法获取 kube-prometheus-stack chart"; exit 1; }
  helm upgrade --install monitoring "$CHART" -n monitoring --create-namespace -f /tmp/values-monitoring.yaml --wait --timeout 15m
fi

# ---------- 4. 等待监控组件就绪 ----------
kubectl -n monitoring rollout status deploy/monitoring-grafana --timeout=300s || true
kubectl -n monitoring rollout status statefulset/prometheus-monitoring-prometheus --timeout=300s || true

# ---------- 5. dcgm-exporter (GPU 指标) ----------
log "部署 dcgm-exporter ..."
# 自动探测可用镜像 tag (需匹配宿主 DCGM 版本; 本环境 DCGM 4.4.2, 用 4.4.0-4.5.0 系列)
DCGM_TAG=""
for t in 4.4.0-4.5.0-ubuntu22.04 4.4.0-4.5.0-distroless 4.6.0-4.8.3-distroless latest; do
  if crictl pull --timeout 30s "${DCGM_EXPORTER_IMG}:$t" >/dev/null 2>&1; then
    DCGM_TAG="$t"; log "使用 dcgm-exporter 镜像: ${DCGM_EXPORTER_IMG}:$t"; break
  fi
done
if [ -z "$DCGM_TAG" ]; then
  warn "docker.io 拉取失败, 尝试 nvcr.io 原始源 ..."
  for t in 4.6.0-4.8.3-distroless latest; do
    if crictl pull --timeout 30s "nvcr.io/nvidia/dcgm-exporter:$t" >/dev/null 2>&1; then
      DCGM_TAG="$t"; DCGM_EXPORTER_IMG="nvcr.io/nvidia/dcgm-exporter"
      log "使用 nvcr.io 镜像: $t"; break
    fi
  done
fi
if [ -n "$DCGM_TAG" ]; then
  sed -i "s|image: .*dcgm-exporter:[^\"' ]*|image: ${DCGM_EXPORTER_IMG}:${DCGM_TAG}|" /tmp/dcgm-exporter.yaml
else
  warn "dcgm-exporter 镜像拉取失败, 请手动检查"
fi
kubectl apply -f /tmp/dcgm-exporter.yaml
kubectl -n monitoring rollout status ds/dcgm-exporter --timeout=180s || true

# ---------- 6. 汇总 ----------
echo
echo "================ 监控部署完成 ================"
kubectl -n monitoring get svc
echo
kubectl -n monitoring get pods -o wide | head -30
echo
echo "访问地址 (任意节点 IP 均可, 如 http://10.10.250.151:30300):"
echo "  Grafana      : http://10.10.250.151:30300   用户 admin / 密码 admin123 (见 values-monitoring.yaml)"
echo "  Prometheus   : http://10.10.250.151:30301"
echo "  Alertmanager : http://10.10.250.151:30302"
echo "GPU 仪表盘已自动导入 Grafana (NVIDIA DCGM Exporter Dashboard)"
echo "验证 GPU 指标: bash /tmp/05-status.sh"
