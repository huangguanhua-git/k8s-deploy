#!/bin/bash
# ============================================================
# 诊断脚本: 检查节点外网与 k8s 源连通性 (在任意节点上执行)
# 用法: ansible all -i host.txt -e ansible_port=56000 -m shell -a "bash /tmp/diagnose.sh"
# ============================================================
if [ "$(id -u)" != "0" ]; then exec sudo bash "$0" "$@"; fi

echo "===== 基础工具 ====="
for t in curl wget; do
  command -v $t >/dev/null 2>&1 && echo "$t: $(command -v $t)" || echo "$t: 缺失"
done

echo
echo "===== DNS 解析 ====="
for h in pkgs.k8s.io mirrors.tuna.tsinghua.edu.cn mirrors.aliyun.com dl.k8s.io archive.ubuntu.com; do
  ip=$(getent ahostsv4 "$h" 2>/dev/null | head -1 | awk '{print $1}')
  [ -n "$ip" ] && echo "$h -> $ip" || echo "$h -> 解析失败"
done

echo
echo "===== 各源连通性 (5s 超时) ====="
check() {
  echo "--- $1"
  if command -v curl >/dev/null 2>&1; then
    curl -sI --connect-timeout 5 --max-time 8 "$1" 2>&1 | head -1 || true
    [ "${PIPESTATUS[0]}" != "0" ] && echo "(连接失败: $?)"
  elif command -v wget >/dev/null 2>&1; then
    wget -S --spider --timeout=5 "$1" 2>&1 | grep -E 'HTTP|failed|Unable' | head -2 || true
  else
    echo "(无 curl/wget)"
  fi
}
check "https://pkgs.k8s.io/core:/stable:/v1.30/deb/Release"
check "https://mirrors.tuna.tsinghua.edu.cn/kubernetes/core:/stable:/v1.30/deb/Release"
check "https://mirrors.aliyun.com/kubernetes-new/core/stable/v1.30/deb/Release"
check "https://dl.k8s.io/release/stable-1.30.txt"
check "http://archive.ubuntu.com/ubuntu/dists/jammy/Release"
check "https://mirrors.aliyun.com/docker-ce/linux/ubuntu/gpg"

echo
echo "===== 代理环境变量 ====="
env | grep -i proxy || echo "(无代理变量)"
echo
echo "===== 当前 apt 源 ====="
grep -rh '^deb ' /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null | head -10 || echo "(无)"
