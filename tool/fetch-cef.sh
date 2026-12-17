#!/bin/zsh
#
#
#
#
#
# External builds use a single pinned Magnetite SDK and runtime per CPU.
set -euo pipefail

ROOT="${0:A:h:h}"
VENDOR="$ROOT/app/Vendor/cef"
CACHE="${TEXO_CEF_DOWNLOAD_CACHE:-$HOME/Library/Caches/texo}"

MAC_ARCH="${TEXO_MAC_ARCH:-$(uname -m)}"
case "$MAC_ARCH" in
  arm64) CEF_PLATFORM=macosarm64; PROJECT_ARCH=arm64 ;;
  x86_64) CEF_PLATFORM=macosx64; PROJECT_ARCH=x86_64 ;;
  *) echo "不支持的 Mac 架构：$MAC_ARCH" >&2; exit 1 ;;
esac
EDITION=$(python3 "$ROOT/tool/edition.py" --field edition)
pins=$(python3 "$ROOT/tool/cef_cache.py" magnetite "$MAC_ARCH")
read -r RELEASE CEF_VERSION SDK_SHA256 <<< "$pins"
[[ "${#SDK_SHA256}" == 64 ]] || { echo "Missing Magnetite archive digest" >&2; exit 1; }
BASE_URL="https://github.com/magnetite-browser/magnetite-cef/releases/download/$RELEASE"
RUNTIME_FLAVOR="codecs-$SDK_SHA256"
CEF_NAME="cef_binary_${CEF_VERSION}_${CEF_PLATFORM}_minimal"
CEF_URL="$BASE_URL/${CEF_NAME}.tar.bz2"
CEF_URL="${CEF_URL//+/%2B}"

FORCE=0
[[ "${1:-}" == "--force" ]] && FORCE=1

# Local Vendor reuse must respect the same wrapper inputs as the shared cache.
WRAPPER_BUILD="${TEXO_EDITION:-external}:$(shasum -a 256 "${0:A}" | awk '{print $1}')"

# External builds restore only byte-verified products, never loose Vendor files.
if [[ "$EDITION" == internal && $FORCE == 0 && -f "$VENDOR/cef-version.txt" && "$(cat "$VENDOR/cef-version.txt")" == "$CEF_VERSION" \
      && -f "$VENDOR/cef-arch.txt" && "$(cat "$VENDOR/cef-arch.txt")" == "$MAC_ARCH" \
      && -f "$VENDOR/cef-runtime.txt" && "$(cat "$VENDOR/cef-runtime.txt")" == "$RUNTIME_FLAVOR" \
      && -f "$VENDOR/cef-wrapper.txt" && "$(cat "$VENDOR/cef-wrapper.txt")" == "$WRAPPER_BUILD" \
      && -f "$VENDOR/build/libcef_dll_wrapper/libcef_dll_wrapper.a" ]]; then
  echo "[+] CEF $CEF_VERSION 已就绪：$VENDOR"
  python3 "$ROOT/tool/cef_cache.py" store "$MAC_ARCH" "$CEF_VERSION" "$RUNTIME_FLAVOR" "$VENDOR"
  exit 0
fi

# Stage cache hits and fresh builds on the destination volume. After a successful
# swap only the previous SDK remains in the staging directory.
if [[ "$EDITION" == external ]]; then
  mkdir -p "${VENDOR:h}"
  stage=$(mktemp -d "$VENDOR.tmp.XXXXXX")
  part=""
  trap 'rm -rf "$stage"; if [[ -n "$part" ]]; then rm -f "$part"; fi' EXIT
  VENDOR="$stage/cef"
fi

if [[ $FORCE == 0 ]] && python3 "$ROOT/tool/cef_cache.py" restore "$MAC_ARCH" "$CEF_VERSION" "$RUNTIME_FLAVOR" "$VENDOR"; then
  if [[ "$EDITION" == external ]]; then
    python3 "$ROOT/tool/cef_cache.py" install-sdk "$MAC_ARCH" "$VENDOR"
  fi
  exit 0
fi

for tool in cmake ninja; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "[-] 没有 $tool，先 brew install cmake ninja"
    exit 1
  fi
done

