# Diagnostics and installation

## Locate the failure

```sh
texo doctor --json
```

Compare the selected CLI build, running broker and intended data root. An absent local listener can mean the broker is stopped. Older hosts for existing sessions can survive upgrades. Check the specific session before attributing its behavior to the current broker.

For an unknown command inspect installed help. If a command parses but Core rejects it, verify its feature support with a scoped read. Avoid switching data roots, restarting Core, deleting data or upgrading binaries during diagnosis. Share only relevant, redacted observations.

## Recover a task

```sh
texo creation "$REQ"
texo session read "$ID" --request-id "$REQ"
texo session supervision status "$PARENT"
```

Check creation and delivery separately from parent supervision. If setup failed after creation, keep the session and check whether any turn was received. If a receipt is missing or unreachable, report the unresolved stage. Preserve other sessions and their work.

## Check the official skill

```sh
texo skill show
texo skill show sessions
texo install-skill --status --json
texo install-skill --target codex --status
```

In Texo panels the local runtime provides the skill or a short guide pointer. Inspect `doctor --json` under `agent_skills` for the last observation on this build. A configured adapter may still be waiting for the upstream catalog. Outside Texo, add `--lite` to an authorized installation to fetch the current guides via the CLI. Ensure `texo` is on PATH.

Status compares the on-disk set with the current binary. Local doctor and Mac update checks report `skill_update_available` for managed default locations. Custom directories need a separate check. Texo Agent bundles the guides. Other clients may need a new session after installation. If asked to install or refresh a specific target, use the matching command, then repeat the status check.

```sh
texo install-skill --target codex
```

The default installer covers the shared agents directory and detected Claude, Codex and Antigravity homes. For a custom installation use the exact skill directory with `--dir` for every operation. Preserve user-authored copies. Uninstall only when requested and scoped to the intended managed copy.
