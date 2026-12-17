# Where a Texo Session Lives

Texo splits presentation, process supervision, and workspace isolation across clean boundaries on your Mac. Closing a window, quitting the app, and ending a running process are three distinct operations.

```text
 macOS Native App (SwiftUI / AppKit + Metal libghostty + Magnetite CEF 156.0.31-25)    texo CLI
                                        |                                                 |
                                        +----------- local Unix socket RPC ---------------+
                                                            |
                                               Rust Core (texo-broker)
                                                 |                 |
                                    one host per live session   local state, schedules & teams
                                       |                |
                                   PTY + VT      agent event stream
                                       |
                            APFS CoW / Git worktree workspace isolation
```

## 1. Native macOS Presentation: Metal `libghostty` and Magnetite CEF

The macOS app is written in Swift (SwiftUI and AppKit) and embeds two native engines directly:

- **Terminal rendering (`libghostty` + Metal).** Rather than wrapping `texo attach` inside a second PTY per tab, the app uses `libghostty`'s in-memory backend and speaks Texo's binary attach protocol straight to each session host's Unix socket. Keystrokes become input frames, view resizes become resize frames, and host output renders directly on Metal. External terminals speak the exact same attach protocol via `texo attach <SESSION_ID>`.
- **Server-side VT state (`libghostty-vt`).** Because replaying a raw byte log after a resize produces a broken screen, each session host maintains terminal state with `libghostty-vt` on a dedicated thread. That single thread serializes byte ingestion, screen snapshots, and client subscriptions so a byte arriving during attach either lands in the snapshot or arrives immediately after it—without crossing a Rust `Send` boundary. Fresh attachments receive bounded scrollback once followed by the serialized screen state (including modes such as bracketed paste); catch-up resyncs resend only the current screen to avoid duplicating scrollback.
- **Embedded browser (Magnetite CEF `156.0.31-25`).** Both Apple Silicon (`arm64`) and Intel (`x86_64`) Mac builds bundle the same Magnetite CEF `156.0.31-25` (Chromium `156.0.8078.152`) runtime for multi-profile embedded browser tabs, WebPeek link cards, and local-only storage.

**Read in source** — `crates/texo-session/src/{host,screen,vt}.rs`, `crates/texo-cli/src/attach.rs`, and [BROWSER_NOTICES.md](BROWSER_NOTICES.md).

## 2. Process-Isolated Rust Core and Session Hosts

`texo-broker` owns session inventory, local workspace layout, schedules, and local Agent Teams coordination over a Unix socket (`~/.texo/run/broker.sock`). For every live terminal or stream-backed agent, `texo-broker` spawns an independent detached `texo-session` host process.

- **Blast-radius containment.** An ordinary terminal host owns the PTY master and child process; a stream-backed agent host runs the provider adapter and emits structured NDJSON events. Quitting or crashing the macOS app—or restarting `texo-broker`—does not terminate running sessions.
- **Broker recovery.** Keeping `texo-session` alive protects running work, not the sidebar feed. When the broker event stream ends, the Mac app surfaces the disconnection, reconnects (lazily starting a fresh broker if needed), and the replacement broker reconciles surviving session hosts.
- **Explicit trade-offs.** Each live session carries its own host process and records its `host_build` identity; upgrading the app replaces the broker without disrupting active hosts, which keep running until you explicitly restart them. A machine reboot ends live PTYs, while provider conversations retain their resume handles so you can explicitly resume them afterward.

**Read in source** — `crates/texo-broker/src/hosts.rs` and `crates/texo-session/src/host.rs`.

## 3. Local Agent Supervision Tree and Interactive PTYs

