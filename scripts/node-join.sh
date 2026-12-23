#!/usr/bin/env bash
# Join this machine to the homelab k3s cluster as a worker, over Tailscale.
#
# Run ON THE NEW MACHINE (an iximiuz Labs VM, the old laptop, ...) as root:
#   sudo bash node-join.sh
#
# It installs Tailscale, joins the tailnet, then installs the k3s agent with
# node-ip = its Tailscale IP and flannel on tailscale0 (SETUP.md §11, "How
# multi-node networking works").
#
# Secrets are read from the environment, or prompted for (hidden) when unset,
# so they don't end up in shell history:
#   TS_AUTHKEY   Tailscale auth key. Temporary nodes: ephemeral, pre-approved,
#                tagged tag:k3s-temp. Permanent nodes: normal key, tag:k3s.
#   K3S_TOKEN    Join token. Temporary nodes: from `node-admin.sh token` on the
#                homelab (expires). Never the server's node-token.
#
# Optional settings:
#   NODE_KIND    temporary (default) | permanent
#                temporary adds the taint temporary=true:NoSchedule.
#   NODE_NAME    default: ix-<hostname>-<random> for temporary, <hostname> otherwise
#   K3S_URL      default: https://100.109.54.25:6443 (the homelab's Tailscale IP)
#   K3S_VERSION  default: v1.36.5+k3s1. Must match the server (`kubectl get nodes`).
#
# Prerequisite on the homelab: node-ip and flannel-iface set there too
# (SETUP.md §11, WSL plan section B). Without it, pod traffic works only one way.

set -euo pipefail

K3S_URL="${K3S_URL:-https://100.109.54.25:6443}"
K3S_VERSION="${K3S_VERSION:-v1.36.5+k3s1}"
NODE_KIND="${NODE_KIND:-temporary}"

say()  { printf '\n==> %s\n' "$*"; }
warn() { printf '!!  %s\n' "$*" >&2; }
die()  { printf 'xx  %s\n' "$*" >&2; exit 1; }

# --- preflight ---------------------------------------------------------------
say "Preflight checks"
[ "$(id -u)" -eq 0 ] || die "run as root: sudo bash $0"
case "$NODE_KIND" in temporary|permanent) ;; *) die "NODE_KIND must be temporary or permanent" ;; esac
command -v curl >/dev/null || die "curl is missing (apt-get install -y curl)"
[ -d /run/systemd/system ] || die "systemd is not running; the k3s installer needs it"

# Tailscale needs a real tailscale0 interface for flannel. Without /dev/net/tun it
# falls back to userspace networking, which has no interface: the node would join
# but pods on it would be unreachable.
if [ ! -c /dev/net/tun ]; then
  modprobe tun 2>/dev/null || true
  [ -c /dev/net/tun ] || die "/dev/net/tun is missing: Tailscale can't create tailscale0 here"
fi

# flannel's default backend is VXLAN.
if ip link add k3s-vxtest type vxlan id 4242 dstport 4789 dev lo 2>/dev/null; then
  ip link del k3s-vxtest
else
  die "the kernel can't create VXLAN interfaces; flannel won't work here"
fi

arch="$(uname -m)"
if [ "$arch" != "x86_64" ]; then
  warn "this machine is $arch. Our own GHCR images (vault, blog, mylife, neo) are amd64-only;"
  warn "only multi-arch images will run here."
fi

if [ -z "${NODE_NAME:-}" ]; then
  if [ "$NODE_KIND" = temporary ]; then
    # Random suffix: iximiuz VMs reuse hostnames, and k3s refuses a re-join under a
    # name whose node-password secret still exists.
    NODE_NAME="ix-$(hostname -s)-$(od -An -N2 -tx1 /dev/urandom | tr -d ' \n')"
  else
    NODE_NAME="$(hostname -s)"
  fi
fi
NODE_NAME="$(printf '%s' "$NODE_NAME" | tr '[:upper:]' '[:lower:]' | tr '_' '-')"
echo "node name: $NODE_NAME ($NODE_KIND)"

