#!/bin/zsh
#
[ -n "${ZSH_VERSION:-}" ] || exec /bin/zsh "$0" "$@"
set -euo pipefail

ROOT="${0:A:h:h}"
if [[ "${TEXO_BUILD_CACHE:-1}" != 0 && -z "${TEXO_BUILD_CACHE_DIR:-}" ]]; then
  exec python3 "$ROOT/tool/build_cache.py" run -- "$0" "$@"
fi
BUILD="$ROOT/.build-app"
mkdir -p "$BUILD"
CORE_TARGET_DIR="${TEXO_CORE_TARGET_DIR:-$ROOT/target}"
AGENT_TARGET_DIR="${TEXO_AGENT_TARGET_DIR:-$ROOT/texo-agent/target}"

timed() {
  local title="$1" started=$SECONDS
  shift
  "$@"
  print -u2 "[build-time] $title: $((SECONDS - started))s"
}

build_rust() {
  local builder="$1" target="$2" kind="$3"
  local cache
  shift 3
  if [[ "$kind" == core ]]; then
    cache="$CORE_TARGET_DIR"
  else
    cache="$AGENT_TARGET_DIR"
  fi
  env -u HTTP_PROXY -u HTTPS_PROXY -u http_proxy -u https_proxy -u ALL_PROXY -u all_proxy \
    PATH="$ZIG_PREFIX/bin:$PATH" \
    python3 "$ROOT/tool/build_cache.py" rust-build "$kind" "$builder" "$target" "$cache" "$@"
}
export TEXO_MAC_ARCH="${TEXO_MAC_ARCH:-$(uname -m)}"
case "$TEXO_MAC_ARCH" in
  arm64) MAC_TARGET=aarch64-apple-darwin ;;
  x86_64) MAC_TARGET=x86_64-apple-darwin ;;
  *) echo "不支持的 Mac 架构：$TEXO_MAC_ARCH" >&2; exit 1 ;;
esac
export MACOSX_DEPLOYMENT_TARGET=14.4

#
#
if [[ "${TEXO_EDITION:-external}" == external && -z "${TEXO_AUTO_UPDATE_ENABLED:-}" ]]; then
  export TEXO_AUTO_UPDATE_ENABLED=0
fi
eval "$(python3 "$ROOT/tool/edition.py" --shell)"
WITH_CHROMIUM="${TEXO_WITH_CHROMIUM:-1}"
if [[ "$TEXO_EDITION" == external ]]; then
  python3 "$ROOT/tool/cef_cache.py" electron-option "$TEXO_MAC_ARCH" >/dev/null
fi
if [[ "$TEXO_EDITION" == external && ! -s "$ROOT/app/Resources/Magnetite-NOTICES.txt" ]]; then
  echo "Missing app/Resources/Magnetite-NOTICES.txt" >&2
  exit 1
fi
APP_VERSION=$(python3 "$ROOT/tool/edition.py" --mac-version)
APP_NAME="$TEXO_APP_NAME"
APP_DISPLAY_NAME="$TEXO_APP_DISPLAY_NAME"
BUNDLE_ID="$TEXO_BUNDLE_ID"
DEFAULT_HOME_NAME="$TEXO_DEFAULT_HOME_NAME"
APP="$BUILD/$TEXO_APP_BUNDLE_NAME"
ICON="$ROOT/app/Resources/$APP_NAME.icns"

#
SHA="${TEXO_BUILD_SHA:-$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)}"
BUSINESS_INPUT_SHA=$(python3 "$ROOT/tool/native_business_binding.py" digest --root "$ROOT")

# Rust uses the last commit affecting that component, allowing unchanged
# executables to be reused across UI-only commits. Its expected SHA is recorded
# separately in this bundle; broker handshakes continue to compare exact SHAs.
export TEXO_BUILD_SHA="$SHA"
VERSION_CODE="${TEXO_BUILD_VERSION_CODE:-$(git -C "$ROOT" show -s --format=%ct HEAD)}"
export TEXO_BUILD_VERSION_CODE="$VERSION_CODE"

