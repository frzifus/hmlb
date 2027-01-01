#!/usr/bin/env bash
# Run a worldserver console command via SOAP — one-liner GM/boost helper.
#
#   clusters/homelab/apps/forever/scripts/soap.sh ".shop boost Frzifus 6"
#   clusters/homelab/apps/forever/scripts/soap.sh ".learn 6603"
#   clusters/homelab/apps/forever/scripts/soap.sh ".tele goldshire"
#
# Spin-up: starts a scratch pod on worker2 (needs pwsh from the forever image,
# talks to world:7878 from inside the cluster). Teardown: --down.
set -euo pipefail
NS=forever
POD=gm-cmd
CMD=${1:?. "usage: soap.sh <command>"}; shift || true

start_pod() {
    kubectl -n "$NS" get pod "$POD" >/dev/null 2>&1 && return 0
    kubectl -n "$NS" apply -f - <<'YAML'
apiVersion: v1
kind: Pod
metadata:
  name: gm-cmd
  namespace: forever
spec:
  restartPolicy: Never
  nodeName: worker2
  securityContext:
    runAsNonRoot: true
    runAsUser: 10001
    runAsGroup: 10001
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: soap
      image: ghcr.io/frzifus/forever:2026.12.8
      command: ["sh", "-c", "sleep 600"]
      securityContext:
        allowPrivilegeEscalation: false
        capabilities:
          drop: ["ALL"]
YAML
    kubectl -n "$NS" wait --for=condition=Ready pod/"$POD" --timeout=60s >/dev/null
    # upload the SOAP client (pwsh one-shot HTTP over raw TCP)
    kubectl -n "$NS" exec "$POD" -- sh -c 'true' >/dev/null
    kubectl -n "$NS" cp "$(dirname "$0")/soap.ps1" "$POD":/tmp/soap.ps1
}

if [ "${1:-}" = "--down" ]; then
    kubectl -n "$NS" delete pod "$POD" --force --grace-period=0 || true
    exit 0
fi

start_pod
kubectl -n "$NS" exec "$POD" -- sh -c \
  "LD_LIBRARY_PATH='' /opt/forever/tools/pwsh/pwsh -NoProfile -File /tmp/soap.ps1 -cmd '$CMD'"
