#!/bin/bash
# Fetches the upstream Mario 64 MR repository (which provides the native game bridge, the sm64ex patches and
# the ROM/asset tooling this port builds on) into third_party/mario64mr at the revision pinned in UPSTREAM.md.
# The checkout is used read-only; nothing in it is modified.
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
URL="https://github.com/lucas-martinic/mario64mr.git"
REV="8b99dceda24e0d3d53be3bdebee608d79d82fe24"   # v1.4, keep in sync with UPSTREAM.md
DEST="$REPO_ROOT/third_party/mario64mr"

if [ -d "$DEST/.git" ]; then
    echo "== Updating $DEST to $REV"
    git -C "$DEST" fetch --quiet origin
else
    echo "== Cloning $URL into $DEST"
    mkdir -p "$(dirname "$DEST")"
    git clone --quiet "$URL" "$DEST"
fi
git -C "$DEST" -c advice.detachedHead=false checkout --quiet "$REV"
echo "== mario64mr at $(git -C "$DEST" rev-parse --short HEAD)"
