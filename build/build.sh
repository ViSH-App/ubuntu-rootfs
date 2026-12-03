#!/usr/bin/env bash
# Build a portable Ubuntu rootfs tarball and (for default target) its matching
# signed AOT APT repository.
# Same entrypoint is used locally and in CI.
#
# Required: docker (with QEMU/binfmt for the target arch).
# Output:   dist/<OUT_NAME>, dist/<OUT_NAME>.sha256, dist/aot-repo/ (default)
set -euo pipefail

ROOTFS_TARGET="${ROOTFS_TARGET:-default}"
case "$ROOTFS_TARGET" in
  default|minimal) ;;
  *) echo "unsupported ROOTFS_TARGET: $ROOTFS_TARGET" >&2; exit 1 ;;
esac

ARCH="${ARCH:-aarch64}"
UBUNTU_VERSION="${UBUNTU_VERSION:-26.04}"
# Point release of the ubuntu-base tarball published under
# https://cdimage.ubuntu.com/ubuntu-base/releases/$UBUNTU_VERSION/release/
UBUNTU_BASE_VERSION="${UBUNTU_BASE_VERSION:-26.04.1}"
AOT_SNAPSHOT_TAG="${AOT_SNAPSHOT_TAG:-v${UBUNTU_VERSION}-$(date -u +%Y%m%d-%H%M%S)}"
AOT_REPO_BASE_URL="${AOT_REPO_BASE_URL:-https://repo.vishapp.dev/ubuntu-aot}"

case "$ARCH" in
  aarch64) DOCKER_PLATFORM="linux/arm64"; DEB_ARCH="arm64" ;;
  *) echo "unsupported ARCH: $ARCH (only aarch64 is wired up today)" >&2; exit 1 ;;
esac

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$REPO_ROOT/dist"
SUFFIX=""
[ "$ROOTFS_TARGET" != minimal ] || SUFFIX="-minimal"
OUT_NAME="ubuntu-${ARCH}${SUFFIX}-rootfs.tar.gz"
OUT_NAME_ZSTD="ubuntu-${ARCH}${SUFFIX}-rootfs.tar.zst"
MANIFEST_NAME="ubuntu-${ARCH}${SUFFIX}-rootfs.manifest.json"

mkdir -p "$DIST_DIR"
rm -rf \
  "$DIST_DIR/$OUT_NAME" "$DIST_DIR/$OUT_NAME.sha256" \
  "$DIST_DIR/$OUT_NAME_ZSTD" "$DIST_DIR/$OUT_NAME_ZSTD.sha256" \
  "$DIST_DIR/$MANIFEST_NAME" "$DIST_DIR/$MANIFEST_NAME.sha256" \
  "$DIST_DIR/aot-repo"

# Optional GPG private key for signing InRelease / Release.gpg.
KEY_TMP=""
DOCKER_KEY_ARGS=()
cleanup() {
  if [ -n "$KEY_TMP" ]; then
    rm -rf "$KEY_TMP"
  fi
}
trap cleanup EXIT

if [ -n "${UBUNTU_REPO_GPG_KEY_FILE:-}" ]; then
  DOCKER_KEY_ARGS=(-v "${UBUNTU_REPO_GPG_KEY_FILE}:/run/secrets/vish-aot-gpg.asc:ro")
elif [ -n "${UBUNTU_REPO_GPG_KEY:-}" ]; then
  KEY_TMP="$(mktemp -d)"
  chmod 700 "$KEY_TMP"
  printf '%s\n' "$UBUNTU_REPO_GPG_KEY" > "$KEY_TMP/vish-aot-gpg.asc"
  chmod 600 "$KEY_TMP/vish-aot-gpg.asc"
  DOCKER_KEY_ARGS=(-v "$KEY_TMP/vish-aot-gpg.asc:/run/secrets/vish-aot-gpg.asc:ro")
fi

echo ">> Building $OUT_NAME, $OUT_NAME_ZSTD (ubuntu-base $UBUNTU_BASE_VERSION, $ARCH on $DOCKER_PLATFORM, tag $AOT_SNAPSHOT_TAG)"

docker run --rm --platform "$DOCKER_PLATFORM" \
  -v "$REPO_ROOT/build:/build:ro" \
  -v "$DIST_DIR:/out" \
  "${DOCKER_KEY_ARGS[@]}" \
  -e UBUNTU_VERSION="$UBUNTU_VERSION" \
  -e UBUNTU_BASE_VERSION="$UBUNTU_BASE_VERSION" \
  -e ROOTFS_TARGET="$ROOTFS_TARGET" \
  -e ARCH="$ARCH" \
  -e DEB_ARCH="$DEB_ARCH" \
  -e OUT_NAME="$OUT_NAME" \
  -e OUT_NAME_ZSTD="$OUT_NAME_ZSTD" \
  -e AOT_SNAPSHOT_TAG="$AOT_SNAPSHOT_TAG" \
  -e AOT_REPO_BASE_URL="$AOT_REPO_BASE_URL" \
  "ubuntu:${UBUNTU_VERSION}" \
  /build/inside.sh

cd "$DIST_DIR"
if command -v sha256sum >/dev/null 2>&1; then
  SHA=sha256sum
else
  SHA="shasum -a 256"
fi
for f in "$OUT_NAME" "$OUT_NAME_ZSTD"; do
  $SHA "$f" > "$f.sha256"
done

if [ "$ROOTFS_TARGET" = minimal ]; then
  test -s "$MANIFEST_NAME"
  $SHA "$MANIFEST_NAME" > "$MANIFEST_NAME.sha256"
fi

echo ">> Done"
ls -lah "$DIST_DIR/$OUT_NAME" "$DIST_DIR/$OUT_NAME.sha256" \
        "$DIST_DIR/$OUT_NAME_ZSTD" "$DIST_DIR/$OUT_NAME_ZSTD.sha256"
cat "$DIST_DIR/$OUT_NAME.sha256" "$DIST_DIR/$OUT_NAME_ZSTD.sha256"
