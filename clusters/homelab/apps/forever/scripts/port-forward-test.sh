#!/usr/bin/env bash
# Forever server port-forward smoke test.
#
# Starts kubectl port-forwards for Battle.net (1119 TLS), launcher REST (8081)
# and the game port (8085) on 127.0.0.1, prints the /etc/hosts lines to paste
# (needs sudo — you edit the file yourself), verifies the tunnel with real TCP
# probes, and keeps running until you Ctrl-C.
#
# Usage:  scripts/port-forward-test.sh
# Stop:   Ctrl-C   (forwards die; hosts lines you remove yourself)
set -euo pipefail

NS=forever
PIDS=()

cleanup() {
    echo
    echo "stopping port-forwards ..."
    for pid in "${PIDS[@]:-}"; do kill "$pid" 2>/dev/null || true; done
    wait 2>/dev/null || true
    echo "done. remember: /etc/hosts entries STAY — remove them when you go back to Envoy routing:"
    echo "  127.0.0.1 battlenet.klimlive.de"
    echo "  127.0.0.1 trinity.actual.battle.net"
}
trap cleanup EXIT

# 0. preconditions
command -v kubectl >/dev/null || { echo "kubectl not found" >&2; exit 1; }
for pod in bnetserver-0 worldserver-0; do
    kubectl -n "$NS" wait --for=condition=Ready "pod/$pod" --timeout=15s >/dev/null \
        || { echo "pod $pod not ready — check 'kubectl -n $NS get pods'" >&2; exit 1; }
done

# 1. start forwards (kubectl picks free local ports if you add --pause=false? no —
#    fixed local ports match the hosts override, so fail loudly if taken)
start_fwd() {
    local name="$1" svc="$2" port="$3"
    kubectl -n "$NS" port-forward "svc/$svc" "$port:$port" --address 127.0.0.1 >/tmp/fwd-"$name".log 2>&1 &
    PIDS+=($!)
    sleep 2
    if ! kill -0 "$!" 2>/dev/null; then
        echo "forward for :$port failed:" >&2; cat /tmp/fwd-"$name".log >&2; exit 1
    fi
    echo "  localhost:${port} -> ${svc}/${port}   (pid $!)"
}

echo "starting port-forwards:"
start_fwd bnet  bnet 1119
start_fwd rest  bnet 8081
start_fwd game  world 8085

# 2. hosts lines to paste
echo
cat <<'EOF'
────────────────────────────────────────────────────────────────
now edit /etc/hosts (sudo needed) and add these two lines:

  127.0.0.1  battlenet.klimlive.de
  127.0.0.1  trinity.actual.battle.net

e.g.:  echo "127.0.0.1 battlenet.klimlive.de"      | sudo tee -a /etc/hosts
       echo "127.0.0.1 trinity.actual.battle.net"  | sudo tee -a /etc/hosts

then launch the game and log in. CA import on this machine (once):
  run ca-export (see ACCOUNTS-CLIENT.md §2) →
  sudo cp ca.pem /etc/pki/ca-trust/source/anchors/forever-root-ca.crt
  sudo update-ca-trust
────────────────────────────────────────────────────────────────
EOF

# 3. self-verify the tunnel (TCP probes, no TLS names involved)
echo "verifying forwards ..."

probe() { # probe <port> <label>
    local port="$1" label="$2"
    for _ in 1 2 3 4 5; do
        if timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/$port" 2>/dev/null; then
            echo "  OK  127.0.0.1:${port} — ${label}"
            return 0
        fi
        sleep 1
    done
    echo "  FAIL 127.0.0.1:${port} — ${label} (kubectl forward dead? check /tmp/fwd-*.log)" >&2
    return 1
}
probe 1119 "Battle.net login TLS"
probe 8081 "launcher REST"
probe 8085 "worldserver game"

echo
echo "all forwards up. watching: (Ctrl-C to stop; game traffic flows as long as this runs)"
kubectl -n "$NS" logs -f bnetserver-0 --tail=0 2>/dev/null |
  while IFS= read -r line; do
      echo "[bnet] $line"
  done
