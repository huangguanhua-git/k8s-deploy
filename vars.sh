#!/bin/bash
# ============================================================
# 全局配置变量 - 所有脚本共用, 按需修改
# ============================================================

# ===== 集群节点 =====
# 3 台 master (控制面): 151 主, 152/153 备 (keepalived 自动故障转移)
MASTER_IPS=(10.10.250.151 10.10.250.152 10.10.250.153)
# worker
WORKER_IPS=(10.10.250.154 10.10.250.155)
# 全部节点
NODE_IPS=(10.10.250.151 10.10.250.152 10.10.250.153 10.10.250.154 10.10.250.155)
# 有显卡的节点 (监控用)
GPU_IPS=(10.10.250.151 10.10.250.153 10.10.250.154 10.10.250.155)

# ===== 集群虚拟 IP (VIP) =====
# 3 台 master 通过 keepalived+haproxy 提供高可用入口, 部署前请确认该 IP 未被占用!
VIP=10.10.250.150
VIP_PORT=6443

# 工具机(79) -> 节点的 SSH 端口
SSH_PORT=56000

# ===== 版本 =====
# k8s 版本分支 (apt 源按此分支安装最新 patch, 如 1.30.x)
K8S_BRANCH=1.30
# Pod 网段 (与 flannel 默认一致, 不要改)
POD_CIDR=10.244.0.0/16
# pause 镜像版本 (1.29=3.9, 1.30/1.31/1.32=3.10)
PAUSE_VERSION=3.10
# kubeadm 镜像仓库 (国内镜像)
IMAGE_REPO=registry.aliyuncs.com/google_containers

# ===== 监控 =====
# DCGM exporter 镜像 (部署时自动探测可用 tag, 此处可覆盖)
# 注意: nvcr.io/nvidia/dcgm-exporter 匿名拉不了(需 NGC 账号), 默认用 docker.io 官方同步镜像(走 daocloud 加速)
DCGM_EXPORTER_IMG="${DCGM_EXPORTER_IMG:-docker.io/nvidia/dcgm-exporter}"
# 持久化 StorageClass (默认 local-path: 数据在节点本地盘; 若要 NFS 等自行更换)
STORAGE_CLASS=local-path
# Prometheus 数据保留时间
PROM_RETENTION=15d

# ---------- 公共函数 ----------
log(){ echo -e "\033[32m[$(basename "$0")]\033[0m $*"; }
warn(){ echo -e "\033[33m[WARN]\033[0m $*"; }

# 主机名映射
hostname_for() {
  case "$1" in
    10.10.250.151) echo k8s-master1 ;;
    10.10.250.152) echo k8s-master2 ;;
    10.10.250.153) echo k8s-master3 ;;
    10.10.250.154) echo k8s-worker1 ;;
    10.10.250.155) echo k8s-worker2 ;;
    *) echo "" ;;
  esac
}

# 多镜像源下载: download_file <目标路径> <url1> [url2 ...]
download_file() {
  local dest="$1"; shift
  for u in "$@"; do
    log "尝试下载: $u"
    if curl -fsSL --connect-timeout 15 --retry 2 -o "$dest" "$u" 2>/dev/null; then
      log "下载成功"
      return 0
    fi
  done
  return 1
}
