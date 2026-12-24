# Texo

**A native macOS workstation for local AI agents.** Close the Mac app halfway through a terminal job. Open it again and attach to the same shell. Its PTY belongs to a detached Rust session host (`texo-session`) managed by a local Rust Core (`texo-broker`). The Mac app renders terminals with native `libghostty` + Metal, embeds Chromium tabs via Magnetite CEF `156.0.31-25`, and requires no tmux.

[Website](https://usetexo.com) · [3-Min Quickstart & Comparisons](https://usetexo.com/docs) · [Download v0.1.0](https://github.com/usetexo/texo/releases/latest) · [Discussions](https://github.com/usetexo/texo/discussions)

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://usetexo.com/screenshots/main-en-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="https://usetexo.com/screenshots/main-en-light.png">
    <img alt="Texo on macOS: project sidebar with live statuses, agent conversation, and session inspector" src="https://usetexo.com/screenshots/main-en-dark.png" width="100%">
  </picture>
</p>

A local workspace holds interactive terminals, Claude Code / Codex / OpenCode / Antigravity / MiniMax / Kimi / Grok / `texo-agent` sessions, isolated APFS Copy-on-Write (CoW) or Git worktree sandboxes, native Git diffs, and embedded browser tabs. Expand any parent session to inspect its child sessions, working directories, approvals, and live output.

## Install (macOS 14.4+)

Install via [Homebrew Cask](https://github.com/usetexo/homebrew-tap) (Apple Silicon & Intel):

```sh
brew install --cask usetexo/tap/texo
```

> On Homebrew 7+, run `brew tap usetexo/tap && brew trust usetexo/tap` first if prompted for third-party tap trust.

Or download a signed, Apple-notarized DMG directly from [GitHub Releases](https://github.com/usetexo/texo/releases/latest):

| Target | Status | Distribution |
| --- | --- | --- |
| macOS 14.4+ · Apple Silicon (`arm64`) | v0.1.0 | `Texo-v0.1.0-arm64.dmg` |
| macOS 14.4+ · Intel (`x86_64`) | v0.1.0 | `Texo-v0.1.0-x86_64.dmg` |
| Linux | Planned | Outside the v0.1.0 release |

Both Mac builds ship together after each passes signing, Apple notarization, and release checks. Use **About This Mac** to check your chip, then verify downloads against `SHA256SUMS` on the same release. See the [3-Minute Quickstart & Tool Comparisons](https://usetexo.com/docs) to get started.

## Roadmap

| Feature | Status | What you'll be able to do |
| --- | --- | --- |
| Cross-device sync | In development | Sync workspaces and pick up conversations on another computer. |
| Android | In development | Check progress, approve actions, and reply to agents from your phone. |
| Windows | Planned | Run agents and manage projects on your Windows PC. |

## Try the Process Boundary

Download the notarized macOS DMG from [GitHub Releases](https://github.com/usetexo/texo/releases) (or build from source below). With `texo` on your `PATH`, you can test session persistence without signing in to any model provider:

```sh
texo new -- /bin/sh
texo ls
```

Open the new shell from the sidebar. Run `echo "$$"` and `export TEXO_MARK=still_here` **inside that shell**. Quit the Mac app completely, reopen it, and select the same session. Run `echo "$$ $TEXO_MARK"` — you will see the original PID and environment variable still live. You can also attach from another terminal with `texo attach <SESSION_ID>`. A machine reboot ends live PTYs; agent conversations preserve resume handles so you can explicitly resume them afterward.

## Core Capabilities

| Capability | What you get |
| --- | --- |
| **Native Metal + `libghostty` UI** | Pure Swift / AppKit / SwiftUI macOS workstation with native `libghostty` Metal terminal rendering, quick floating terminal (`⌃\``), and quick floating browser (`⌃⇧\``). |
| **Process-isolated PTY survival** | Each live terminal or agent session runs in its own detached Rust host process (`texo-session`). Quitting the Mac app or restarting the broker does not kill running shells. |
| **Copy-on-Write & Git Worktree isolation** | Start isolated agent workspaces using APFS `clonefile` Copy-on-Write (default, avoiding Git worktree branch-lock friction) or standard Git worktrees, with native Git diff review. |
| **Local Agent Supervision Tree** | Parent sessions spawn inspectable local child sessions across providers (`Claude Code`, `Codex`, `OpenCode`, `Antigravity`, `MiniMax`, `Kimi`, `Grok`, and built-in `texo-agent`). Inspect, approve, take over, or fork any child directly. |
| **Scheduled sessions** | Reusable local Loops wake the same session on a schedule and skip busy turns. |
| **Multi-profile Embedded Browser** | Chromium browser tabs (Magnetite CEF 156.0.31-25) with isolated cookie profiles, WebPeek link cards, and local-only storage. |

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://usetexo.com/screenshots/main-split-en-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="https://usetexo.com/screenshots/main-split-en-light.png">
    <img alt="Texo side-by-side split view comparing parallel agent sessions and native file diffs" src="https://usetexo.com/screenshots/main-split-en-dark.png" width="100%">
  </picture>
</p>

```text
 macOS Native App (AppKit / SwiftUI + Metal libghostty + CEF)     texo CLI
                            |                                        |
                            +------ workspace & session RPC ---------+
                                                |
                                   Rust Core (texo-broker)
                                    |                   |
                          one host per live session   local state
                             |              |
                         PTY + TUI    agent event stream
                             |
                     attach from Mac app or `texo attach`
```

## Build from Source (macOS)

Use a Git clone on macOS 14.4+ (`arm64` or `x86_64`) with Xcode 26+ (Swift 6.2+), Rust 1.94+, Python 3.11+, and Homebrew. The first build downloads dependencies, including Go 1.27.1 and the Magnetite CEF 156.0.31-25 distribution for your architecture.

Both Apple silicon and Intel builds use Magnetite CEF 156.0.31-25 for the embedded browser. See [third-party notices](THIRD_PARTY_NOTICES.md), [browser sources and checksums](BROWSER_NOTICES.md), and [Magnetite notices](app/Resources/Magnetite-NOTICES.txt).

```sh
brew install zig@0.15 cmake ninja go
export ZIG_PREFIX="$(brew --prefix zig@0.15)"
export PATH="$ZIG_PREFIX/bin:$PATH"

# 1. Build & test Rust Core and built-in texo-agent
cargo check --locked --workspace --all-targets
cargo test --locked --workspace -- --test-threads=4
cargo test --locked --manifest-path texo-agent/Cargo.toml -- --test-threads=4

# 2. Build the native macOS app bundle (Texo.app)
./tool/build-app.sh
```

> **Source builds vs. official `usetexo` binaries:**
> - **The source build above** starts in **local mode** — no account required, no telemetry, and **background auto-update is disabled** (no silent network calls to `dl.usetexo.com`).
> - **Official notarized `usetexo` releases** are signed with Apple Developer ID, notarized via `notarytool`, and enable app update checks (`dl.usetexo.com`) in **Settings → About**.

## Local-First Operation

Texo v0.1.0 runs **100% locally and offline** out of the box — no account or remote server is required.

Client-side cryptographic primitives (`crates/texo-crypto`, Apache-2.0) are open in this repository for independent security audit. Any future hosted multi-device sync service is operated separately and is not included in this repository.

## License & Security Audit Scope

- **Main repository** (macOS app, Rust Core, `texo-agent`, skills): **`GPL-3.0-only`** ([LICENSE](LICENSE)) + [Contributor License Agreement (CLA)](CLA.md).
- **`crates/texo-crypto`** and **`network/operator.patch`**: **`Apache-2.0`** ([crates/texo-crypto/LICENSE](crates/texo-crypto/LICENSE), [network/LICENSE-PATCH](network/LICENSE-PATCH)).
- **`crates/texo-agent-protocol`**: **`MIT`** ([crates/texo-agent-protocol/LICENSE](crates/texo-agent-protocol/LICENSE)).
- Third-party dependencies retain their respective notices in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
- For commercial dual-licensing inquiries, see [COMMERCIAL-LICENSE.md](COMMERCIAL-LICENSE.md). For security disclosures, see [SECURITY.md](SECURITY.md).

Reviewers can start with Argon2id/HKDF key derivation in `crates/texo-crypto/src/lib.rs`, PTY attach ordering in `crates/texo-session/src/host.rs`, or CoW workspace isolation in `crates/texo-proto/src/cleanup.rs`.

[Texo website](https://usetexo.com) · [3-Min Quickstart & FAQ](https://usetexo.com/docs) · [Discussions](https://github.com/usetexo/texo/discussions) · [Homebrew Tap](https://github.com/usetexo/homebrew-tap) · [Architecture](ARCHITECTURE.md) · [Contact maintainers](mailto:support@usetexo.com)
