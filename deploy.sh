#!/bin/bash
# ============================================================
# 一键部署编排脚本 - 在工具机 10.10.249.79 上执行
#
# 架构: 3 台 master HA (keepalived+haproxy, VIP) + 2 台 worker
#   master: 10.10.250.151/152/153   worker: 10.10.250.154/155
#   VIP:    10.10.250.150 (见 vars.sh, 部署前确认未占用)
#
# 用法:
#   ./deploy.sh            # 等价于 all
#   ./deploy.sh all        # prepare -> lb -> init -> join-master -> join -> gpu -> monitor -> status
#   ./deploy.sh prepare|lb|init|join-master|join|gpu|monitor|status
#
# 前置条件:
#   - 79 已配置 ansible 免密登录到 5 台节点 (端口 56000, 见 hosts.txt)
#   - 节点可访问外网 (apt 源 / 镜像仓库)
#   - dcgm.sh 位于 79 的 /home/ubuntu/cloud-init/dcgm.sh (会自动拷贝到 GPU 节点)
# ============================================================
set -euo pipefail
cd "$(dirname "$0")"
source ./vars.sh

INV=hosts.txt
ANS="ansible all -i $INV -e ansible_port=$SSH_PORT"
# 若 ansible 连接用户不是 root 且无 sudo 免密, 在此追加: -e ansible_user=ubuntu --become
A() { ansible "$1" -i "$INV" -e "ansible_port=$SSH_PORT" "${@:2}"; }

phase(){ echo; echo "########## 阶段: $1 ##########"; }

copy_to() { # <ip> <本地文件>
  A "$1" -m copy -a "src=$2 dest=/tmp/$(basename "$2") mode=0644" >/dev/null
}
copy_sh() { # <ip> <本地文件>  (可执行)
  A "$1" -m copy -a "src=$2 dest=/tmp/$(basename "$2") mode=0755" >/dev/null
}

prepare() {
  phase "prepare: 5 台节点初始化"
  copy_to all vars.sh
  copy_sh all 00-prepare-nodes.sh
  $ANS -m copy -a "src=manifests/kubernetes-apt-keyring.asc dest=/tmp/kubernetes-apt-keyring.asc mode=0644" >/dev/null
  $ANS -m copy -a "src=manifests/crictl.tar.gz dest=/tmp/crictl.tar.gz mode=0644" >/dev/null
  $ANS -m copy -a "src=manifests/cni-plugins.tgz dest=/tmp/cni-plugins.tgz mode=0644" >/dev/null
  $ANS -m shell -a "bash /tmp/00-prepare-nodes.sh"
}

lb() {
  phase "lb: 3 台 master 部署 keepalived+haproxy (VIP ${VIP})"
  for ip in "${MASTER_IPS[@]}"; do
    echo "---- $ip ----"
    copy_to "$ip" vars.sh
    copy_sh "$ip" 01a-lb.sh
    A "$ip" -m shell -a "bash /tmp/01a-lb.sh"
  done
  # 确认 VIP 已就绪
  echo "---- VIP 检查 ----"
  A "${MASTER_IPS[0]}" -m shell -a "sleep 2; timeout 3 bash -c 'echo >/dev/tcp/${VIP}/${VIP_PORT}' && echo 'VIP ${VIP}:${VIP_PORT} OK' || echo 'VIP 不通, 请检查 keepalived'"
}

init() {
  phase "init: 第一台 master(${MASTER_IPS[0]}) 初始化集群"
  copy_to "${MASTER_IPS[0]}" vars.sh
  copy_sh "${MASTER_IPS[0]}" 01-init-master.sh
  A "${MASTER_IPS[0]}" -m shell -a "bash /tmp/01-init-master.sh"
}

join_master() {
  phase "join-master: 其余 master 加入控制面"
  local M="${MASTER_IPS[0]}"
  # 取 worker join 命令 (含 token + hash)
  local JOIN_CMD
  JOIN_CMD=$(A "$M" -m shell -a "kubeadm token create --print-join-command" | grep -oP 'kubeadm join .*' | head -1 || true)
  [ -n "$JOIN_CMD" ] || { echo "错误: 获取 join 命令失败, 请确认集群已 init"; exit 1; }
  # 取 certificate-key (控制面 join 用); ansible 输出带主机前缀, 需在本地再过滤一次
  local CERT_KEY
  CERT_KEY=$(A "$M" -m shell -a "kubeadm init phase upload-certs --upload-certs 2>/dev/null | grep -oP '[0-9a-f]{64}' | head -1 || true" | grep -oP '[0-9a-f]{64}' | head -1 || true)
  [ -n "$CERT_KEY" ] || { echo "错误: 获取 certificate-key 失败"; exit 1; }
  log "certificate-key: $CERT_KEY"
  local TOKEN HASH
  TOKEN=$(echo "$JOIN_CMD" | grep -oP -- '--token \K\S+')
  HASH=$(echo "$JOIN_CMD" | grep -oP -- '--discovery-token-ca-cert-hash \K\S+')

  for ip in "${MASTER_IPS[@]:1}"; do
    echo "---- $ip control-plane join ----"
    copy_to "$ip" vars.sh
    copy_sh "$ip" 01b-join-master.sh
    local CMD="kubeadm join ${VIP}:${VIP_PORT} --control-plane --certificate-key ${CERT_KEY} --token ${TOKEN} --discovery-token-ca-cert-hash ${HASH}"
    local B64
    B64=$(printf '%s' "$CMD" | base64 -w0)
    A "$ip" -m shell -a "echo $B64 | base64 -d > /tmp/join_master_cmd; bash /tmp/01b-join-master.sh"
  done
  # 等待控制面节点 Ready + etcd 健康
  phase "join-master: 等待控制面就绪"
  A "$M" -m shell -a "kubectl wait --for=condition=Ready node -l node-role.kubernetes.io/control-plane --timeout=300s || true"
  A "$M" -m shell -a "kubectl get nodes -o wide"
  A "$M" -m shell -a "kubectl get pods -n kube-system | grep etcd"
}

