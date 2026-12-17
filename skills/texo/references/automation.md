# Automation

Choose the mechanism by what triggers work. Inspect first. A one-time request does not imply authority for recurring execution.

## Time or interval

```sh
texo schedule ls --json
texo schedule logs "$SCHEDULE" --lines 30
```

Check for a matching schedule, working directory, workspace, local time zone and intended permission level. Daily and one-off wall times use the scheduler's local time. Convert the requested zone and check the next run, especially around daylight saving changes.

For an explicitly requested disabled draft, use the built-in agent and a read-only prompt. Set TIME to a local time such as 09:00.

```sh
texo schedule add --title "$TITLE" --daily "$TIME" --cwd "$DIR" --workspace "$WS" --agent texo-agent --permission read-only --prompt "$PROMPT" --disabled --json
```

For an authorized active schedule omit the disabled flag. Use update to preserve an existing ID and history. Read back enabled state and next run. If the response is lost, inspect the list before retrying. A manual run starts real work and preserves the next scheduled run. Disabling keeps the schedule and existing sessions. Check actual run logs separately.

## Child completion

```sh
texo session supervision status "$PARENT"
texo session supervision follow "$PARENT" "$CHILD"
```

Check Core for existing registration before adding a child. A normal child spawn can already register follow-up. Inspect pending notifications and the original child result. Pausing supervision affects future automatic continuation. Verify the parent scope before changing it.
