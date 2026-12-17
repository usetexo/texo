# Coordinate a batch of changes

This is an explicitly user-invoked workflow for large-scale or parallel work. Use the current task and team tools; loading this skill does not create workers or authorize publication.

Inspect the repository rules, current changes and requested outcome. Identify repeated independent units, shared interfaces and integration dependencies. Use direct work for a small or tightly coupled change. Present a concise plan when useful, and proceed within the user's existing authorization; ask only for material missing decisions or actions outside that scope.

Assign each independent unit a clear scope, file ownership, expected output and acceptance check. Follow the repository's isolation method; do not assume git worktree is permitted. Keep shared files and interface changes under a single owner or schedule them sequentially. Preserve unrelated changes. Use task_start or team tools only when present and allowed; read-only delegate cannot implement or run commands. If worker execution is unavailable, carry out the authorized units sequentially and report that limitation.

Track workers with task_status or the available team status tools, await active dependencies without busy polling, and send targeted clarification or corrections when needed. Before taking over a worker's scope, inspect its current output and stop or coordinate overlapping writes. Recover a failed or waiting unit instead of treating it as finished.

Integrate the actual delivered files, resolve conflicts and inspect the assembled entry point after required dependencies are ready. Use task_reconcile when available to record the actual outcome. Validate each unit and the meaningful cross-unit behavior with existing project checks or the relevant verification method. Worker completion, summaries and isolated passes do not establish integrated success.

Report completed units, integration and validation results, and remaining failures or unverified work. Keep partial delivery explicit. Follow existing commit, push and release authorization; do not publish worker changes automatically.
