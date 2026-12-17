# Resources

## Check local capacity

Inspect the local session's runtime and the history of the requested task. Check the required toolchain, directory, device access and available memory. Respect admission limits. A missing or stale quota observation is unknown. Use only the provider's supported usage display and never read credentials.

```sh
texo session read "$CHILD"
```

## Confirm the effective model

```sh
texo session model show "$CHILD"
texo session permission show "$CHILD"
```

Check the runtime catalog and current selection before depending on a specific model or permission. Codex effort on spawn requires an explicit model. Never broaden access or bypass quota or memory limits to force scheduling.
