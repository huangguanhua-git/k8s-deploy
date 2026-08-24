# K8s + Prometheus/Grafana + GPU(DCGM) 部署 SOP

- 版本: v1.0(2026-08-07, 已在 10.10.250.151-155 实测通过)
- 脚本包: `k8s-deploy/`(本文件所在目录)
- 适用: 5 节点 Ubuntu 22.04, 3 控制面 HA + 2 worker, 部分节点带 NVIDIA GPU

---

## 1. 架构

| 节点 | 角色 | GPU |
|---|---|---|
| 10.10.250.151 | master1(控制面, 主) | 可选 |
| 10.10.250.152 | master2(控制面, 备) | 可选 |
| 10.10.250.153 | master3(控制面, 备) | 可选 |
| 10.10.250.154 | worker1 | 可选 |
| 10.10.250.155 | worker2 | 可选 |

- 高可用入口: VIP(默认 10.10.250.150:6443), keepalived + haproxy
  (VIP 直通模式: apiserver 直接监听 VIP:6443, haproxy 在 16443 备用)
- 组件: k8s 1.30.x + containerd(CRI) + flannel(CNI) + kube-prometheus-stack + dcgm-exporter
- 持久化: local-path(默认 StorageClass, 数据在节点本地盘 /opt/local-path-provisioner)

## 2. 前置条件

1. 工具机(如 79)安装 ansible, 免密 SSH 到所有节点(端口见 hosts.txt, 默认 56000)
2. 节点可访问外网(apt 源 + 镜像仓库; 脚本已内置国内加速)
3. 节点已装 docker 不影响(集群用独立 containerd)
4. GPU 节点需有 NVIDIA 驱动(本环境 MAAS 镜像自带 590.48 + 内核模块)
5. dcgm.sh 放在工具机 `/home/ubuntu/cloud-init/dcgm.sh`(部署时自动拷到 GPU 节点执行)
6. VIP 未被占用(部署前 ping 确认)

## 3. 新环境适配(必须改)

| 文件 | 改什么 |
|---|---|
| vars.sh | MASTER_IPS / WORKER_IPS / GPU_IPS / VIP(确认未占用) |
| hosts.txt | 节点 IP 列表 + ansible_port |
| 03-gpu-dcgm.sh | 如 dcgm.sh 路径不同, 调整脚本内查找路径 |
| 00-prepare-nodes.sh | 如节点无法直连 registry-1.docker.io, 改 docker.io 镜像加速(见 FAQ) |

## 4. 部署步骤(工具机上执行)

```bash
# 上传包(本机 -> 工具机)
scp -r k8s-deploy root@<工具机IP>:/home/ubuntu/cloud-init/

# 工具机上
cd /home/ubuntu/cloud-init/k8s-deploy
chmod +x *.sh

# 全流程一键部署
./deploy.sh all

# 或分阶段执行(每阶段幂等, 可单独重跑)
./deploy.sh prepare      # 节点初始化: 主机名/hosts/内核参数/swap/containerd/k8s组件/CNI插件/crictl
./deploy.sh lb           # 3 台 master 部署 keepalived+haproxy (VIP)
./deploy.sh init         # 第一台 master kubeadm init + flannel + 去污点
./deploy.sh join-master  # 其余 master 加入控制面 (etcd 3 副本)
./deploy.sh join         # worker 加入
./deploy.sh gpu          # GPU 节点: 执行 dcgm.sh + nvidia-container-toolkit
./deploy.sh monitor      # local-path + kube-prometheus-stack + dcgm-exporter
./deploy.sh status       # 状态总览
```

## 5. 部署后访问(经隧道)

本地访问 250 网段被防火墙限制时, 用工具机做 SSH 隧道:

```powershell
ssh -N -L 30300:<VIP>:30300 -L 30301:<VIP>:30301 -L 30302:<VIP>:30302 root@<工具机IP>
```

| 服务 | 本地地址 | 账号 |
|---|---|---|
| Grafana | http://127.0.0.1:30300 | admin / admin123 |
| Prometheus | http://127.0.0.1:30301 | - |
| Alertmanager | http://127.0.0.1:30302 | - |

## 6. 验证清单

```bash
# 节点全 Ready
kubectl get nodes -o wide

# 关键 Pod 全 Running
kubectl get pods -A | grep -vE "Running|Completed"

# GPU 指标 = GPU 节点数
curl "http://<任意节点IP>:30301/api/v1/query?query=count(DCGM_FI_DEV_GPU_UTIL)"

# Grafana 仪表盘已导入 (登录后 Dashboards 有 NVIDIA DCGM Exporter Dashboard)
```

## 7. 运维命令

kubectl 在 master 上(工具机没有):

```bash
# 工具机 -> master
ssh root@<master-IP> -p <SSH_PORT>
kubectl get nodes -o wide
kubectl get pods -n monitoring
kubectl get pvc -A

# 或工具机用 ansible 远程执行
ansible <master-IP> -i hosts.txt -e ansible_port=<SSH_PORT> \
  -m shell -a "export KUBECONFIG=/etc/kubernetes/admin.conf; kubectl get nodes -o wide"
```

## 8. 常见问题(踩坑记录, 换环境必看)

