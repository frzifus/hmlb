#!/usr/bin/env bash
# Injects the forever root CA directly into the Proton prefix's Windows
# certificate store — the registry hive Wine's crypt32 actually reads.
# No sudo, no GUI, no certutil stub. Idempotent.
set -euo pipefail

STEAM_ROOT="/var/home/frzifus/.var/app/com.valvesoftware.Steam/.local/share/Steam"
PFX="${STEAM_ROOT}/steamapps/compatdata/3312904704/pfx"
USER_REG="${PFX}/user.reg"

CERT_PEM="${1:-/tmp/forever-ca.pem}"

[ -s "$CERT_PEM" ] || { echo "CA file missing: $CERT_PEM" >&2; exit 1; }
SUBJECT=$(openssl x509 -in "$CERT_PEM" -noout -subject | sed 's/subject=//')
FPH=$(openssl x509 -in "$CERT_PEM" -noout -fingerprint -sha256 | sed 's/^.*=//' | tr -d ':')
echo "injecting: $SUBJECT (sha256 $FPH)"

# 1. Derive the CERT registry key, mirroring Windows CryptoAPI naming:
#    HKCU\Software\Microsoft\SystemCertificates\Root\Certificates\<thumbprint-sha1>
THUMB1_HEX=$(openssl x509 -in "$CERT_PEM" -noout -fingerprint -sha1 | sed 's/^.*=//' | tr -d ':')
KEY_PATH='Software\\Microsoft\\SystemCertificates\\Root\\Certificates\\'"${THUMB1_HEX,,}"
echo "registry key: HKCU\\${KEY_PATH//\\/\\\\}"

# 2. DER bytes as Wine's .reg hex string (little-endian dwords on 4-byte groups)
HEXSTR=$(openssl x509 -in "$CERT_PEM" -outform DER -out /dev/stdout 2>/dev/null | od -An -v -t x1 | tr -d ' \n')

# 3. Append/replace the block in user.reg (idempotent: strip previous block first)
python3 - "$USER_REG" "$KEY_PATH" "$HEXSTR" <<'PYEOF'
import sys, re
path, key, hexstr = sys.argv[1], sys.argv[2], sys.argv[3]
# clean old block for this key if present
pat = re.compile(r'\[' + re.escape(key) + r'\][^\[]*')
src = open(path, 'r', encoding='latin-1').read()
src = pat.sub('', src)
src = src.rstrip('\n') + '\n'
# wine .reg format: hex values with little-endian dword grouping
blob = bytes.fromhex(hexstr)
out = []
for i in range(0, len(blob), 4):
    chunk = blob[i:i+4]
    out.append(chunk[::-1].hex())
joined = ','.join(o for o in out)
src += f'[{key}]\n'
src += '"Blob"=hex:' + joined + '\n'
open(path, 'w', encoding='latin-1').write(src)
print(f"wrote {len(blob)} bytes of DER into {key} (Blob)")
PYEOF

echo "done. now fully close the launcher (wine taskmgr / right-click → exit) and start it again, then Log in."
