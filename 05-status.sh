#!/bin/bash
# ============================================================
# 05-状态总览 (master 上执行): 节点 / Pod / GPU 指标抽查
# ============================================================
if [ "$(id -u)" != "0" ]; then exec sudo bash "$0" "$@"; fi
export KUBECONFIG=/etc/kubernetes/admin.conf

echo "================ 节点 ================"
kubectl get nodes -o wide

echo
echo "================ kube-system ================"
kubectl get pods -n kube-system -o wide | head -25

echo
echo "================ monitoring ================"
kubectl get pods -n monitoring -o wide

echo
echo "================ GPU 指标抽查 (DCGM) ================"
PODS=$(kubectl get pods -n monitoring -l app=dcgm-exporter -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)
if [ -n "$PODS" ]; then
  for pod in $PODS; do
    ip=$(kubectl get pod -n monitoring "$pod" -o jsonpath='{.status.podIP}')
    echo "--- $pod ($ip) ---"
    curl -fsS --connect-timeout 5 "http://$ip:9400/metrics" 2>/dev/null \
      | grep -E '^DCGM_FI_DEV_(GPU_UTIL|GPU_TEMP|POWER_USAGE|FB_USED)' | head -6 \
      || echo "(抓取失败, 请查看 dcgm-exporter 日志)"
  done
else
  echo "未找到 dcgm-exporter pod"
fi
