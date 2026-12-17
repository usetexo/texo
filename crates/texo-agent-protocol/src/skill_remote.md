
## Choose an execution host

```sh
texo remote ls --json
texo session resources --json
texo session resources refresh --agent codex --cwd "$DIR"
```

Use the stable remote name. Filter by the requested platform, tools, data locality, device access and usable working directory before comparing capacity or cost. A connected machine can lack a compatible agent or valid quota. Check observation age, memory pressure and each quota window. Refresh stale capabilities for the relevant provider and existing directory. Do not read credential stores or assume unknown quota is available.

For a request such as “run tests on an idle machine”, verify the checkout revision on the selected machine, give the worker an isolated directory and require the test command, exit status and failures. If current observations cannot establish idleness, state that limitation. Keep the result tied to the selected host.

## Route a child

When machine choice is delegated, the local Core can select a registered machine for a fixed agent. Use a real local parent, panel mode and an absolute task path. Supply per-machine paths with repeated `--route-cwd MACHINE=/absolute/path` when needed. Leave out remote and detached flags.

```sh
texo session spawn --auto-router --parent "$TEXO_SESSION" --agent codex --cwd "$DIR" --title "$TITLE" --request-id "$REQ" --prompt-file "$PROMPT_FILE"
texo session resources route "$REQ"
```

Save the route and verify the original machine's creation and task receipts. A timeout can occur after routing. Keep the same request ID and inputs. Do not reroute an uncertain request.

## Target a specific machine

Alternatively, for a parent on the caller machine and a child on a specific remote:

```sh
texo --remote "$MACHINE" session spawn --parent "local/$TEXO_SESSION" --agent codex --title "$TITLE" --cwd "$REMOTE_DIR" --request-id "$REQ" --prompt-file "$PROMPT_FILE"
```

Keep the prompt file on the caller. The target working directory must already exist. After an uncertain outcome, look up the original route first if routing was automatic. Query creation and delivery on the original execution host, and supervision on the parent host. Do not issue a fresh request. A failed connection leaves the worker's state unknown.

```sh
texo --remote "$MACHINE" doctor --json
texo --remote "$MACHINE" ls
texo --remote "$MACHINE" creation "$REQ"
texo --remote "$MACHINE" session read "$CHILD" --request-id "$REQ"
texo --remote "$MACHINE" session wait "$CHILD" --request-id "$REQ" --timeout 60
```

For a genuinely new turn on this child, use a fresh UUID. Only add follow-up if it is missing and requested.

```sh
texo --remote "$MACHINE" session send "$CHILD" --request-id "$NEXT_REQ" --prompt-file "$FOLLOWUP_FILE"
texo session supervision follow "$PARENT" "$CHILD" --child-remote "$MACHINE"
```
