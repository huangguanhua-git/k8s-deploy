#!/usr/bin/env bash
# Idempotent setup of the tooling-machine toolchain used to author and validate
# this Kubernetes deployment kit. The kit itself runs from a control ("工具机")
# host that drives 5 remote nodes over SSH via ansible; this installs the tools a
# developer needs to edit and validate the bash scripts, ansible inventory, Helm
# values and k8s manifests in this repo.
set -euo pipefail

log() { echo -e "\033[32m[install]\033[0m $*"; }

# Pin versions close to what the deploy scripts target.
HELM_VERSION="${HELM_VERSION:-v3.15.4}"   # matches 04-monitoring.sh
K8S_BRANCH="${K8S_BRANCH:-1.30}"          # matches vars.sh K8S_BRANCH
ARCH="$(dpkg --print-architecture)"       # amd64 on the target platform

export DEBIAN_FRONTEND=noninteractive
SUDO=""
if [ "$(id -u)" != "0" ]; then SUDO="sudo"; fi

# ---------- 1. apt packages (ansible orchestrator + linters + ssh client) ----------
log "installing apt packages (ansible, shellcheck, yamllint, ssh, curl, git, jq) ..."
$SUDO apt-get update -y
$SUDO apt-get install -y --no-install-recommends \
  ansible \
  shellcheck \
  yamllint \
  openssh-client \
  curl \
  ca-certificates \
  git \
  jq \
  tar

# ---------- 2. helm (renders/lints the monitoring chart offline) ----------
if ! command -v helm >/dev/null 2>&1 || [ "$(helm version --short 2>/dev/null | grep -oE 'v[0-9.]+' | head -1)" != "$HELM_VERSION" ]; then
  log "installing helm ${HELM_VERSION} ..."
  tmp="$(mktemp -d)"
  curl -fsSL --retry 3 -o "$tmp/helm.tgz" \
    "https://get.helm.sh/helm-${HELM_VERSION}-linux-${ARCH}.tar.gz"
  tar -C "$tmp" -xzf "$tmp/helm.tgz"
  $SUDO install -m 0755 "$tmp/linux-${ARCH}/helm" /usr/local/bin/helm
  rm -rf "$tmp"
fi
helm version --short

# ---------- 3. kubectl (validate/apply manifests against the cluster) ----------
# Track the newest patch of the k8s branch the cluster runs (1.30.x).
if ! command -v kubectl >/dev/null 2>&1; then
  KVER="$(curl -fsSL "https://dl.k8s.io/release/stable-${K8S_BRANCH}.txt" 2>/dev/null || true)"
  [ -n "$KVER" ] || KVER="v1.30.14"
  log "installing kubectl ${KVER} ..."
  tmp="$(mktemp -d)"
  curl -fsSL --retry 3 -o "$tmp/kubectl" \
    "https://dl.k8s.io/release/${KVER}/bin/linux/${ARCH}/kubectl"
  $SUDO install -m 0755 "$tmp/kubectl" /usr/local/bin/kubectl
  rm -rf "$tmp"
fi
kubectl version --client

log "toolchain ready:"
printf '  %-11s %s\n' ansible "$(ansible --version | head -1)"
printf '  %-11s %s\n' shellcheck "$(shellcheck --version | awk '/version:/{print $2}')"
printf '  %-11s %s\n' yamllint "$(yamllint --version)"
printf '  %-11s %s\n' helm "$(helm version --short)"
printf '  %-11s %s\n' kubectl "$(kubectl version --client 2>/dev/null | head -1)"
printf '  %-11s %s\n' node "$(node --version 2>/dev/null || echo n/a)"
