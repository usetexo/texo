# Delegation

## Decide and create once

For follow-up on an existing task, skip creation. For new work, define a deliverable, evidence, permitted changes and stopping conditions. Confirm the absolute directory exists before spawning. Use a separate working copy for concurrent writers. Choose a fresh UUID once, retain it with the target session and keep the prompt bytes stable.

Local child with a real caller and explicit placement:

```sh
texo session spawn --parent "$TEXO_SESSION" --workspace "$WS" --folder "$FOLDER" --agent codex --title "$TITLE" --cwd "$DIR" --request-id "$REQ" --prompt-file "$PROMPT_FILE"
```

Verify the returned session ID and parent. For independent work replace the parent option with `--detached`. For a child without automatic follow-up use `--no-follow`. A working directory alone neither copies source nor establishes a parent.

## Verify the original request

```sh
texo creation "$REQ"
texo session read "$CHILD" --request-id "$REQ"
texo session wait "$CHILD" --request-id "$REQ" --timeout 60
```

- Unknown creation outcome → recover the session ID from the creation receipt.
- Session exists → check delivery under the same ID. Model, permission or follow-up setup can fail after creation and before delivery. For a status question stop after the read. Only if execution is authorized and the original request is confirmed unsent, resolve the failure and deliver it in that session once.
- Accepted, running or waiting for approval → preserve the active turn. A wait timeout leaves the task intact. Check the worker’s tool output or logs before claiming a test process actually started. For uncertain delivery keep reading the original receipt. Never issue a new request to resolve uncertainty.
- Finished → inspect the actual output, test evidence and remaining gaps. Report what was verified and where. A successful process exit alone cannot prove delivery.

For a genuinely new turn, keep the same child and use a fresh UUID. Read that turn by its new ID.

```sh
texo session send "$CHILD" --request-id "$NEXT_REQ" --prompt-file "$FOLLOWUP_FILE"
```
