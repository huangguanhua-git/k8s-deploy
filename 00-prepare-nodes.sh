#!/bin/bash
# ============================================================
# 00-节点初始化 (5 台节点各执行一次)
#   - 主机名 / hosts / 内核模块 / sysctl / 关闭 swap / ufw 放行
#   - containerd (CRI) 安装与配置 (国内镜像加速)
#   - kubeadm / kubelet / kubectl 安装
# 用法: 由 deploy.sh 通过 ansible 调用; 也可手动: bash 00-prepare-nodes.sh [本机IP]
# ============================================================
if [ "$(id -u)" != "0" ]; then exec sudo bash "$0" "$@"; fi
set -euo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -f /tmp/vars.sh ]; then source /tmp/vars.sh; else source "$SRC_DIR/vars.sh"; fi

# ---------- 0. 确定本机 IP / 主机名 ----------
MY_IP="${1:-}"
if [ -z "$MY_IP" ]; then
  # 注意排除 VIP (keepalived 绑到本机后会被误判为本机 IP)
  MY_IP=$(ip -4 addr show | grep -oP '10\.10\.250\.\d+' | grep -v "^${VIP}$" | sort -u | head -1 || true)
fi
HNAME=$(hostname_for "$MY_IP")
if [ -z "$HNAME" ]; then
  warn "IP $MY_IP 未在 vars.sh 中定义, 使用默认名"
  HNAME="k8s-node-$(echo "$MY_IP" | awk -F. '{print $4}')"
fi
log "本机 IP=$MY_IP, 主机名=$HNAME"

# ---------- 0.5 确保 curl 存在 (后续下载依赖) ----------
if ! command -v curl >/dev/null 2>&1; then
  log "安装 curl ..."
  apt-get update -qq >/dev/null 2>&1 || true
  apt-get install -y -qq curl
fi

# ---------- 1. 主机名 & /etc/hosts ----------
hostnamectl set-hostname "$HNAME"
{
  echo "127.0.0.1 localhost"
  echo "::1 localhost ip6-localhost ip6-loopback"
  for ip in "${NODE_IPS[@]}"; do
    echo "$ip $(hostname_for "$ip")"
  done
  echo "$MY_IP $HNAME"
} > /etc/hosts

# ---------- 2. 内核模块 ----------
cat > /etc/modules-load.d/k8s.conf <<'EOF'
overlay
br_netfilter
EOF
modprobe overlay 2>/dev/null || true
modprobe br_netfilter 2>/dev/null || true

# ---------- 3. sysctl ----------
cat > /etc/sysctl.d/k8s.conf <<'EOF'
net.bridge.bridge-nf-call-iptables = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward = 1
EOF
sysctl --system >/dev/null 2>&1 || true

# ---------- 4. 关闭 swap ----------
swapoff -a 2>/dev/null || true
sed -i '/\sswap\s/s/^/#/' /etc/fstab 2>/dev/null || true

# ---------- 5. ufw 防火墙放行 (仅当启用时) ----------
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
  log "检测到 ufw 已启用, 放行 k8s 相关端口"
  for rule in 6443/tcp 2379:2380/tcp 10250/tcp 10259/tcp 10256/tcp 30000:32767/tcp 4789/udp 8472/udp 179/tcp; do
    ufw allow "$rule" >/dev/null 2>&1 || true
  done
  ufw reload >/dev/null 2>&1 || true
fi

# ---------- 6. containerd (CRI) ----------
if ! command -v containerd >/dev/null 2>&1; then
  log "安装 containerd ..."
  . /etc/os-release
  mkdir -p /etc/apt/keyrings
  DOCKER_REPO_OK=0
  for base in "https://mirrors.aliyun.com/docker-ce/linux/ubuntu" "https://download.docker.com/linux/ubuntu"; do
    if curl -fsSL --connect-timeout 10 -o /etc/apt/keyrings/docker.gpg "$base/gpg" 2>/dev/null; then
      echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.gpg] $base ${VERSION_CODENAME} stable" > /etc/apt/sources.list.d/docker.list
      # 只更新目标源, 避免其他源(如本地 doca 源)故障导致误判
      if apt-get update -qq -o Dir::Etc::sourcelist=/etc/apt/sources.list.d/docker.list -o Dir::Etc::sourceparts=- >/dev/null 2>&1; then DOCKER_REPO_OK=1; break; fi
    fi
  done
  if [ "$DOCKER_REPO_OK" = "1" ]; then
    apt-get install -y -qq containerd.io
  else
    warn "docker 官方源不可用, 尝试用系统源安装 containerd"
    apt-get update -qq >/dev/null 2>&1 || true
    apt-get install -y -qq containerd
  fi