if [[ -z "${ZIG_PREFIX:-}" ]]; then
  if command -v brew >/dev/null 2>&1; then
    brew_zig="$(brew --prefix zig@0.15 2>/dev/null || true)"
    if [[ -n "$brew_zig" && -x "$brew_zig/bin/zig" ]]; then
      ZIG_PREFIX="$brew_zig"
    fi
  fi
  if [[ -z "${ZIG_PREFIX:-}" ]]; then
    for candidate in /opt/homebrew/opt/zig@0.15 /usr/local/opt/zig@0.15; do
      if [[ -x "$candidate/bin/zig" ]]; then
        ZIG_PREFIX="$candidate"
        break
      fi
    done
  fi
  ZIG_PREFIX="${ZIG_PREFIX:-/opt/homebrew/opt/zig@0.15}"
fi
if [[ ! -x "$ZIG_PREFIX/bin/zig" ]]; then
  echo "[-] 找不到 $ZIG_PREFIX/bin/zig，先 brew install zig@0.15"
  exit 1
fi

#
#
GHOSTTY_CACHE_ROOT="${GHOSTTY_CACHE_ROOT:-$HOME/Library/Caches/texo}"
if [[ -z "${GHOSTTY_SOURCE_DIR:-}" ]]; then
  vt_build_rs=$(python3 - "$ROOT/Cargo.lock" "${CARGO_HOME:-$HOME/.cargo}" <<'PY'
import re, sys
from pathlib import Path

lock = Path(sys.argv[1])
cargo_home = Path(sys.argv[2])
if lock.is_file():
    text = lock.read_text(encoding='utf-8', errors='replace')
    match = re.search(r'\[\[package\]\]\s+name\s*=\s*"libghostty-vt-sys"\s+version\s*=\s*"([^"]+)"', text)
    if match:
        version = match.group(1)
        registry = cargo_home / 'registry' / 'src'
        if registry.is_dir():
            for src_dir in sorted(registry.iterdir()):
                candidate = src_dir / f'libghostty-vt-sys-{version}' / 'build.rs'
                if candidate.is_file():
                    print(candidate)
                    sys.exit(0)
PY
  )
  if [[ -z "$vt_build_rs" ]]; then
    vt_build_rs=$(cargo metadata --locked --format-version 1 --manifest-path "$ROOT/Cargo.toml" |
      python3 -c 'import json,sys; from pathlib import Path; p=next((p for p in json.load(sys.stdin)["packages"] if p["name"]=="libghostty-vt-sys"),None); print(Path(p["manifest_path"]).with_name("build.rs") if p else "")')
  fi
  if [[ -n "$vt_build_rs" ]]; then
    want=$(sed -n 's/.*GHOSTTY_COMMIT: &str = "\([0-9a-f]*\)".*/\1/p' "$vt_build_rs" | head -1)
    if [[ -n "$want" ]]; then
      cached="$GHOSTTY_CACHE_ROOT/ghostty-src-${want:0:8}"
      if [[ -f "$cached/build.zig" ]]; then
        echo "[+] Ghostty 源码用本机缓存：$cached"
        export GHOSTTY_SOURCE_DIR="$cached"
      else
        echo "[+] 缓存里没有 ${want:0:8}，拉一次存起来（下次就不用拉了）"
        mkdir -p "$GHOSTTY_CACHE_ROOT"
        rm -rf "$cached.tmp"
        if env -u HTTP_PROXY -u HTTPS_PROXY -u http_proxy -u https_proxy \
             -u ALL_PROXY -u all_proxy \
             git clone --quiet https://github.com/ghostty-org/ghostty.git "$cached.tmp" \
           && git -C "$cached.tmp" checkout --quiet "$want"; then
          mv "$cached.tmp" "$cached"
          export GHOSTTY_SOURCE_DIR="$cached"
          echo "[+] 已缓存到 $cached"
        else
          rm -rf "$cached.tmp"
          echo "[!] 预拉 Ghostty 源码失败，交给 cargo 自己再试一次"
        fi
      fi
    fi
  fi
fi

# Go's intermediate packages are large. Prepare the bundled network target
# before retaining Rust dependencies and Swift objects, then drop only this
# tree's disposable Go cache. Verified artifacts stay in the managed cache.
build_network() {
  timed "network $2" sh "$ROOT/tool/build-network-engine.sh" "$@"
}

CEF="$ROOT/app/Vendor/cef"

USE_PARALLEL=0
if [[ "${TEXO_PARALLEL_BUILD:-1}" != 0 ]]; then
  USE_PARALLEL=$(python3 -c 'import shutil,sys; print(1 if shutil.disk_usage(sys.argv[1]).free >= 3*1024**3 else 0)' "$ROOT" 2>/dev/null || echo 0)
