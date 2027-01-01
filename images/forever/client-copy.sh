#!/usr/bin/env bash
# Copy the local WoW Forever client folder into the `client` PVC of the forever namespace.
#
# Usage: ./client-copy.sh "/path/to/World of Warcraft" [namespace]
#
# Requires: the forever manifests already applied (kubectl apply -k clusters/homelab/apps/forever)
# and kubectl pointing at the cluster. The PVC `client` (60Gi) is part of client-data-job.yaml.
set -euo pipefail

SRC="${1:?usage: client-copy.sh /path/to/World of Warcraft [namespace]}"
NS="${2:-forever}"

if [ ! -f "$SRC/.build.info" ]; then
    echo "ERROR: $SRC is not a WoW client folder (no .build.info at its root)." >&2
    exit 1
fi

# helper pod with the PVC mounted; sleeps so kubectl cp can stream into it
cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: client-drop
  namespace: $NS
  labels:
    app: client-drop
spec:
  restartPolicy: Never
  containers:
    - name: holder
      image: docker.io/library/alpine:3.25
      command: ["/bin/sh", "-c", "sleep 86400"]
      volumeMounts:
        - name: client
          mountPath: /mnt
  volumes:
    - name: client
      persistentVolumeClaim:
        claimName: client
EOF

if ! kubectl -n "$NS" wait --for=condition=Ready pod/client-drop --timeout=180s; then
    echo "ERROR: client-drop pod did not become ready" >&2
    exit 1
fi

echo "copying $SRC -> PVC client ..."
kubectl -n "$NS" cp "$SRC/." client-drop:/mnt/

kubectl -n "$NS" exec client-drop -- sh -c 'test -f /mnt/.build.info && echo "PVC OK: .build.info present"; ls /mnt | head'
kubectl -n "$NS" delete pod client-drop --grace-period=0 --force
echo "done. Now run the client-data Job (README step 4)."
