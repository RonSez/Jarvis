# Claude CLI stream-json protocol (observed)

Observed on 2026-11-30 against `~/.local/bin/claude` **v2.1.332**, subscription login
(`apiKeySource: "none"`, no `ANTHROPIC_API_KEY`), `--model sonnet` (reports `claude-sonnet-5-5`).
Fixtures: `Tests/JarvisCoreTests/Fixtures/text_turn.jsonl`, `Tests/JarvisCoreTests/Fixtures/permission_turn.jsonl`.

## Command line

```
claude -p --input-format stream-json --output-format stream-json --verbose \
  --include-partial-messages --model sonnet --permission-prompt-tool stdio
```

- One JSON object per line on stdin and stdout (NDJSON).
- `--permission-prompt-tool stdio` **works** on this version (it is not listed in `--help`,
  but the related `--permission-prompts host|none` flag is, default `host`).
  **No `initialize` control_request is needed** before permission prompts arrive. The
  MCP fallback (`mcp__jarvis__approve`) is **not** required.
- `--include-partial-messages` is required to get `stream_event` deltas.
- Startup work happens before anything is read: the process emits `system/hook_started` and
  `system/hook_response` (SessionStart hooks from user plugins) before `system/init`.
  Clients must ignore unknown `type`/`subtype` values. Other lines seen and safe to ignore:
  `system/status` (`"status":"requesting"`), `system/thinking_tokens`, `rate_limit_event`.

## Input: user message

```json
{"type":"user","message":{"role":"user","content":"Say hello in five words."}}
```

## system/init

Emitted at the start of **every turn** (not just once per process), same `session_id` each time.

```json
{"type":"system","subtype":"init","cwd":"...","session_id":"0e878a21-...","tools":["Task","Bash","Edit","Read","Write",...],
 "mcp_servers":[{"name":"...","status":"pending","source":"dynamic"}],"model":"claude-sonnet-5-5",
 "permissionMode":"default","slash_commands":[...],"apiKeySource":"none","claude_code_version":"2.1.332",
 "output_style":"default","agents":[...],"skills":[...],"plugins":[...],"capabilities":[...], ...}
```

Every other line also carries `session_id`.

## Text streaming (text_delta path)

`type == "stream_event"` → `event.type == "content_block_delta"` → `event.delta.type == "text_delta"` → `event.delta.text`.

```json
{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"ello, great"}},
 "session_id":"...","parent_tool_use_id":null,"uuid":"...","api_message_id":"msg_..."}
```

Event sequence per API message: `message_start`, `content_block_start` (`content_block.type` is
`text`, `thinking` or `tool_use`), `content_block_delta`*, `content_block_stop`, `message_delta`
(`delta.stop_reason`), `message_stop`. Other delta types: `thinking_delta`, `signature_delta`,
`input_json_delta` (`partial_json`, for tool_use). Only top-level (`parent_tool_use_id == null`)
text should be spoken.

## assistant message

A full `assistant` line is emitted per content block (one block per line in practice), often
*before* that block's `content_block_stop`:

```json
{"type":"assistant","message":{"model":"claude-sonnet-5-5","id":"msg_...","role":"assistant",
 "content":[{"type":"text","text":"Hello, great to see you!"}], ...},"parent_tool_use_id":null,"session_id":"..."}
```

tool_use block:

```json
{"type":"tool_use","id":"toolu_011uTXpjZ8X487JxW5xEqeqQ","name":"Write",
 "input":{"file_path":".../probe/probe.txt","content":"hi\n"},"caller":{"type":"direct"}}
```

Tool results come back as `type:"user"` lines with `message.content[].type == "tool_result"`
(`tool_use_id`, `content`, `is_error`).

## Permission request (control_request / can_use_tool)

Emitted right after the assistant tool_use line, only for tools that need approval (read-only
Bash such as `ls` was auto-allowed and produced no request):

```json
{"type":"control_request","request_id":"984166d5-0ff1-4e35-9350-5887cb05527a",
 "request":{"subtype":"can_use_tool","tool_name":"Write","display_name":"Write",
  "input":{"file_path":".../probe/probe.txt","content":"hi\n"},
  "description":"probe.txt",
  "permission_suggestions":[{"type":"setMode","mode":"acceptEdits","destination":"session"}],
  "tool_use_id":"toolu_011uTXpjZ8X487JxW5xEqeqQ"}}
```

Fields used: `request_id` (UUID string), `request.subtype`, `request.tool_name`,
`request.input` (object), `request.tool_use_id`. Extra: `display_name`, `description`,
`permission_suggestions`. For Bash, `description` is the command's description.

### Accepted control_response

Deny (verified; tool result becomes `{"type":"tool_result","content":"probe","is_error":true}`
and the denial is listed in `result.permission_denials`):

```json
{"type":"control_response","response":{"subtype":"success","request_id":"<id>",
 "response":{"behavior":"deny","message":"probe"}}}
```

Allow (verified; the tool ran and created the file). `updatedInput` echoes `request.input`:

```json
{"type":"control_response","response":{"subtype":"success","request_id":"<id>",
 "response":{"behavior":"allow","updatedInput":{"command":"printf 'hi\\n' > probe2.txt","description":"Create probe2.txt containing hi"}}}}
```

Note: on a bare deny message the model may retry with another tool or report confusion; the
deny `message` should say plainly that the user declined.

## result

One per turn; marks the end of the turn.

```json
{"type":"result","subtype":"success","is_error":false,"result":"Hello, great to see you!",
 "session_id":"0e878a21-...","stop_reason":"end_turn","num_turns":1,"total_cost_usd":0.153586,
 "permission_denials":[],"terminal_reason":"completed","duration_ms":881, ...}
```

With a denial: `"permission_denials":[{"tool_name":"Write","tool_use_id":"toolu_...","tool_input":{...}}]`.

## Long-lived process: multiple turns

Verified: after the first `result`, writing a second `user` line to the same stdin starts a second
turn in the same process (new `system/init` with the same `session_id`, then events, then a second
`result`). The process exits 0 only after stdin is closed.

## Interrupt

Request (sent mid-stream, after the first `text_delta`):

```json
{"type":"control_request","request_id":"int1","request":{"subtype":"interrupt"}}
```

Response:

```json
{"type":"control_response","response":{"subtype":"success","request_id":"int1","response":{"still_queued":[]}}}
```

Then a `user` line with content `[{"type":"text","text":"[Request interrupted by user]"}]`, then a
`result` with `"subtype":"error_during_execution","is_error":true,"terminal_reason":"aborted_streaming"`
and **no `result` key**. The process stays alive; the next `user` message runs normally.

## initialize (optional)

```json
{"type":"control_request","request_id":"init1","request":{"subtype":"initialize"}}
```

Not needed for permissions. Response is `control_response` / `success` with keys including
`commands`, `agents`, `models`, `account`, `pid`, `claude_code_version`, `current_permission_mode`,
`session_state`, `capabilities`. (`account` holds account details; do not log it.) Sending only
`initialize` does not start a model turn.

## Resume

`--resume <session_id>` works with `--input-format stream-json`: the resumed process keeps the
same `session_id` in `init`/`result` and remembers the earlier turns (asked "what file did you
create earlier?" → `probe2.txt`). Sessions are stored per working directory, so resume from the
same `cwd`.

## Environment note

When launched from a shell that inherited Claude Code's env (e.g. a VS Code session), `init`
reports `startup_timing.entrypoint: "claude-vscode"`. Jarvis should launch `claude` with a clean
environment (and never set `ANTHROPIC_API_KEY`).