1. **k8s apt 源签名 NO_PUBKEY**: 镜像站 key 与 InRelease 不匹配属正常, 包已内置官方 key 并 gpg --dearmor; 若仍失败看 00 脚本日志
2. **crictl/CNI 插件缺失**: Ubuntu 源没有 cri-tools, 已内置二进制分发(manifests/crictl.tar.gz, cni-plugins.tgz)
3. **docker.io 镜像拉取报 unexpected media type text/html**: 是镜像加速代理(daocloud)blob 缓存损坏, 已改官方直连 registry-1.docker.io + dockerproxy 备选; 新环境若直连不通需换加速源(改 /etc/containerd/certs.d/docker.io/hosts.toml)
4. **DCGM 4.x 无 unix socket**: 只监听 127.0.0.1:5555(TCP), dcgm-exporter 必须 `-r 127.0.0.1:5555` + hostNetwork
5. **dcgm-exporter 镜像版本必须匹配宿主 DCGM**: 本环境 DCGM 4.4.2 用 4.4.0-4.5.0-ubuntu22.04; 版本不匹配会启动即退
6. **grafana 13.x 迁移 bug**: 全新库也报 no such column, 已固定 11.2.0
7. **自建 ServiceMonitor 必须带 release: monitoring 标签**, 否则 Prometheus 不采集
8. **helm 安装失败留锁**: 删 secret sh.helm.release.v1.monitoring.v1 解锁
9. **haproxy 与 apiserver 端口冲突**: 已用 VIP 直通模式解决(haproxy 挪 16443)

## 9. 数据持久化与备份

- Prometheus 20Gi(15 天)/ Grafana 5Gi / Alertmanager 2Gi, 全部 local-path
- 数据目录: /opt/local-path-provisioner/<pvc>_<ns>_<name>/
- 备份: 直接 tar 对应目录, 或后续接 NFS/Ceph 换 StorageClass

## 10. 新增监控机器(普通服务器, 非 k8s 节点)

需求: 把任意一台服务器(如 10.10.250.232)的常用指标(网卡流量/磁盘IO/负载/CPU/内存)接入现有 Prometheus + Grafana。

### 10.1 一键脚本(推荐)

```bash
# 工具机 79 上执行; 前置: 79 可 SSH 到目标机
cd /home/ubuntu/cloud-init/k8s-deploy
./monitor-node.sh <目标IP> [用户] [密码] [目标SSH端口]
./monitor-node.sh 10.10.250.232 root '密码' 22
./monitor-node.sh 10.10.250.249 ubuntu '' 56000   # 免密 + 非 root(自动用 sudo)

# 批量添加(循环即可, 脚本幂等: 已存在的机器自动跳过)
for ip in 10.10.250.232 10.10.250.249 10.10.250.250; do
  ./monitor-node.sh $ip ubuntu '' 56000   # 或按每台实际用户/端口
 done
```

脚本自动完成 4 步:
1. 安装 node_exporter(systemd 开机自启, 监听 9100)
2. 验证集群侧可达目标 :9100
3. Prometheus 加 scrape job(additionalScrapeConfigs **合并累积**, 带 host 标签, 重复执行不覆盖已有机器)
4. Grafana 自动导入 Node Exporter Full 仪表盘(网卡流量/磁盘IO/负载等全有)

### 10.2 手动步骤(脚本等价操作)

```bash
# 1. 目标机装 node_exporter
scp manifests/node_exporter.tar.gz root@<IP>:/tmp/
ssh root@<IP> "cd /tmp && tar -xzf node_exporter.tar.gz && install -m 755 node_exporter-*/node_exporter /usr/local/bin/ && cat > /etc/systemd/system/node_exporter.service <<'EOF'
[Unit]
Description=Node Exporter
After=network.target
[Service]
Type=simple
ExecStart=/usr/local/bin/node_exporter
Restart=always
[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload && systemctl enable --now node_exporter"

# 2. Prometheus 加抓取 (master 上)
kubectl -n monitoring create secret generic additional-scrape-configs \
  --from-file=prometheus-additional.yaml=<(echo '- job_name: node-<IP>
  static_configs:
    - targets: ["<IP>:9100"]
      labels: {host: "<IP>"}')
kubectl -n monitoring patch prometheus monitoring-kube-prometheus-prometheus --type merge \
  -p '{"spec":{"additionalScrapeConfigs":{"name":"additional-scrape-configs","key":"prometheus-additional.yaml"}}}'

# 3. Grafana 仪表盘 (server-side apply, 大文件必须用)
kubectl apply --server-side -f manifests/node-exporter-dashboard.yaml
```

### 10.3 验证

```bash
# target 状态 (master 上)
curl "http://localhost:30301/api/v1/targets" | grep 10.10.250.232

# 关键指标 (注意网卡名要改成目标机实际的, 用 node_network_* 查)
node_load1{host="10.10.250.232"}
rate(node_network_receive_bytes_total{host="10.10.250.232",device="enp129s0f0"}[1m])
rate(node_disk_read_bytes_total{host="10.10.250.232"}[1m])
```

### 10.4 注意
- 目标机网卡名不定(eth0/ens*/enp*), 查询网卡流量先查 device 标签
- 目标机若开了 ufw, 脚本会自动放行 9100/tcp
- 目标机端口 9100 需被 k8s 节点可达(Prometheus 从集群内抓取)
- Grafana 仪表盘文件 >256KB 时 kubectl apply 会报 annotation 超限, 必须用 --server-side
- **additionalScrapeConfigs 的 secret 是共享的**: 脚本会先读已有配置再合并追加, 不会覆盖之前添加的机器
- 非 root 用户(如 ubuntu)需免密 sudo, 脚本自动检测并提权