Texo models multi-agent work as a local *Supervision Tree over Sessions and Scheduled Loops*, inspired by [Erlang/OTP supervision principles](https://www.erlang.org/doc/system/sup_princ.html):

- **Lead and child sessions.** A parent session can spawn inspectable child sessions across providers (`Claude Code`, `Codex`, `OpenCode`, `Antigravity`, `MiniMax`, `Kimi`, `Grok`, and built-in `texo-agent`) and coordinate shared tasks and direct messages through the local Agent Teams ledger. Every child runs locally on your Mac with an inspectable working directory, output stream, and approval state. Uncertain requests are reconciled by request ID rather than blindly re-dispatched.
- **Scheduled Loops.** A reusable Loop wakes its target session on a schedule, skips busy turns, and tracks state across five badges (`watching`, `running`, `needs_attention`, `quota_paused`, `error`).
- **Interactive CLIs and `OSC 7501`.** Terminal-based agents run interactively inside their own `texo-session` PTY, preserving each provider's native authentication and approval UI. Cooperating programs emit `OSC 7501` status sequences that Core projects into the sidebar. Status sequences request human attention; they never grant tool approvals or authenticate providers.

## 4. APFS Copy-on-Write Sandboxes and Git Worktree Isolation

Running multiple coding agents in the same checkout causes conflicting edits and Git worktree branch-lock friction. On macOS APFS, Texo defaults to Copy-on-Write (`clonefile`) workspace sandboxes:

- Creating an isolated workspace clones the directory tree almost instantaneously with near-zero upfront disk overhead and without locking Git branches.
- Standard Git worktrees remain available when branch-level checkout semantics are preferred, alongside built-in native Git diff review.
- Managed sandbox directories are tracked by Core so archiving a session stops its processes and moves managed directories into recoverable trash rather than deleting work silently.

**Read in source** — `crates/texo-proto/src/cleanup.rs` and `crates/texo-broker/src/isolation_standby/`.

## 5. Cryptographic Audit Surface (`crates/texo-crypto`)

Texo v0.1.0 runs 100% locally and offline with no account or remote server required. Its client-side cryptographic primitives remain open in the standalone `Apache-2.0` crate `crates/texo-crypto` so security reviewers can audit key derivation, envelope encryption, and test vectors without pulling in SQLite or UI frameworks.

For deterministic cross-client compatibility, the protocol fixes Argon2id v19 at 65,536 KiB (64 MiB) memory cost, 3 passes, parallelism 4, and a 32-byte output:

```text
password + UTF-8(trimmed, lowercase email)
  -> Argon2id -> master
                  |-- HKDF-SHA256, salt "coai-sync/v1", info "auth" -> authHash
                  +-- HKDF-SHA256, salt "coai-sync/v1", info "wrap" -> kek
```

- **Wire-compatibility strings.** The normalized UTF-8 email input, the HKDF-SHA256 salt `"coai-sync/v1"`, the info labels `"auth"` and `"wrap"`, and the AES-256-GCM associated data `"coai-vault-key/v1"` used to wrap the random 32-byte vault key are preserved verbatim for wire compatibility.
- **Key rotation.** Changing a password rewraps the 32-byte vault key under the new `kek` using `"coai-vault-key/v1"` without re-encrypting existing ciphertext.

**Read in source** — `crates/texo-crypto/src/lib.rs`.

## 6. Code Layers and License Boundaries

| Layer | Responsibility | Concrete boundary |
| --- | --- | --- |
| L4 · UI | Native macOS presentation and OS permissions | SwiftUI / AppKit, Metal `libghostty` rendering, and embedded Magnetite CEF `156.0.31-25` browser tabs. |
| L3 · Runtime | Local desktop processes and CLI | `texo`, `texo-cli`, `texo-broker`, and `texo-session`. |
| L2 · Modules | Local state, storage, transport, and client parsers | Workspace layout, SQLite persistence, and client-only Markdown/domain parsers in `texo-client-tools`. |
| L1 · Base | Protocol types, cryptographic primitives, and basic I/O | `crates/texo-crypto` (`Apache-2.0`) and `crates/texo-agent-protocol` (`MIT`), building independently of SQLite and UI frameworks. |

The main repository (macOS app, Rust Core, built-in `texo-agent`, and skills) is licensed under **`GPL-3.0-only`** ([LICENSE](LICENSE)) with the [Contributor License Agreement](CLA.md). `crates/texo-crypto` and `network/operator.patch` are **`Apache-2.0`**, and `crates/texo-agent-protocol` is **`MIT`**.