fi

if [[ "$USE_PARALLEL" == 1 ]]; then
  PARALLEL_LOG_DIR=$(mktemp -d "${TMPDIR:-/tmp}/texo-build-app.XXXXXX")
  trap 'rm -rf "$PARALLEL_LOG_DIR"' EXIT
  export TEXO_BUILD_PROTECTED_TARGETS="$CORE_TARGET_DIR:$AGENT_TARGET_DIR"

  echo "[+] 阶段 1/2 并行构建（network / Rust agent / CEF / layout kernel）"
  (build_network "$ROOT/target/$MAC_TARGET/release" "$MAC_TARGET") > "$PARALLEL_LOG_DIR/network.log" 2>&1 &
  pid_network=$!
  (timed "Rust agent $MAC_TARGET" build_rust build "$MAC_TARGET" agent) > "$PARALLEL_LOG_DIR/agent.log" 2>&1 &
  pid_agent=$!
  (
    timed CEF "$ROOT/tool/fetch-cef.sh"
  ) > "$PARALLEL_LOG_DIR/cef.log" 2>&1 &
  pid_cef=$!
  (
    timed "Workspace domain kernel" python3 "$ROOT/tool/build-layout-kernel.py" --platform macos \
      --arch "$TEXO_MAC_ARCH" --output "$ROOT/app/Vendor/layout" --target-dir "$CORE_TARGET_DIR"
  ) > "$PARALLEL_LOG_DIR/layout.log" 2>&1 &
  pid_layout=$!

  rc_network=0; wait "$pid_network" || rc_network=$?
  rc_agent=0; wait "$pid_agent" || rc_agent=$?
  rc_cef=0; wait "$pid_cef" || rc_cef=$?
  rc_layout=0; wait "$pid_layout" || rc_layout=$?

  cat "$PARALLEL_LOG_DIR/network.log"
  cat "$PARALLEL_LOG_DIR/agent.log"
  cat "$PARALLEL_LOG_DIR/cef.log"
  cat "$PARALLEL_LOG_DIR/layout.log"
  (( rc_network == 0 && rc_agent == 0 && rc_cef == 0 && rc_layout == 0 )) || exit 1

  if [[ "${TEXO_PRUNE_NETWORK_BUILD_CACHE:-1}" == 1 && -d "$ROOT/.build-network" ]]; then
    find "$ROOT/.build-network" -type d -exec chmod u+w {} +
    rm -rf "$ROOT/.build-network"
  fi

  echo "[+] 阶段 2/2 并行构建（Rust core / Swift 壳）"
  (timed "Rust core $MAC_TARGET" build_rust build "$MAC_TARGET" core) > "$PARALLEL_LOG_DIR/core.log" 2>&1 &
  pid_core=$!
  (timed "Swift app + tests" python3 "$ROOT/tool/swift_build.py" --arch "$TEXO_MAC_ARCH" > "$PARALLEL_LOG_DIR/swift.out") 2> "$PARALLEL_LOG_DIR/swift.log" &
  pid_swift=$!

  rc_core=0; wait "$pid_core" || rc_core=$?
  rc_swift=0; wait "$pid_swift" || rc_swift=$?

  cat "$PARALLEL_LOG_DIR/core.log"
  cat "$PARALLEL_LOG_DIR/swift.log" >&2
  (( rc_core == 0 && rc_swift == 0 )) || exit 1
  SWIFT_BIN=$(<"$PARALLEL_LOG_DIR/swift.out")