fi

# ---------- 6.1 配置 containerd ----------
log "配置 containerd (systemd cgroup + 国内镜像加速) ..."
mkdir -p /etc/containerd/certs.d/docker.io /etc/containerd/certs.d/quay.io /etc/containerd/certs.d/ghcr.io /etc/containerd/certs.d/nvcr.io
containerd config default > /etc/containerd/config.toml
sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
if grep -q 'sandbox_image = ' /etc/containerd/config.toml; then
  sed -i "s|sandbox_image = .*|sandbox_image = \"$IMAGE_REPO/pause:$PAUSE_VERSION\"|" /etc/containerd/config.toml
else
  echo "  sandbox_image = \"$IMAGE_REPO/pause:$PAUSE_VERSION\"" >> /etc/containerd/config.toml
fi
if grep -q 'config_path = ""' /etc/containerd/config.toml; then
  sed -i 's|config_path = ""|config_path = "/etc/containerd/certs.d"|' /etc/containerd/config.toml
else
  # containerd 老版本没有该字段, 追加 (不影响新版本)
  sed -i 's|\[plugins."io.containerd.grpc.v1.cri".registry\]|[plugins."io.containerd.grpc.v1.cri".registry]\n  config_path = "/etc/containerd/certs.d"|' /etc/containerd/config.toml 2>/dev/null || true
fi

# 各仓库走 daocloud 加速 (拉不动时自动回源)
write_hosts_toml() { # $1=server $2=mirror
  cat > "/etc/containerd/certs.d/$1/hosts.toml" <<EOF
server = "https://$1"
[host."$2"]
  capabilities = ["pull", "resolve"]
EOF
}
# docker.io 主用官方直连 (daocloud 对 docker.io 的 blob 缓存损坏), dockerproxy 备选
cat > /etc/containerd/certs.d/docker.io/hosts.toml <<'EOF'
server = "https://docker.io"
[host."https://registry-1.docker.io"]
  capabilities = ["pull", "resolve"]
[host."https://dockerproxy.net"]
  capabilities = ["pull", "resolve"]
EOF
write_hosts_toml quay.io "https://quay.m.daocloud.io"
write_hosts_toml ghcr.io "https://ghcr.m.daocloud.io"
write_hosts_toml nvcr.io "https://nvcr.m.daocloud.io"

systemctl daemon-reload
systemctl enable --now containerd >/dev/null 2>&1 || true
systemctl restart containerd

# ---------- 6.2 二进制兜底安装 k8s 组件 (apt 源不可用时) ----------
install_k8s_binaries() {
  log "尝试直接下载 kubeadm/kubelet/kubectl 二进制 ..."
  local VER=""
  for u in "https://dl.k8s.io/release/stable-${K8S_BRANCH}.txt"; do
    VER=$(curl -fsSL --connect-timeout 10 "$u" 2>/dev/null | tr -d 'v' || true)
    [ -n "$VER" ] && break
  done
  [ -z "$VER" ] && VER="${K8S_BRANCH}.5"
  log "版本: v$VER"
  local D=/tmp/k8s-bin
  mkdir -p "$D"
  local bin u ok
  for bin in kubeadm kubelet kubectl; do
    ok=0
    for u in \
      "https://dl.k8s.io/release/v${VER}/bin/linux/amd64/${bin}"; do
      if curl -fsSL --connect-timeout 15 -o "$D/$bin" "$u" 2>/dev/null; then ok=1; break; fi
    done
    if [ "$ok" = "1" ]; then
      chmod +x "$D/$bin"
      install -m 755 "$D/$bin" /usr/local/bin/$bin
      log "已安装 $bin"
    else
      warn "下载 $bin 失败"
      return 1
    fi
  done
  # kubelet systemd unit (kubeadm 依赖)
  cat > /usr/lib/systemd/system/kubelet.service <<'EOF'
[Unit]
Description=kubelet: The Kubernetes Node Agent
Documentation=https://kubernetes.io/docs/home/
Wants=network-online.target
After=network-online.target

[Service]
ExecStart=/usr/local/bin/kubelet
Restart=always
StartLimitInterval=0
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF
  mkdir -p /etc/systemd/system/kubelet.service.d
  cat > /etc/systemd/system/kubelet.service.d/10-kubeadm.conf <<'EOF'
[Service]
Environment="KUBELET_KUBECONFIG_ARGS=--bootstrap-kubeconfig=/etc/kubernetes/bootstrap-kubelet.conf --kubeconfig=/etc/kubernetes/kubelet.conf"
Environment="KUBELET_CONFIG_ARGS=--config=/var/lib/kubelet/config.yaml"
EnvironmentFile=-/etc/default/kubelet
ExecStart=
ExecStart=/usr/local/bin/kubelet $KUBELET_KUBECONFIG_ARGS $KUBELET_CONFIG_ARGS $KUBELET_EXTRA_ARGS
EOF
  systemctl daemon-reload
  systemctl enable kubelet >/dev/null 2>&1 || true
  log "kubelet systemd unit 已创建"
}

