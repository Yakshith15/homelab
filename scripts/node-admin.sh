#!/usr/bin/env bash
# Homelab-side helpers for worker nodes. Run ON THE HOMELAB.
#
#   node-admin.sh token [TTL]      Join token for a temporary node (default TTL 4h).
#                                  Prints it with the server CA hash, so the agent
#                                  checks it's talking to the real server.
#   node-admin.sh nettest NODE     Start a pod on NODE and check the homelab can
#                                  reach it and it can resolve cluster DNS.
#   node-admin.sh remove NODE      Drain and delete NODE and its password secret.
#                                  Run before destroying the VM.
#   node-admin.sh prune-stale      Remove every NotReady node labelled
#                                  homelab/node-kind=temporary (VMs that vanished).
#
# See SETUP.md §11, "How multi-node networking works".

set -euo pipefail

die() { printf 'xx  %s\n' "$*" >&2; exit 1; }
command -v kubectl >/dev/null || die "kubectl not found: run this on the homelab"

remove_node() {
  local node="$1"
  kubectl get node "$node" >/dev/null 2>&1 || echo "node $node isn't registered (continuing)"
  # A NotReady node can't evict its pods cleanly; don't wait forever on it.
  kubectl drain "$node" --ignore-daemonsets --delete-emptydir-data --force --timeout=60s || true
  kubectl delete node "$node" --ignore-not-found
  # Without this, a later join under the same name is refused.
  kubectl -n kube-system delete secret "$node.node-password.k3s" --ignore-not-found
}

cmd="${1:-}"
case "$cmd" in
  token)
    ttl="${2:-4h}"
    raw="$(sudo k3s token create --ttl "$ttl" --description "temporary worker" | tail -n1)"
    case "$raw" in
      K10*) echo "$raw" ;;   # already in the secure full format
      *) ca_hash="$(sudo sha256sum /var/lib/rancher/k3s/server/tls/server-ca.crt | cut -d' ' -f1)"
         echo "K10${ca_hash}::${raw}" ;;
    esac
    echo "(expires in $ttl; paste it at the node-join.sh prompt)" >&2
    ;;

  nettest)
    node="${2:?usage: node-admin.sh nettest NODE}"
    pod="net-test-$$"
    kubectl run "$pod" --image=nginx:alpine --restart=Never --overrides="$(cat <<EOF
{"spec":{"nodeSelector":{"kubernetes.io/hostname":"$node"},
 "tolerations":[{"key":"temporary","operator":"Exists","effect":"NoSchedule"}]}}
EOF
)"
    trap 'kubectl delete pod "$pod" --ignore-not-found --wait=false >/dev/null' EXIT
    kubectl wait --for=condition=Ready "pod/$pod" --timeout=120s
    ip="$(kubectl get pod "$pod" -o jsonpath='{.status.podIP}')"
    echo "pod IP on $node: $ip"
    code="$(curl -s -o /dev/null -m 5 -w '%{http_code}' "http://$ip" || true)"
    if [ "$code" = 200 ]; then echo "homelab → pod: OK (200)"; else echo "homelab → pod: FAILED ($code)"; fi
    if kubectl exec "$pod" -- nslookup kubernetes.default.svc.cluster.local >/dev/null 2>&1; then
      echo "pod → cluster DNS: OK"
    else
      echo "pod → cluster DNS: FAILED"
    fi
    ;;

  remove)
    remove_node "${2:?usage: node-admin.sh remove NODE}"
    ;;

  prune-stale)
    stale="$(kubectl get nodes -l homelab/node-kind=temporary \
      -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' \
      | awk '$2 != "True" {print $1}')"
    [ -n "$stale" ] || { echo "no stale temporary nodes"; exit 0; }
    for n in $stale; do echo "removing $n"; remove_node "$n"; done
    ;;

  *)
    sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'
    exit 1
    ;;
esac
