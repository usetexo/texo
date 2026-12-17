#!/bin/sh
# Included in each standalone Core archive. No desktop app or build tools needed.
set -eu
umask 077
SOURCE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
DEST=${TEXO_CORE_DIR:-"$HOME/.texo-core"}
case "$DEST" in /*) ;; *) echo 'TEXO_CORE_DIR must be an absolute path' >&2; exit 1;; esac
VERSION=$(cat "$SOURCE/VERSION")
case "$VERSION" in ''|*[!a-zA-Z0-9._-]*) echo 'Invalid package version' >&2; exit 1;; esac
case "$(uname -s)" in Darwin) platform=macos;; Linux) platform=linux;; *) echo 'Only macOS / Linux are supported' >&2; exit 1;; esac
case "$(uname -m)" in arm64|aarch64) arch=arm64;; x86_64|amd64) arch=x86_64;; *) echo 'Unsupported CPU architecture' >&2; exit 1;; esac
[ "$(cat "$SOURCE/PLATFORM")" = "$platform-$arch" ] || { echo 'Package does not match the system or architecture of this machine' >&2; exit 1; }
if command -v sha256sum >/dev/null 2>&1; then
    (cd "$SOURCE" && sha256sum -c SHA256SUMS)
else
    (cd "$SOURCE" && shasum -a 256 -c SHA256SUMS)
fi
[ ! -e "$DEST/web-vault.key" ] && [ ! -e "$DEST/web-credentials.json" ] && [ ! -e "$DEST/web-credentials.sqlite3" ] && [ ! -e "$DEST/web-credentials.sqlite3.migrated" ] || { echo 'This directory belongs to a desktop App; choose a standalone Core directory' >&2; exit 1; }
mkdir -p "$DEST/releases" "$DEST/bin"
if ! mkdir "$DEST/.install-lock" 2>/dev/null; then
    echo "An installation is already running; if it was interrupted, inspect it before removing $DEST/.install-lock" >&2
    exit 1
fi
STAGE=""
cleanup() {
    [ -z "$STAGE" ] || rm -rf "$STAGE"
    rm -f "$DEST/.current-next" "$DEST/bin/.texo-next"
    rmdir "$DEST/.install-lock"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
STAGE=$(mktemp -d "$DEST/releases/.incoming.XXXXXX")
TOOLS="texo"
[ ! -f "$SOURCE/texo-netd" ] || TOOLS="$TOOLS texo-netd"
[ ! -f "$SOURCE/texo-network-licenses.tar.gz" ] || TOOLS="$TOOLS texo-network-licenses.tar.gz"
for tool in $TOOLS; do
    cp "$SOURCE/$tool" "$STAGE/$tool"
    case "$tool" in *.tar.gz) chmod 644 "$STAGE/$tool";; *) chmod 755 "$STAGE/$tool";; esac
done
# Run only the read-only CLI probe before activating the three matching binaries.
"$STAGE/texo" --help >/dev/null
RELEASE="$DEST/releases/$VERSION"
if [ -e "$RELEASE" ]; then
    for tool in $TOOLS; do
        cmp "$STAGE/$tool" "$RELEASE/$tool" || { echo 'Different artifacts already exist for this version; installation stopped' >&2; exit 1; }
    done
    rm -rf "$STAGE"
else
    mv "$STAGE" "$RELEASE"
fi
STAGE=""
cat > "$DEST/bin/.texo-next" <<'WRAPPER'
#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
export TEXO_HOME="${TEXO_HOME:-$root}"
exec "$root/current/texo" "$@"
WRAPPER
chmod 755 "$DEST/bin/.texo-next"
mv -f "$DEST/bin/.texo-next" "$DEST/bin/texo"
# mv -f of a symlink to an existing directory is not portable; use rename via mv -h
# on macOS and -T on Linux so 'current' is replaced, never traversed.
ln -s "releases/$VERSION" "$DEST/.current-next"
if [ "$platform" = macos ]; then mv -fh "$DEST/.current-next" "$DEST/current";
else mv -fT "$DEST/.current-next" "$DEST/current"; fi
printf '%s\n' 'texo-core/v1' > "$DEST/core-install"
echo "Texo Core $VERSION installed at $DEST"
echo "Next: \"$DEST/bin/texo\" login; install Agent Skill: \"$DEST/bin/texo\" install-skill"
echo "Add to PATH to use texo directly: export PATH=\"$DEST/bin:\$PATH\""
echo 'Previous versions are retained in releases/; account and sessions remain in place.'
