#!/usr/bin/env bash
# Build + push the bot-bridge sidecar image with two tags:
#   ghcr.io/frzifus/forever-bot-bridge:latest       (mutable, rolling)
#   ghcr.io/frzifus/forever-bot-bridge:YYYY.MM.<n>  (immutable build tags)
# BUILD=2027.1.0 ./images/forever/bot-bridge/build.sh   to force a specific build tag.
set -euo pipefail
cd "$(dirname "$0")"   # images/forever/bot-bridge (self-contained build context)
IMAGE_REPO=ghcr.io/frzifus/forever-bot-bridge
BUILD=${BUILD:-}

if [ -z "$BUILD" ]; then
    # derive the next in-month build number from the local tags of this repo
    MONTH=$(date +%Y.%m.)
    BUILD=$(podman images --format '{{.Tag}}' "$IMAGE_REPO" \
        | grep -E "^${MONTH//./\\.}[0-9]+$" | sed "s/^${MONTH//./\\.}//" | sort -n | tail -1)
    BUILD=${BUILD:-0}
    BUILD="${MONTH}$((BUILD + 1))"
fi

LATEST="$IMAGE_REPO:latest"
TAGGED="$IMAGE_REPO:$BUILD"

echo "building $LATEST and $TAGGED from Containerfile (context: images/forever/bot-bridge)"
podman build -t "$LATEST" -t "$TAGGED" -f Containerfile .

# ghcr.io auth: use the gh CLI's token (scopes include write:packages) — no long-lived PAT needed
if ! podman login --get-login ghcr.io >/dev/null 2>&1; then
    echo "not logged in to ghcr.io — logging in via gh CLI token..."
    gh auth token | podman login ghcr.io -u frzifus --password-stdin
fi
podman push "$LATEST"
podman push "$TAGGED"
echo "pushed: $LATEST, $TAGGED"
