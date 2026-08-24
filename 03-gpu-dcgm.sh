#!/bin/bash
# ============================================================
# 03-GPU 节点准备 (151/153/154/155 上执行)
#   - 执行 dcgm.sh (驱动 + DCGM, 由用户提供, 在 79 的 /home/ubuntu/cloud-init/)
#   - 验证 nvidia-smi / DCGM socket
#   - 安装 nvidia-container-toolkit (GPU 容器运行时, 尽力而为)
# 注意: 若 dcgm.sh 刚装好新内核驱动, 需要重启节点后重跑本脚本
# ============================================================
if [ "$(id -u)" != "0" ]; then exec sudo bash "$0" "$@"; fi
set -uo pipefail   # 不启用 set -e: 部分步骤尽力而为

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -f /tmp/vars.sh ]; then source /tmp/vars.sh; else source "$SRC_DIR/vars.sh"; fi

# ---------- 1. 执行 dcgm.sh ----------
DCGM_SH=""
for p in "$SRC_DIR/manifests/dcgm.sh" /home/ubuntu/cloud-init/dcgm.sh /tmp/dcgm.sh; do
  if [ -f "$p" ]; then DCGM_SH="$p"; break; fi
done
if [ -n "$DCGM_SH" ]; then
  log "执行 $DCGM_SH (驱动/DCGM 安装) ..."
  bash "$DCGM_SH" || warn "dcgm.sh 返回非 0, 请查看其日志"
else
  warn "未找到 dcgm.sh (期望在 /home/ubuntu/cloud-init/dcgm.sh 或 /tmp/dcgm.sh), 跳过驱动安装"
fi

# ---------- 2. 验证 NVIDIA 驱动 ----------
if command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi >/dev/null 2>&1; then
  log "nvidia-smi 正常:"
  nvidia-smi | sed -n '1,12p'
else
  warn "nvidia-smi 不可用 -> 若刚安装驱动, 请重启本节点后重新执行本脚本"
fi

# ---------- 3. 验证 DCGM ----------
# 注意: dcgm.sh 只 start 不 enable, 节点重启后 nvidia-dcgm 不会自启 → dcgm-exporter 连不上会 CrashLoop
# 这里强制 enable --now (服务名 nvidia-dcgm, 老版本叫 dcgm)
if systemctl list-unit-files 2>/dev/null | grep -q '^nvidia-dcgm'; then
  systemctl enable --now nvidia-dcgm 2>/dev/null || true
elif systemctl list-unit-files 2>/dev/null | grep -q '^dcgm'; then
  systemctl enable --now dcgm 2>/dev/null || true
elif [ -f /etc/init.d/dcgm ]; then
  /etc/init.d/dcgm start >/dev/null 2>&1 || true
fi
sleep 2
if ss -lnt | grep -q ':5555 '; then
  log "DCGM hostengine OK (TCP 127.0.0.1:5555)"
else
  warn "DCGM 5555 未监听, 检查 nvidia-dcgm 服务 (systemctl status nvidia-dcgm)"
fi

# ---------- 4. nvidia-container-toolkit (可选) ----------
install_nct() {
  local keyring=/etc/apt/keyrings/nvidia-container-toolkit-keyring.gpg
  mkdir -p /etc/apt/keyrings
  if curl -fsSL --connect-timeout 10 -o "$keyring" https://nvidia.github.io/libnvidia-container/gpgkey 2>/dev/null; then
    local dist
    dist=$(. /etc/os-release && echo "${ID}${VERSION_ID}")
    echo "deb [signed-by=${keyring}] https://nvidia.github.io/libnvidia-container/stable/deb/\$(ARCH) /" > /etc/apt/sources.list.d/nvidia-container-toolkit.list
    echo "deb [signed-by=${keyring}] https://nvidia.github.io/libnvidia-container/stable/deb/\$(ARCH)/${dist} /" >> /etc/apt/sources.list.d/nvidia-container-toolkit.list
    if apt-get update -qq >/dev/null 2>&1; then
      apt-get install -y -qq nvidia-container-toolkit && return 0
    fi
  fi
  # 备用: GitHub release 直接下载 deb
  local ver="${NVIDIA_CONTAINER_TOOLKIT_VER:-1.16.2}"
  local mirrors=("" "https://ghfast.top/" "https://mirror.ghproxy.com/")
  local names=("nvidia-container-toolkit_${ver}_amd64.deb" "nvidia-container-toolkit_${ver}-1_amd64.deb")
  local base="https://github.com/NVIDIA/nvidia-container-toolkit/releases/download/v${ver}"
  for m in "${mirrors[@]}"; do
    for n in "${names[@]}"; do
      if curl -fsSL --connect-timeout 15 -o /tmp/libnvidia-container1.deb "${m}${base}/libnvidia-container1_${ver}_amd64.deb" 2>/dev/null \
         && curl -fsSL --connect-timeout 15 -o /tmp/nct.deb "${m}${base}/${n}" 2>/dev/null; then
        apt-get install -y -qq /tmp/libnvidia-container1.deb /tmp/nct.deb && return 0
      fi
    done
  done
  return 1
}

if ! command -v nvidia-ctk >/dev/null 2>&1; then
  log "安装 nvidia-container-toolkit ..."
  install_nct || warn "nvidia-container-toolkit 安装失败 (不影响 GPU 监控, 仅影响后续跑 GPU 容器)"
fi

if command -v nvidia-ctk >/dev/null 2>&1; then
  log "配置 containerd 的 nvidia runtime ..."
  nvidia-ctk runtime configure --runtime=containerd --config=/etc/containerd/config.toml >/dev/null 2>&1 || true
  systemctl restart containerd 2>/dev/null || true
fi

log "GPU 节点准备完成: $(hostname)"
