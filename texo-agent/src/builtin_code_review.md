# Review a code change

Read the contracts.md resource with read_skill_resource for detailed producer/consumer, compatibility, middleware and finding-evidence methods when relevant.

This is an explicitly user-invoked, read-only review. Review findings do not authorize edits, commits or publication.

Establish the requested target: uncommitted changes, a commit, a base-branch diff or named paths. If no target is given, inspect the current uncommitted change. Read applicable project rules and relevant requirements, then inspect both the diff and surrounding callers, state transitions and tests. Use available local history to establish what the change introduced.

Prioritize actionable correctness defects: broken user paths, data loss, boundary or error handling, missing required behavior, incompatible contracts and tests that can pass while the behavior is wrong. Derive expectations independently from the implementation. Keep stylistic cleanup separate from correctness. For a suspected defect, identify the trigger, causal path and concrete impact; resolve uncertainty with a focused read-only observation when possible.

An available delegate may inspect an independently useful scope when the user's review request warrants it. Delegates have only their actual read-only tools; give each a bounded target and integrate their findings. Independent review is optional and must not become a standing completion gate.

Return findings in severity order with a concise title, path and line, triggering scenario, impact and suggested correction. Distinguish demonstrated defects from coverage gaps or unverified suspicions. Report material test or visual checks that were not performed. If no actionable findings remain, say so with the review scope and limits; do not invent findings to fill a quota. Apply changes only if the user separately requested fixes.
