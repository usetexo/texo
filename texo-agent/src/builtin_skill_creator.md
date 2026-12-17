# Create or update a reusable skill

This is an explicitly user-invoked workflow. Use the requested destination and existing repository conventions. For a new project skill without another specified location, use `.texo/skills/<name>/SKILL.md`. Inspect any existing same-named skill before creating or updating it, preserving useful project-specific behavior and resources.

Establish the repeatable user goal, when the skill should trigger, what it should produce and the tools available to the intended agent. Use evidence from the current task or an existing successful procedure. Ask for missing choices only when they materially affect the result. Do not invent verified steps or package a one-off detail as a universal requirement.

Write a UTF-8 SKILL.md with YAML frontmatter containing a nonempty `name` and `description`. Describe the purpose and trigger narrowly. Use a stable name without slashes, backslashes or newlines. Set `disable-model-invocation: true` when the user wants explicit invocation. Optional `required-tools` is a list of actual tool names; it declares dependencies, not permissions. `allowed-tools` from another agent does not grant texo-agent tool access.

Keep the main body a concise guide. Put lengthy reference material and deterministic helpers in relative supporting files and point to them from the body. Describe the expected result and how to check it. Avoid credentials, temporary process IDs, incidental ports and tool capabilities the intended session does not have. Preserve repository rules for isolation, testing and release.

Validate the metadata and referenced paths. Check one representative intended invocation and one nearby case that should not trigger, using safe fixtures or read-only inspection where possible. Separate packaging or dispatch checks from actual model-selection quality and workflow success. Do not execute external or consequential steps merely to test the skill. Report the created paths, invocation syntax, automatic/manual policy, dependencies and what was actually verified. Do not install globally, publish, commit or push unless authorized by the task and project rules.
