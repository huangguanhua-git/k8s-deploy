// 生成 dcgm-exporter.yaml (内置 DCGM 指标配置 + Grafana 仪表盘 ConfigMap)
// 用法: node gen.mjs
import fs from 'node:fs';
import path from 'node:path';

const base = 'C:/Users/huangguanhua/Desktop/k8s-deploy';
const mdir = path.join(base, 'manifests');
fs.mkdirSync(mdir, { recursive: true });

async function dl(urls, dest) {
  for (const u of urls) {
    try {
      const res = await fetch(u, { redirect: 'follow', signal: AbortSignal.timeout(30000) });
      if (!res.ok) continue;
      fs.writeFileSync(dest, await res.text());
      console.log('OK  ', u, '->', dest);
      return;
    } catch (e) { console.log('FAIL', u, e.message); }
  }
  throw new Error('全部下载源失败: ' + dest);
}

await dl(
  ['https://raw.githubusercontent.com/NVIDIA/dcgm-exporter/main/grafana/dcgm-exporter-dashboard.json',
   'https://cdn.jsdelivr.net/gh/NVIDIA/dcgm-exporter@main/grafana/dcgm-exporter-dashboard.json'],
  path.join(mdir, 'dcgm-exporter-dashboard.json')
);
await dl(
  ['https://raw.githubusercontent.com/NVIDIA/dcgm-exporter/main/etc/dcp-metrics-included.csv',
   'https://cdn.jsdelivr.net/gh/NVIDIA/dcgm-exporter@main/etc/dcp-metrics-included.csv'],
  path.join(mdir, 'dcp-metrics-included.csv')
);

const dashboard = fs.readFileSync(path.join(mdir, 'dcgm-exporter-dashboard.json'), 'utf8').trimEnd();
const csv = fs.readFileSync(path.join(mdir, 'dcp-metrics-included.csv'), 'utf8').trimEnd();
const indent = (s, n) => s.split('\n').map(l => ' '.repeat(n) + l).join('\n');

const yaml = `# 由 gen.mjs 自动生成: dcgm-exporter DaemonSet + Service + ServiceMonitor
# + GPU 指标配置 + Grafana 仪表盘自动导入 (NVIDIA DCGM Exporter Dashboard)
# 部署: kubectl apply -f dcgm-exporter.yaml (需先部署 kube-prometheus-stack)
apiVersion: v1
kind: ConfigMap
metadata:
  name: dcgm-exporter-metrics
  namespace: monitoring
data:
  dcp-metrics-included.csv: |
${indent(csv, 4)}
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: dcgm-exporter-dashboard
  namespace: monitoring
  labels:
    grafana_dashboard: "1"
data:
  dcgm-exporter-dashboard.json: |
${indent(dashboard, 4)}
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: dcgm-exporter
  namespace: monitoring
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: dcgm-exporter
rules:
  - apiGroups: [""]
    resources: ["nodes", "pods"]
    verbs: ["get", "list", "watch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: dcgm-exporter
subjects:
  - kind: ServiceAccount
    name: dcgm-exporter
    namespace: monitoring
roleRef:
  kind: ClusterRole
  name: dcgm-exporter
  apiGroup: rbac.authorization.k8s.io
---
apiVersion: apps/v1
kind: DaemonSet
metadata:
  name: dcgm-exporter
  namespace: monitoring
spec:
  selector:
    matchLabels:
      app: dcgm-exporter
  updateStrategy:
    type: RollingUpdate
  template:
    metadata:
      labels:
        app: dcgm-exporter
    spec:
      serviceAccountName: dcgm-exporter
      hostNetwork: true
      nodeSelector:
        gpu: "true"
      tolerations:
        - operator: Exists
      containers:
        - name: dcgm-exporter
          image: docker.io/nvidia/dcgm-exporter:4.6.0-4.8.3-distroless
          args:
            - -f
            - /etc/dcgm-exporter/dcp-metrics-included.csv
            - -r
            - 127.0.0.1:5555
          ports:
            - name: metrics
              containerPort: 9400
          securityContext:
            runAsNonRoot: false
            seccompProfile:
              type: Unconfined
          volumeMounts:
            - name: dcgm-metrics
              mountPath: /etc/dcgm-exporter
          resources:
            limits:
              cpu: "1"
              memory: 512Mi
            requests:
              cpu: 100m
              memory: 128Mi
      volumes:
        - name: dcgm-metrics
          configMap:
            name: dcgm-exporter-metrics
---
apiVersion: v1
kind: Service
metadata:
  name: dcgm-exporter
  namespace: monitoring
  labels:
    app: dcgm-exporter
spec:
  selector:
    app: dcgm-exporter
  ports:
    - name: metrics
      port: 9400
      targetPort: 9400
---
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: dcgm-exporter
  namespace: monitoring
spec:
  selector:
    matchLabels:
      app: dcgm-exporter
  endpoints:
    - port: metrics
      path: /metrics
      interval: 15s
`;
fs.writeFileSync(path.join(mdir, 'dcgm-exporter.yaml'), yaml);
console.log('生成完成:', path.join(mdir, 'dcgm-exporter.yaml'));
