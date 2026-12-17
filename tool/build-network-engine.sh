#!/bin/sh
# Fixed upstream engine, bundled inside Texo; never uses an installed Tailscale app.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
OUT=${1:?请给出输出目录}
TARGET=${2:?请给出 Rust 目标}
case "$OUT" in /*) ;; *) echo '输出目录必须为绝对路径' >&2; exit 1;; esac
case "$TARGET" in
 aarch64-apple-darwin) platform=darwin; arch=arm64;;
 x86_64-apple-darwin) platform=darwin; arch=amd64;;
 aarch64-unknown-linux-*) platform=linux; arch=arm64;;
 x86_64-unknown-linux-*) platform=linux; arch=amd64;;
 *) echo "虚拟网络不支持目标：$TARGET" >&2; exit 1;;
esac
if python3 "$ROOT/tool/build_cache.py" restore network "$TARGET" "$OUT"; then exit 0; fi
CACHE="$ROOT/.build-network"
if [ "${TEXO_PRUNE_NETWORK_BUILD_CACHE:-1}" = 1 ]; then rm -rf "$CACHE/build"; fi
SOURCE="$CACHE/upstream"
VERSION=1.104.1
COMMIT=9a522a9786c97eb7910c01ccb7bd66557b04c910
python3 - "$ROOT/network/engine.json" "$VERSION" "$COMMIT" <<'CHECK'
import json,sys
m=json.load(open(sys.argv[1]))
assert m['version']==sys.argv[2] and m['commit']==sys.argv[3] and m['go']=='go1.27.1', 'network dependency metadata mismatch'
CHECK
mkdir -p "$CACHE" "$OUT"
if [ ! -d "$SOURCE/.git" ]; then git clone --depth 1 --branch "v$VERSION" https://github.com/tailscale/tailscale.git "$SOURCE"; fi
[ "$(git -C "$SOURCE" rev-parse HEAD)" = "$COMMIT" ] || { echo '组网引擎基线不符' >&2; exit 1; }
[ -z "$(git -C "$SOURCE" status --porcelain)" ] || { echo '组网引擎源码被修改' >&2; exit 1; }
# Go validates module downloads and keys compiled packages by their inputs.
# The workspace owns those reusable caches. The overlay and checkout stay local.
SHARED_CACHE_ROOT="${TEXO_BUILD_SHARED_CACHE_ROOT:-${PROTON_BUILD_SHARED_CACHE_ROOT:-}}"
if [ -n "$SHARED_CACHE_ROOT" ] && [ "${TEXO_BUILD_CACHE:-1}" != 0 ]; then
  GO_SHARED="$SHARED_CACHE_ROOT/workspace-v1/downloads/go"
  GOMODCACHE="${GOMODCACHE:-$GO_SHARED/mod}"
  GOCACHE="${GOCACHE:-$GO_SHARED/go1.27.1}"
else
  GOMODCACHE="$CACHE/mod"
  GOCACHE="$CACHE/build"
fi
export GOENV=off GOTOOLCHAIN=go1.27.1 GOMODCACHE GOCACHE GOPATH="$CACHE/go" CGO_ENABLED=0
export GOOS="$platform" GOARCH="$arch"
python3 "$ROOT/tool/prepare-network-overlay.py" "$SOURCE" "$CACHE/overlay"
# This module cache belongs to the disposable release tree. Go otherwise makes
# module directories read-only, preventing release.sh from removing the tree.
export GOFLAGS="-modcacherw -overlay=$CACHE/overlay/overlay.json"
cd "$SOURCE"
sh build_dist.sh --box --strip -o "$OUT/texo-netd" ./cmd/tailscaled
python3 "$ROOT/tool/network-licenses.py" "$SOURCE" "$OUT/texo-network-licenses.tar.gz"
python3 "$ROOT/tool/build_cache.py" store network "$TARGET" "$OUT"
if [ "${TEXO_PRUNE_NETWORK_BUILD_CACHE:-1}" = 1 ]; then rm -rf "$CACHE/build"; fi