else
  build_network "$ROOT/target/$MAC_TARGET/release" "$MAC_TARGET"

  if [[ "${TEXO_PRUNE_NETWORK_BUILD_CACHE:-1}" == 1 && -d "$ROOT/.build-network" ]]; then
    # Downloaded Go toolchains keep read-only directories even with -modcacherw.
    # Only this tree's directories need write permission for recursive removal.
    find "$ROOT/.build-network" -type d -exec chmod u+w {} +
    rm -rf "$ROOT/.build-network"
  fi

  echo "[+] 编译 Rust core"
  timed "Rust core $MAC_TARGET" build_rust build "$MAC_TARGET" core

  if [[ -n "${TEXO_BUILD_CACHE_LOCK_FD:-}" ]]; then
    python3 "$ROOT/tool/build_cache.py" prune-before TEXO_AGENT_TARGET_DIR
  fi

  echo "[+] 编译独立 texo agent"
  timed "Rust agent $MAC_TARGET" build_rust build "$MAC_TARGET" agent

  if [[ -n "${TEXO_BUILD_CACHE_LOCK_FD:-}" ]]; then
    python3 "$ROOT/tool/build_cache.py" prune-before TEXO_CORE_TARGET_DIR
  fi

  echo "[+] 准备 Chromium 内核（编译用）"
  timed CEF "$ROOT/tool/fetch-cef.sh"

  echo "[+] 编译 Swift 壳"
  timed "Workspace domain kernel" python3 "$ROOT/tool/build-layout-kernel.py" --platform macos \
    --arch "$TEXO_MAC_ARCH" --output "$ROOT/app/Vendor/layout" --target-dir "$CORE_TARGET_DIR"
  SWIFT_BIN=$(timed "Swift app + tests" python3 "$ROOT/tool/swift_build.py" --arch "$TEXO_MAC_ARCH")
fi

CORE_SHA=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["build"])' "$ROOT/target/$MAC_TARGET/release/texo-core-build.json")
AGENT_SHA=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["build"])' "$ROOT/texo-agent/target/$MAC_TARGET/release/texo-agent-build.json")

echo "[+] 组装 bundle"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

if [[ -f "$ICON" ]]; then
  cp "$ICON" "$APP/Contents/Resources/$APP_NAME.icns"
else
  echo "[-] 找不到图标 $ICON，跑 swift tool/make-icon.swift 生成"
fi