# ---------- 7. kubeadm / kubelet / kubectl ----------
# apt 验证签名需要 gnupg, HTTPS 需要 ca-certificates (裁剪镜像可能缺失)
if ! command -v gpgv >/dev/null 2>&1 || ! dpkg -s ca-certificates >/dev/null 2>&1; then
  log "确保 gnupg / ca-certificates ..."
  apt-get install -y -qq gnupg ca-certificates >/dev/null 2>&1 || true
fi
# kubelet 运行依赖 + preflight 工具 (先更新系统源确保能装)
log "确保 conntrack / socat / ebtables ..."
apt-get update -qq >/dev/null 2>&1 || true
apt-get install -y -qq conntrack socat ebtables >/dev/null 2>&1 || true

# crictl (Ubuntu 源没有 cri-tools 包; 优先用包内分发的二进制, 其次在线下载)
if ! command -v crictl >/dev/null 2>&1; then
  log "安装 crictl ..."
  if [ -f /tmp/crictl.tar.gz ]; then
    cd /tmp && tar -xzf crictl.tar.gz crictl 2>/dev/null && install -m 755 /tmp/crictl /usr/local/bin/crictl && rm -f /tmp/crictl
  elif [ -f "$SRC_DIR/manifests/crictl.tar.gz" ]; then
    cd /tmp && tar -xzf "$SRC_DIR/manifests/crictl.tar.gz" crictl 2>/dev/null && install -m 755 /tmp/crictl /usr/local/bin/crictl && rm -f /tmp/crictl
  else
    for u in \
      "https://github.com/kubernetes-sigs/cri-tools/releases/download/v1.30.0/crictl-v1.30.0-linux-amd64.tar.gz" \
      "https://ghfast.top/https://github.com/kubernetes-sigs/cri-tools/releases/download/v1.30.0/crictl-v1.30.0-linux-amd64.tar.gz"; do
      if curl -fsSL --connect-timeout 15 -o /tmp/crictl.tgz "$u" 2>/dev/null; then
        cd /tmp && tar -xzf crictl.tgz crictl 2>/dev/null && install -m 755 /tmp/crictl /usr/local/bin/crictl && rm -f /tmp/crictl /tmp/crictl.tgz
        break
      fi
    done
  fi
  command -v crictl >/dev/null 2>&1 && log "crictl 已安装: $(crictl --version 2>/dev/null | head -1)" || warn "crictl 不可用 (预检会警告, 不影响集群运行)"
fi

# CNI 插件 (loopback 等; flannel 只自带 flannel 插件, 缺 loopback 会导致 sandbox 创建失败)
mkdir -p /opt/cni/bin
if [ ! -f /opt/cni/bin/loopback ]; then
  log "安装 CNI 插件 (loopback 等) ..."
  if [ -f /tmp/cni-plugins.tgz ]; then
    tar -C /opt/cni/bin -xzf /tmp/cni-plugins.tgz loopback bridge host-local portmap 2>/dev/null || true
  elif [ -f "$SRC_DIR/manifests/cni-plugins.tgz" ]; then
    tar -C /opt/cni/bin -xzf "$SRC_DIR/manifests/cni-plugins.tgz" loopback bridge host-local portmap 2>/dev/null || true
  fi
  if [ ! -f /opt/cni/bin/loopback ]; then
    apt-get install -y -qq containernetworking-plugins >/dev/null 2>&1 || true
    cp -f /usr/lib/cni/loopback /opt/cni/bin/ 2>/dev/null || true
    cp -f /usr/lib/cni/bridge /opt/cni/bin/ 2>/dev/null || true
    cp -f /usr/lib/cni/host-local /opt/cni/bin/ 2>/dev/null || true
    cp -f /usr/lib/cni/portmap /opt/cni/bin/ 2>/dev/null || true
  fi
  [ -f /opt/cni/bin/loopback ] && log "CNI 插件已安装: $(ls /opt/cni/bin | tr '\n' ' ')" || warn "loopback 插件安装失败, pod 网络会异常"