join() {
  phase "join: worker 加入集群"
  local M="${MASTER_IPS[0]}"
  local JOIN_CMD
  JOIN_CMD=$(A "$M" -m shell -a "kubeadm token create --print-join-command" | grep -oP 'kubeadm join .*' | head -1 || true)
  [ -n "$JOIN_CMD" ] || { echo "错误: 获取 join 命令失败"; exit 1; }
  echo "join 命令: $JOIN_CMD"
  local B64
  B64=$(printf '%s' "$JOIN_CMD" | base64 -w0)
  for ip in "${WORKER_IPS[@]}"; do
    echo "---- $ip join ----"
    copy_to "$ip" vars.sh
    copy_sh "$ip" 02-join-workers.sh
    A "$ip" -m shell -a "echo $B64 | base64 -d > /tmp/join_cmd; bash /tmp/02-join-workers.sh"
  done
  phase "join: 等待所有节点 Ready"
  A "$M" -m shell -a "kubectl wait --for=condition=Ready node --all --timeout=300s || kubectl get nodes"
  A "$M" -m shell -a "kubectl get nodes -o wide"
}

gpu() {
  phase "gpu: GPU 节点驱动/DCGM ($(echo ${GPU_IPS[*]}))"
  local SRC_DCGM=""
  # 优先包内 dcgm.sh, 其次 79 的 cloud-init 目录
  if [ -f "$PWD/manifests/dcgm.sh" ]; then
    SRC_DCGM="$PWD/manifests/dcgm.sh"
  elif [ -f /home/ubuntu/cloud-init/dcgm.sh ]; then
    SRC_DCGM="/home/ubuntu/cloud-init/dcgm.sh"
  fi
  for ip in "${GPU_IPS[@]}"; do
    echo "---- $ip ----"
    copy_to "$ip" vars.sh
    copy_sh "$ip" 03-gpu-dcgm.sh
    if [ -n "$SRC_DCGM" ]; then
      echo "拷贝 dcgm.sh -> $ip:/tmp/dcgm.sh"
      A "$ip" -m copy -a "src=$SRC_DCGM dest=/tmp/dcgm.sh mode=0755" >/dev/null
    fi
    A "$ip" -m shell -a "bash /tmp/03-gpu-dcgm.sh"
  done
  echo "注意: 若 dcgm.sh 刚安装新驱动, 请重启 GPU 节点后重跑: ./deploy.sh gpu"
}

monitor() {
  phase "monitor: 部署 local-path + Prometheus/Grafana/DCGM 监控 (master 上)"
  local M="${MASTER_IPS[0]}"
  copy_to "$M" vars.sh
  copy_sh "$M" 04-monitoring.sh
  copy_to "$M" values-monitoring.yaml
  copy_to "$M" manifests/dcgm-exporter.yaml
  copy_to "$M" manifests/local-path-provisioner.yaml
  copy_to "$M" manifests/kube-prometheus-stack.tgz
  copy_sh "$M" 05-status.sh
  A "$M" -m shell -a "bash /tmp/04-monitoring.sh"
}

status() {
  phase "status: 集群与监控状态"
  local M="${MASTER_IPS[0]}"
  copy_sh "$M" 05-status.sh
  A "$M" -m shell -a "bash /tmp/05-status.sh"
}

case "${1:-all}" in
  all)    prepare; lb; init; join_master; join; gpu; monitor; status ;;
  prepare) prepare ;;
  lb)     lb ;;
  init)   init ;;
  join-master) join_master ;;
  join)   join ;;
  gpu)    gpu ;;
  monitor) monitor ;;
  status) status ;;
  *) echo "用法: $0 [all|prepare|lb|init|join-master|join|gpu|monitor|status]"; exit 1 ;;
esac

if [ "${1:-all}" = "all" ]; then
  echo
  echo "================ 全部完成 ================"
  echo "API 入口 (VIP):  https://${VIP}:${VIP_PORT}"
  echo "Grafana:        http://${VIP}:30300   (admin / admin123)"
  echo "Prometheus:     http://${VIP}:30301"
  echo "Alertmanager:   http://${VIP}:30302"
  echo "监控数据已持久化 (local-path StorageClass, 节点本地盘)"
fi