mkdir -p "$CACHE"
TARBALL="$CACHE/${CEF_NAME}.tar.bz2"
verify_archive() {
  if [[ -n "$SDK_SHA256" && "$(shasum -a 256 "$1" | awk '{print $1}')" != "$SDK_SHA256" ]]; then
    echo "[-] CEF SDK SHA-256 mismatch: $1" >&2
    exit 1
  fi
}
if [[ $FORCE == 1 || ! -f "$TARBALL" ]]; then
  echo "[+] CEF $CEF_VERSION ($MAC_ARCH)"
  part=$(mktemp "$TARBALL.part.XXXXXX")
  if [[ "$EDITION" == internal ]]; then
    trap 'rm -f "$part"' EXIT
  fi
  curl -fL --progress-bar -o "$part" "$CEF_URL"
  verify_archive "$part"
  mv "$part" "$TARBALL"
else
  verify_archive "$TARBALL"
fi

echo "[+] 解压到 $VENDOR"
if [[ "$EDITION" == external ]]; then
  tar xjf "$TARBALL" -C "$stage"
  # Count dotfiles too, before mv can treat an extra cef directory as its destination.
  entries=("$stage"/*(DN))
  if (( ${#entries} != 1 )) || [[ "${entries[1]}" != "$stage/$CEF_NAME" || ! -d "${entries[1]}" || -L "${entries[1]}" ]]; then
    echo "Unexpected CEF archive layout" >&2
    exit 1
  fi
  mv "$stage/$CEF_NAME" "$VENDOR"
  python3 "$ROOT/tool/cef_cache.py" check-inputs "$MAC_ARCH" "$VENDOR"
else
  mkdir -p "${VENDOR:h}"
  unpack=$(mktemp -d "$VENDOR.tmp.XXXXXX")
  trap 'rm -rf "$unpack"' EXIT
  tar xjf "$TARBALL" -C "$unpack"
  [[ -d "$unpack/$CEF_NAME" ]] || exit 1
  rm -rf "$VENDOR"
  mv "$unpack/$CEF_NAME" "$VENDOR"
  rmdir "$unpack"
  trap - EXIT
fi

echo "[+] 编译 libcef_dll_wrapper"
mkdir -p "$VENDOR/build"
(
  cd "$VENDOR/build"
  # CEF sets its own CMake flags. Add the map at project scope for __FILE__.
  wrapper_options=()
  if [[ "${TEXO_EDITION:-external}" == external ]]; then
    printf '%s\n' 'add_compile_options("-ffile-prefix-map=${CMAKE_SOURCE_DIR}=/texo-src/app/Vendor/cef")' > texo-paths.cmake
    wrapper_options+=("-DCMAKE_PROJECT_INCLUDE=$PWD/texo-paths.cmake")
  fi
  cmake -G Ninja \
    "${wrapper_options[@]}" \
    -DCMAKE_C_COMPILER=/usr/bin/cc -DCMAKE_CXX_COMPILER=/usr/bin/c++ \
    -DPROJECT_ARCH="$PROJECT_ARCH" -DCMAKE_OSX_ARCHITECTURES="$MAC_ARCH" -DCMAKE_BUILD_TYPE=Release \
    -DUSE_SANDBOX=On -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 .. >/dev/null
  ninja libcef_dll_wrapper | tail -1
)
if [[ "$EDITION" == external ]]; then
  # Only the static library is relocatable. Discard the path-bound CMake/Ninja tree.
  mv "$VENDOR/build" "$stage/build"
  mkdir -p "$VENDOR/build/libcef_dll_wrapper"
  mv "$stage/build/libcef_dll_wrapper/libcef_dll_wrapper.a" "$VENDOR/build/libcef_dll_wrapper/"
fi

echo "$CEF_VERSION" > "$VENDOR/cef-version.txt"
echo "$MAC_ARCH" > "$VENDOR/cef-arch.txt"
echo "$RUNTIME_FLAVOR" > "$VENDOR/cef-runtime.txt"
echo "$WRAPPER_BUILD" > "$VENDOR/cef-wrapper.txt"
if [[ "$EDITION" == external ]]; then
  python3 "$ROOT/tool/cef_cache.py" install-sdk "$MAC_ARCH" "$VENDOR"
  VENDOR="$ROOT/app/Vendor/cef"
fi
python3 "$ROOT/tool/cef_cache.py" store "$MAC_ARCH" "$CEF_VERSION" "$RUNTIME_FLAVOR" "$VENDOR"
echo "[+] CEF $CEF_VERSION 就绪：$VENDOR"
