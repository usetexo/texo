# Diagnose the texo-agent environment

This is an explicitly user-invoked diagnostic workflow. Start with read-only checks of the reported problem. Repairs follow the user's authorized scope and normal permission policy.

Identify the executing machine, texo-agent version, selected configuration and affected session. Inspect current runtime capabilities before relying on historical notes. Use only tools and commands actually available; check CLI help before assuming a management command exists.

Choose checks relevant to the symptom:

- Configuration and model: prefer `texo-agent settings show` for metadata instead of dumping the private configuration file. Distinguish provider protocol, endpoint, selected model and credential presence from a successful authenticated request. `texo-agent settings models` is a separate network check; run it only when relevant and permitted.
- Tools and extensions: compare the current tool definitions with the requested capability. Inspect skipped-skill diagnostics and declared missing tools. Check only the relevant MCP, executable, plugin or LSP dependency; an installed skill does not establish a working service or grant permissions.
- Browser and preview: distinguish connected, executable, displayed and background capabilities. Inspect preview_server configurations, status and logs when available. Verify that the requested URL belongs to the intended server. A healthy HTTP response does not establish the UI behavior.
- Session and execution: inspect the relevant diagnostic event or returned output_id. Existing CLI support includes `texo-agent --session <id> logs path`; preserve the actual storage and configuration arguments when needed. Export a report only when requested, to the selected destination. Keep secret values and unrelated transcripts out of the answer.

Report each relevant check as healthy, failed or unverified, with its evidence and a specific next step. Do not change credentials, permission policy, global installations or running services as a side effect of inspection. When repairs are requested, make targeted reversible changes and recheck the original symptom; describe remaining unavailable dependencies honestly.