fi

if ! command -v kubeadm >/dev/null 2>&1; then
  log "安装 kubeadm/kubelet/kubectl (分支 v$K8S_BRANCH) ..."
  mkdir -p /etc/apt/keyrings
  # 优先使用包内置的官方 key, 并用 gpg --dearmor 转成 apt 认的二进制 keyring
  for kf in "$SRC_DIR/manifests/kubernetes-apt-keyring.asc" /tmp/kubernetes-apt-keyring.asc; do
    if [ -f "$kf" ]; then
      if command -v gpg >/dev/null 2>&1; then
        gpg --dearmor < "$kf" > /etc/apt/keyrings/kubernetes-apt-keyring.gpg 2>/dev/null \
          || cp -f "$kf" /etc/apt/keyrings/kubernetes-apt-keyring.gpg
      else
        cp -f "$kf" /etc/apt/keyrings/kubernetes-apt-keyring.gpg
      fi
      log "已安装 k8s apt 官方 key (dearmor 二进制 keyring): $kf"
      break
    fi
  done
  # 先完整更新系统源, 确保 conntrack 等依赖可安装 (其他源报错不影响)
  apt-get update -qq >/dev/null 2>&1 || true
  K8S_REPO_OK=0
  # 优先国内可达镜像 (pkgs.k8s.io 在部分内网解析不了, 放最后)
  # 注意: 循环内不要用 curl 覆盖 keyring 文件! (会把 dearmor 好的二进制 key 覆盖回 ASCII 导致签名验证失败)
  for base in \
    "https://mirrors.tuna.tsinghua.edu.cn/kubernetes/core:/stable:/v${K8S_BRANCH}/deb" \
    "https://mirrors.aliyun.com/kubernetes-new/core/stable/v${K8S_BRANCH}/deb" \
    "https://mirrors.ustc.edu.cn/kubernetes/core:/stable:/v${K8S_BRANCH}/deb" \
    "https://pkgs.k8s.io/core:/stable:/v${K8S_BRANCH}/deb"; do
    if curl -fsSL --connect-timeout 10 -o /dev/null "$base/Release" 2>/dev/null; then
      # 1) 先按正规方式 (signed-by 验证签名, keyring 用内置 dearmor 的二进制 key)
      echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] $base /" > /etc/apt/sources.list.d/kubernetes.list
      if UPDATE_ERR=$(apt-get update -o Dir::Etc::sourcelist=/etc/apt/sources.list.d/kubernetes.list -o Dir::Etc::sourceparts=- 2>&1); then
        K8S_REPO_OK=1; log "k8s apt 源可用: $base"; break
      fi
      warn "apt 源 $base 签名验证/更新失败, 错误信息: $(echo "$UPDATE_ERR" | grep -E 'GPG|NO_PUBKEY|signed|Err' | tail -2 | tr '\n' ' ')"
    else
      warn "无法访问 $base, 尝试下一个"
    fi
  done
  if [ "$K8S_REPO_OK" = "1" ]; then
    # 清理 apt 缓存残留, 修复可能的 broken 状态
    rm -rf /var/lib/apt/lists/*kubernetes* 2>/dev/null || true
    apt-get update -qq -o Dir::Etc::sourcelist=/etc/apt/sources.list.d/kubernetes.list -o Dir::Etc::sourceparts=- >/dev/null 2>&1 || true
    apt-get install -f -y >/dev/null 2>&1 || true
    if apt-get install -y kubelet kubeadm kubectl; then
      log "kubelet/kubeadm/kubectl 安装成功"
    else
      warn "apt 安装失败, 详细输出:"
      apt-get install -y kubelet kubeadm kubectl 2>&1 | tail -25 || true
    fi
    apt-mark hold kubelet kubeadm kubectl >/dev/null 2>&1 || true
  else
    warn "k8s apt 源均不可用, 尝试二进制方式安装 ..."
    install_k8s_binaries || warn "二进制安装也失败, 请检查节点外网连通性 (可运行 diagnose.sh)"
  fi
fi
systemctl enable kubelet >/dev/null 2>&1 || true

log "节点准备完成: $(hostname) | containerd=$(containerd --version 2>/dev/null | awk '{print $3}') | kubeadm=$(kubeadm version -o short 2>/dev/null || echo 未安装)"
