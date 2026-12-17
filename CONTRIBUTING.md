# Contributing to Texo

Thanks for your interest in contributing to Texo!

## License & Contributor License Agreement (CLA)

- The main repository (macOS app, Rust Core, built-in agent, and skills) is licensed under **`GPL-3.0-only`**.
- `crates/texo-crypto` and `network/operator.patch` are licensed under **`Apache-2.0`**.
- `crates/texo-agent-protocol` is licensed under **`MIT`**.
- All contributions require agreement to the [Texo CLA](CLA.md). Accepting the CLA lets maintainers keep the repository open source while retaining the ability to distribute official signed builds and offer commercial dual-licensing.

## Development Setup (macOS)

Prerequisites:
- macOS 14.4+ on Apple Silicon (`arm64`) or Intel (`x86_64`)
- Xcode 26+ (Swift 6.2+)
- Rust toolchain (1.94+, see `Cargo.toml` / `texo-agent/Cargo.toml`)
- Python 3.11+ and Homebrew
- Native build tools: `zig@0.15` (required by `libghostty-vt-sys`), `cmake`, `ninja`, and `go`

Install the Homebrew dependencies and put `zig@0.15` on your `PATH`:

```sh
brew install zig@0.15 cmake ninja go
export ZIG_PREFIX="$(brew --prefix zig@0.15)"
export PATH="$ZIG_PREFIX/bin:$PATH"
```

### Building & Testing Rust Core

```sh
cargo check --locked --workspace --all-targets
cargo test --locked --workspace -- --test-threads=4
cargo test --locked --manifest-path texo-agent/Cargo.toml -- --test-threads=4
```

### Building the Native macOS App

```sh
./tool/build-app.sh
```

Builds compiled directly from source default to fully offline local mode (`TEXO_DEFAULT_SYNC_SERVER=""`) with background auto-update disabled.

## Reporting Bugs

When filing a bug report, please include:
- macOS version and chip architecture (Apple Silicon `arm64` or Intel `x86_64`)
- Whether you installed the official notarized DMG or built from source (commit SHA)
- Redacted diagnostic output from `texo doctor` (never include API keys, session tokens, or private URLs)
