# Security Policy

## Reporting a Vulnerability

Please **do not** open a public GitHub issue for security vulnerabilities.

Report security issues privately to **support@usetexo.com** with:
- A clear description of the vulnerability and its impact;
- Steps to reproduce or a minimal proof of concept;
- The Texo version / commit SHA and macOS version.

We aim to acknowledge reports within 48 hours and coordinate responsible disclosure once a fix is verified.

## Trust Boundaries & Audit Scope

Texo runs local terminals, AI coding agents, an embedded browser, and optional system-level networking on your machine. The security-critical components are open for independent audit in this repository:

- **Client-side cryptography (`crates/texo-crypto`, Apache-2.0)**: Argon2id key derivation, HKDF subkeys, and AES-256-GCM vault/replica encryption. Sync servers only receive ciphertext; account recovery depends on the user's recovery key.
- **Process isolation (`crates/texo-session`, `crates/texo-broker`)**: Each live terminal/agent session runs in an independent Rust host process so the GUI can exit without terminating the underlying PTY.
- **Networking patch (`network/operator.patch`, Apache-2.0)**: Explicit audit surface for changes applied to the upstream WireGuard/Tailscale network engine.
- **Source builds vs. official `usetexo` binaries**:
  - Builds compiled directly from this repository default to **fully offline local mode** with no default sync server, no telemetry endpoint, and **no background auto-update polling**.
  - Official notarized macOS releases distributed by `usetexo` enable official update checks (`dl.usetexo.com`) and are signed with Apple Developer ID + notarized via `notarytool`.
