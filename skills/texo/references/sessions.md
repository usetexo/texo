# Sessions

## Find the intended object

```sh
texo workspace ls
texo workspace of "$TEXO_SESSION"
texo folder ls --workspace "$WS"
texo session ls --workspace "$WS" --json
texo session show "$ID" --json
```

Use `workspace of` with a known session ID. `workspace current` reports the local UI default. Folder names may repeat under different parents. Match the full path and stable ID.

```sh
texo ls
```

## Change placement or labels

```sh
texo session move "$ID" --workspace "$WS" --folder "$FOLDER"
texo session rename "$ID" "$TITLE"
texo session set "$ID" --tag "$TAG"
```

Use a short action and object for the title. Moving a session changes sidebar placement. Its working directory and parent relationship are separate. Moving with just a workspace selects its root. A tag write replaces the entire set, so read existing tags and repeat the flag for each retained value. Prefer built-in priority and status fields. Read back with `session show`.

## Open or restore

Choose a fresh UUID per new request and remember it before invoking the CLI.

```sh
texo new --cwd "$DIR" --title "$TITLE" --request-id "$REQ"
texo files "$PATH_TO_OPEN" --request-id "$FILE_REQ"
texo creation "$REQ"
```

If creation is uncertain, query the original broker with the same ID. For a terminal child, check support for `new --parent` and verify the relationship. Use `attach` for an existing live terminal.

Archiving stops associated processes and can move managed directories to recoverable trash. Check for ongoing work and preserve needed results first. Unarchiving restores the record and managed paths. Restart separately only when resumption is intended. Deletion with `kill` can remove history and managed data.
