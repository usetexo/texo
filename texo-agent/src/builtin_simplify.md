# Simplify the requested code

This is an explicitly user-invoked cleanup workflow. Preserve behavior, public contracts and the user's requested scope.

Inspect the named target or, when omitted, the current uncommitted change and its nearby callers. Read project conventions and look for existing helpers before adding new abstractions. Identify concrete duplication, unnecessary state or branching, avoidable work and abstractions that make the behavior harder to follow.

Choose focused improvements whose benefit can be explained. Prefer the smallest coherent change; preserve error handling, concurrency, ordering and observable output. Measure when a performance claim motivates the change. A suspected correctness defect should be reported distinctly and fixed only within the requested scope. Avoid unrelated formatting, dependency upgrades or repository-wide rewrites.

Use available read-only research only when a separate investigation is useful. Perform edits through the normal tools under the current permission policy. Reuse existing relevant tests and verify the affected behavior; add a check only for a material gap. If the user requested advice only, return the proposed changes without editing.

Report what became simpler, how behavior was checked and any remaining risk or unverified property. Fewer lines, a passing formatter or a successful build alone do not establish equivalent behavior.
