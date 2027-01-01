#!/usr/bin/env bash
# Opens the Windows Certificate Manager inside the WoW Forever Proton prefix
# (Steam Flatpak), so the forever root CA can be imported.
#
# MUST run:  bash import-ca-into-prefix.sh
# (it spawns the flatpak env itself — the window stays open until you close it)
#
# In the manager:
#   Trusted Root Certification Authorities → All Tasks → Import…
#   → C:\tmp_ca\forever-ca.pem → Finish
set -euo pipefail

STEAM_ROOT="/var/home/frzifus/.var/app/com.valvesoftware.Steam/.local/share/Steam"
PFX="${STEAM_ROOT}/steamapps/compatdata/3312904704/pfx"
P5="${STEAM_ROOT}/steamapps/common/Proton - Experimental"

# CA: fresh export from the cluster if copy is missing
if [ ! -s /tmp/forever-ca.pem ]; then
    echo "CA not in /tmp — exporting from cluster (needs kubectl) ..."
    POD="ca-export-$RANDOM"
    kubectl -n forever run "$POD" --restart=Never --image=ghcr.io/frzifus/forever:2026.12.6 \
      --overrides='{"spec":{"securityContext":{"runAsNonRoot":true,"seccompProfile":{"type":"RuntimeDefault"}},"nodeName":"worker2","containers":[{"name":"e","image":"ghcr.io/frzifus/forever:2026.12.6","securityContext":{"allowPrivilegeEscalation":false,"runAsUser":10001,"runAsGroup":10001,"capabilities":{"drop":["ALL"]}},"command":["sh","-c","sleep 90"],"volumeMounts":[{"name":"c","mountPath":"/certs","readOnly":true}],"resources":{"requests":{"cpu":"10m","memory":"8Mi"}}}],"volumes":[{"name":"c","persistentVolumeClaim":{"claimName":"certs"}}]}}' >/dev/null
    sleep 25
    kubectl -n forever exec "$POD" -- cat /certs/ca.pem > /tmp/forever-ca.pem
    kubectl -n forever delete pod "$POD" --force --grace-period=0 >/dev/null 2>&1 || true
fi

# stage into the prefix (readable inside the wine dialog as C:\tmp_ca\forever-ca.pem)
mkdir -p "$PFX/drive_c/tmp_ca"
cp /tmp/forever-ca.pem "$PFX/drive_c/tmp_ca/forever-ca.pem"
echo "staged: C:\\tmp_ca\\forever-ca.pem"

exec flatpak run --command=bash com.valvesoftware.Steam -c "
export WINEPREFIX='$PFX'
WINE='$P5/files/bin/wine'
echo '→ Certificate window opens. Path inside: C:\\\\tmp_ca\\\\forever-ca.pem'
echo '→ Trusted Root Certification Authorities → All Tasks → Import… → pick the file'
exec \"\$WINE\" control /name=Microsoft.Certificates
"