# Strip debug symbols only in the staged copies, before any bundle signing.
stage_swift_binary() {
  cp "$1" "$2"
  if [[ "$TEXO_EDITION" == external ]]; then
    /usr/bin/strip -S "$2"
  fi
}
stage_swift_binary "$SWIFT_BIN/TexoApp" "$APP/Contents/MacOS/TexoApp"
for bundle in "$SWIFT_BIN"/*.bundle; do
  if [[ -d "$bundle" ]]; then
    cp -R "$bundle" "$APP/Contents/Resources/$(basename "$bundle")"
  fi
done
CORE_BINARY=$(python3 "$ROOT/tool/rust_build.py" --binary-name core)
AGENT_BINARY=$(python3 "$ROOT/tool/rust_build.py" --binary-name agent)
cp "$ROOT/texo-agent/target/$MAC_TARGET/release/$AGENT_BINARY" "$APP/Contents/MacOS/$AGENT_BINARY"
for tool in "$CORE_BINARY" texo-netd; do
  cp "$ROOT/target/$MAC_TARGET/release/$tool" "$APP/Contents/MacOS/$tool"
done
cp "$ROOT/target/$MAC_TARGET/release/texo-network-licenses.tar.gz" "$APP/Contents/Resources/texo-network-licenses.tar.gz"
cp "$ROOT/app/Resources/Phosphor-LICENSE.txt" "$APP/Contents/Resources/Phosphor-LICENSE.txt"
if [[ -d "$ROOT/app/Resources/Localization" ]]; then
  for lproj in "$ROOT/app/Resources/Localization/"*.lproj; do
    [[ -d "$lproj" ]] || continue
    cp -R "$lproj" "$APP/Contents/Resources/$(basename "$lproj")"
  done
fi
# Render on the build host. The target CLI may have a different architecture.
CARGO_MANIFEST_DIR="$ROOT/crates/texo-agent-protocol" rustc --edition 2024 \
  "$ROOT/crates/texo-agent-protocol/build.rs" -o "$BUILD/render-texo-skill"
"$BUILD/render-texo-skill" "$APP/Contents/Resources/skills"

#
#
FRAMEWORKS="$APP/Contents/Frameworks"
mkdir -p "$FRAMEWORKS"
if [[ "$WITH_CHROMIUM" == "1" ]]; then
echo "[+] 带上 Chromium $(cat "$CEF/cef-version.txt")"
cp -ac "$CEF/Release/Chromium Embedded Framework.framework" \
  "$FRAMEWORKS/Chromium Embedded Framework.framework" 2>/dev/null || {
  rm -rf "$FRAMEWORKS/Chromium Embedded Framework.framework"
  ditto "$CEF/Release/Chromium Embedded Framework.framework" \
    "$FRAMEWORKS/Chromium Embedded Framework.framework"
}
cp "$CEF/cef-version.txt" "$APP/Contents/Resources/cef-version.txt"
cp "$CEF/cef-runtime.txt" "$APP/Contents/Resources/cef-runtime.txt"
cp "$CEF/LICENSE.txt" "$APP/Contents/Resources/CEF-LICENSE.txt"
cp "$CEF/CREDITS.html" "$APP/Contents/Resources/CEF-CREDITS.html"
if [[ "$TEXO_EDITION" == external ]]; then
  cp "$ROOT/app/Resources/Magnetite-NOTICES.txt" "$APP/Contents/Resources/"
fi
HELPER_BIN="$SWIFT_BIN/TexoHelper"
[[ -x "$HELPER_BIN" ]] || { echo "[-] 没编出 TexoHelper：$HELPER_BIN"; exit 1 }
for suffix in "" " (GPU)" " (Renderer)" " (Plugin)" " (Alerts)"; do
  name="Texo Helper$suffix"
  case "$suffix" in
    "") id_suffix="" ;;
    *) id_suffix=".$(echo "$suffix" | tr -d ' ()' | tr '[:upper:]' '[:lower:]')" ;;
  esac
  helper="$FRAMEWORKS/$name.app"
  mkdir -p "$helper/Contents/MacOS"
  stage_swift_binary "$HELPER_BIN" "$helper/Contents/MacOS/$name"
  cat > "$helper/Contents/Info.plist" <<HPLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>$name</string>
  <key>CFBundleDisplayName</key><string>$name</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID.helper$id_suffix</string>
  <key>CFBundleExecutable</key><string>$name</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$APP_VERSION</string>
  <key>CFBundleVersion</key><string>$SHA</string>
  <key>TexoVersionCode</key><integer>$VERSION_CODE</integer>
  <key>LSMinimumSystemVersion</key><string>14.4</string>
  <!-- Keep the helper process out of the Dock and the ⌘Tab switcher. -->
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
HPLIST
done
else
  echo "[-] 不再支持 TEXO_WITH_CHROMIUM=0（已移除 WebKit 内核）" >&2
  exit 1
fi


cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>$APP_DISPLAY_NAME</string>
  <key>CFBundleDisplayName</key><string>$APP_DISPLAY_NAME</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleExecutable</key><string>TexoApp</string>
  <key>CFBundleIconFile</key><string>$APP_NAME</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$APP_VERSION</string>
  <!-- The release recipe's verify() reads the build's Git SHA from this line. -->
  <key>CFBundleVersion</key><string>$SHA</string>
  <!-- The original text is Chinese. Set the development language to en so other system languages fall back to the English translation. -->
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key>
  <array>
    <string>en</string>
    <string>zh-Hans</string>
  </array>
  <key>TexoVersionCode</key><integer>$VERSION_CODE</integer>
  <key>TexoCoreBuildSHA</key><string>$CORE_SHA</string>
  <key>TexoNativeBusinessInputSHA</key><string>$BUSINESS_INPUT_SHA</string>
  <key>TexoAgentBuildSHA</key><string>$AGENT_SHA</string>
  <key>LSMinimumSystemVersion</key><string>14.4</string>
  <!-- Texo opens local and intranet HTTP services directly in the development workspace.
       Allow cleartext traffic only in embedded web content. ATS still protects URLSession and other app requests. -->
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsArbitraryLoadsInWebContent</key><true/>
  </dict>
  <!-- When a site requests a passkey and no platform authenticator is available (for example,
       if Touch ID is unconfigured), Chromium falls back to caBLE/hybrid. Scanning a QR code to use a phone’s passkey
       requires BLE, so CEF creates a CBCentralManager. Without this key, TCC terminates the entire
       process with SIGABRT. Restoring the login page on launch repeats the crash. All Bluetooth use here comes from CEF. -->
  <key>NSBluetoothAlwaysUsageDescription</key>
  <string>Texo uses Bluetooth to pair with your phone when a website requests a passkey sign-in.</string>
  <!-- This bundle must use its own TEXO_HOME.
       A nondefault bundle ID identifies a development build. Using the default root would expose
       production sessions in the development app and make it write to the production layout.json.
       When a development build is executed directly as a binary, LaunchServices may miss the running instance.
       Launching from Spotlight or via open can then start a second instance with no TEXO_HOME.
       The app checks this key at startup to prevent that. -->
  <key>TexoDefaultHomeName</key><string>$DEFAULT_HOME_NAME</string>
  <key>TexoEdition</key><string>$TEXO_EDITION</string>
  <key>TexoRequiresExplicitHome</key><$(if [[ "${TEXO_REQUIRES_EXPLICIT_HOME:-}" == "1" ]]; then echo true; elif [[ "$BUNDLE_ID" == "com.usetexo.app" || "$DEFAULT_HOME_NAME" != ".texo" ]]; then echo false; else echo true; fi)/>
  <!-- Sessions need to launch the user's shell and agents as child processes.
       Leave the app outside the sandbox because it would prevent those launches. -->
  <key>NSHighResolutionCapable</key><true/>
  <key>NSScreenCaptureUsageDescription</key>
  <string>Texo captures the screen to observe the desktop when you authorize an agent to control your Mac.</string>
  <key>NSInputMonitoringUsageDescription</key>
  <string>Texo monitors keyboard and mouse input to immediately return control to you while an agent is operating your Mac.</string>
  <!-- The app spawns Chromium helpers directly, bypassing LaunchServices. -->
  <key>LSSupportsAutomaticGraphicsSwitching</key><true/>
</dict>
PLIST
echo "</plist>" >> "$APP/Contents/Info.plist"
python3 "$ROOT/tool/configure-mac-endpoints.py" "$APP/Contents/Info.plist"

python3 "$ROOT/tool/check-mac-architecture.py" "$APP" "$TEXO_MAC_ARCH"
if [[ "$TEXO_EDITION" == external ]]; then
  python3 "$ROOT/tool/cef_cache.py" check-bundle "$TEXO_MAC_ARCH" "$APP"
fi

SIGN_IDENTITY="${TEXO_SIGN_IDENTITY:-}"
SIGN_IDENTITY="${SIGN_IDENTITY#"${SIGN_IDENTITY%%[![:space:]]*}"}"
SIGN_IDENTITY="${SIGN_IDENTITY%"${SIGN_IDENTITY##*[![:space:]]}"}"
SIGN_TARGET="-"
if [[ "${TEXO_BUILD_APP_ADHOC:-0}" != 1 && -n "$SIGN_IDENTITY" && "$SIGN_IDENTITY" != "-" ]]; then
  if [[ -f "$ROOT/tool/texo_dist.py" ]]; then
    SIGN_MODE=$(python3 - "$ROOT/tool" "$APP" <<'PY'
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import texo_dist
report = texo_dist.sign_local_app(Path(sys.argv[2]))
if report['mode'] == 'developer-id':
    print(f"[+] 已用 Developer ID 签名（本地不公证）：{report['identity']}", file=sys.stderr)
print(report['mode'])
PY
)
    if [[ "$SIGN_MODE" != "developer-id" ]]; then
      echo "[-] Explicit TEXO_SIGN_IDENTITY did not produce a signed bundle; refusing silent ad-hoc fallback" >&2
      exit 1
    fi
  else
    SIGN_MODE="identity"
    SIGN_TARGET="$SIGN_IDENTITY"
    echo "[+] Signing with explicit identity: $SIGN_TARGET" >&2
  fi
else
  SIGN_MODE="adhoc"
fi
if [[ "$SIGN_MODE" != "developer-id" ]]; then
  if [[ "$TEXO_EDITION" == external ]]; then
    framework="$FRAMEWORKS/Chromium Embedded Framework.framework"
    for library in "$framework/Libraries/"*.dylib; do
      codesign --force --preserve-metadata=entitlements,flags --sign "$SIGN_TARGET" "$library"
    done
    codesign --force --preserve-metadata=entitlements,flags --sign "$SIGN_TARGET" "$framework"
  fi
  codesign --force --deep --preserve-metadata=entitlements,flags --sign "$SIGN_TARGET" "$APP"
  codesign --verify --deep --strict "$APP"
fi
python3 "$ROOT/tool/native_business_binding.py" bind --root "$ROOT" --app "$APP" \
  --expect "$BUSINESS_INPUT_SHA" --output "$APP.business-host-binding.json"

echo "[+] $APP（构建基线 $SHA）"
echo "$APP"
