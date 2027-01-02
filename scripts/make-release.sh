#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
#
# make-release.sh -- build the slim rcraid release package.
#
# Usage: scripts/make-release.sh <tag> <output-dir>
#
# The package carries only what rcraid-update needs on a live system: the
# module sources, dkms.conf, the signing helper, the boot-safety checker and
# the initramfs hooks.  Documentation, install-time-only scripts, tests and
# reverse-engineering artifacts are left out.  SHA256SUMS is written next to
# the tarball; rcraid-update checks it before extracting the package.

set -euo pipefail

TAG="${1:-}"
OUT="${2:-}"
if [ -z "$TAG" ] || [ -z "$OUT" ]; then
    echo "usage: $0 <tag> <output-dir>" >&2
    exit 1
fi
case "$TAG" in
    *[!A-Za-z0-9._-]*)
        echo "ERROR: invalid tag: $TAG" >&2
        exit 1
        ;;
esac

SRC="$(cd "$(dirname "$0")/.." && pwd)"
NAME="rcraid-${TAG}"

mkdir -p "$OUT"
STAGE_ROOT="$(mktemp -d)"
trap 'rm -rf "$STAGE_ROOT"' EXIT
STAGE="$STAGE_ROOT/$NAME"
mkdir -p "$STAGE/src" "$STAGE/scripts/lib"
mkdir -p "$STAGE/packaging/initramfs-tools/hooks"
mkdir -p "$STAGE/packaging/dracut/95rcraid"

cp "$SRC/Makefile" "$SRC/dkms.conf" "$SRC/LICENSE" "$STAGE/"
if [ -f "$SRC/docs/VERSION" ]; then
    cp "$SRC/docs/VERSION" "$STAGE/VERSION"
elif [ -f "$SRC/VERSION" ]; then
    cp "$SRC/VERSION" "$STAGE/VERSION"
fi
for f in "$SRC"/src/*.c "$SRC"/src/*.h; do
    [ -e "$f" ] || continue
    case "${f##*/}" in
        test_*) continue ;;
        stamp_meta_userspace.c) continue ;;
    esac
    cp "$f" "$STAGE/src/"
done
cp "$SRC/scripts/lib/secure-boot.sh" "$STAGE/scripts/lib/"
cp "$SRC/scripts/verify-boot-safety.sh" "$STAGE/scripts/"
cp "$SRC/packaging/initramfs-tools/hooks/rcraid" \
    "$STAGE/packaging/initramfs-tools/hooks/rcraid"
cp "$SRC/packaging/dracut/95rcraid/module-setup.sh" \
    "$STAGE/packaging/dracut/95rcraid/module-setup.sh"
cp "$SRC/rcraid-update.sh" "$STAGE/"

if rev="$(git -C "$SRC" describe --always --dirty 2>/dev/null)"; then
    printf '%s\n' "$rev" > "$STAGE/.rcraid_rev"
fi

tar -C "$STAGE_ROOT" -czf "$OUT/$NAME.tar.gz" "$NAME"
( cd "$OUT" && sha256sum "$NAME.tar.gz" > SHA256SUMS )
echo "built $OUT/$NAME.tar.gz"