# --- secrets -----------------------------------------------------------------
if [ -z "${TS_AUTHKEY:-}" ]; then read -r -s -p "Tailscale auth key: " TS_AUTHKEY; echo; fi
if [ -z "${K3S_TOKEN:-}" ];  then read -r -s -p "k3s join token: " K3S_TOKEN; echo; fi
[ -n "$TS_AUTHKEY" ] || die "no Tailscale auth key given"
[ -n "$K3S_TOKEN" ]  || die "no k3s token given"

# --- tailscale ---------------------------------------------------------------
say "Installing Tailscale"
if ! command -v tailscale >/dev/null; then
  curl -fsSL https://tailscale.com/install.sh | sh
fi
systemctl enable --now tailscaled

say "Joining the tailnet"
# --accept-dns=false: nodes use IPs, not MagicDNS, and the VM's own resolver stays
# untouched (the 2026-09-30 outage was Tailscale rewriting DNS, SETUP.md §18).
# The key carries the tag; no --advertise-tags needed.
tailscale up --authkey="$TS_AUTHKEY" --hostname="$NODE_NAME" --accept-dns=false
unset TS_AUTHKEY

ts_ip=""
for _ in $(seq 1 30); do
  ts_ip="$(tailscale ip -4 2>/dev/null | head -n1 || true)"
  [ -n "$ts_ip" ] && break
  sleep 1
done
[ -n "$ts_ip" ] || die "no Tailscale IPv4 address after 30s (tailscale status)"
ip link show tailscale0 >/dev/null 2>&1 || die "tailscale0 doesn't exist (userspace mode?)"
echo "tailscale IP: $ts_ip"

say "Checking the k3s server is reachable over Tailscale"
server_hostport="${K3S_URL#https://}"
server_host="${server_hostport%%:*}"
server_port="${server_hostport##*:}"
if ! timeout 10 bash -c "</dev/tcp/$server_host/$server_port" 2>/dev/null; then
  die "can't reach $server_host:$server_port. Is the homelab on? Does the Tailscale ACL allow this tag?"
fi

# --- k3s agent ---------------------------------------------------------------
say "Installing the k3s agent ($K3S_VERSION)"
agent_args=(
  agent
  --node-name "$NODE_NAME"
  --node-ip "$ts_ip"
  --flannel-iface tailscale0
  --node-label "homelab/node-kind=$NODE_KIND"
)
if [ "$NODE_KIND" = temporary ]; then
  agent_args+=(--node-taint "temporary=true:NoSchedule")
fi

# k3s must not start before Tailscale has brought up tailscale0.
mkdir -p /etc/systemd/system/k3s-agent.service.d
printf '[Unit]\nAfter=tailscaled.service\nWants=tailscaled.service\n' \
  > /etc/systemd/system/k3s-agent.service.d/tailscale.conf

curl -sfL https://get.k3s.io | \
  INSTALL_K3S_VERSION="$K3S_VERSION" K3S_URL="$K3S_URL" K3S_TOKEN="$K3S_TOKEN" \
  sh -s - "${agent_args[@]}"
unset K3S_TOKEN

say "Waiting for k3s-agent"
for _ in $(seq 1 30); do
  systemctl is-active --quiet k3s-agent && break
  sleep 2
done
systemctl is-active --quiet k3s-agent || die "k3s-agent isn't running: journalctl -u k3s-agent -e"

cat <<EOF

Done. $NODE_NAME should show up within a minute.

On the homelab:
  kubectl get nodes -o wide       # $NODE_NAME Ready, INTERNAL-IP $ts_ip
                                  # yakshith-ubuntu should show a 100.x too
  scripts/node-admin.sh nettest $NODE_NAME   # pod-to-pod traffic across nodes

When finished (before destroying this VM):
  scripts/node-admin.sh remove $NODE_NAME

Logs here: journalctl -u k3s-agent -f
EOF
