---
name: texo
description: Operate Texo sessions, local delegation, teams, browser, schedules and diagnostics.
---

# Texo

Local sessions only. Cloud sync and cross-machine execution are unavailable in this distribution.

Inside a Texo session use `texo` from the session's `TEXO_BIN_DIR` and preserve `TEXO_HOME`. Outside Texo use `texo`. First check `texo doctor --json` against the intended Core, data root and broker PID. If the data root or broker differs, stop. Never switch data roots to get past a failure.

Check unfamiliar flags with subcommand help. Match the user's language. Keep repository and provider preferences in local instructions.

## Choose the smallest operation

- Continue the existing session for the same goal. A status question calls for inspection. Creating work, sending messages, scheduling future runs and stopping processes each need appropriate scope.
- Identify the session, workspace, folder and working directory separately. The foreground tab can belong to someone else. Use the actual caller ID from `TEXO_SESSION` when present and verify it before linking work.
- For a distinct task, choose a child if the caller owns its outcome or an independent session if it stands alone. Use a team when workers need shared ownership or direct communication.
- Keep the original request ID through timeouts. Check creation, delivery and the final artifact separately. Never duplicate an uncertain action.

## Read only the relevant guide

Use paths relative to this skill. In Texo Agent use `read_skill_resource` with name `texo` and the exact linked path.

| Goal | Guide |
|---|---|
| Find, move, label, restore or archive a session | [Sessions](references/sessions.md) |
| Delegate, follow up or recover an uncertain request | [Delegation](references/delegation.md) |
| Coordinate shared tasks and messages | [Teams](references/teams.md) |
| Inspect or interact with an existing page | [Browser](references/browser.md) |
| Manage schedules and automatic follow-up | [Automation](references/automation.md) |
| Check capabilities, model and quota | [Resources](references/resources.md) |
| Diagnose version, connection or installation drift | [Diagnostics](references/commands.md) |

Examples use shell variables for verified IDs, paths and inputs. Each command is an example for a specific intent. Do not execute a whole guide as a script.
