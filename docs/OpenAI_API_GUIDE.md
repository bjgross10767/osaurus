# API Endpoints Guide

This guide explains how to use the API endpoints in Osaurus, including OpenAI-compatible, Anthropic-compatible, and Open Responses formats.

## Available Endpoints

### 1. List Models - `GET /models` (also available at `GET /v1/models`)

Returns a list of available models that are currently downloaded and ready to use.

```bash
curl http://127.0.0.1:1337/models
```

Example response:

```json
{
  "object": "list",
  "data": [
    {
      "id": "llama-3.2-3b-instruct",
      "object": "model",
      "created": 1738193123,
      "owned_by": "osaurus"
    },
    {
      "id": "qwen2.5-7b-instruct",
      "object": "model",
      "created": 1738193123,
      "owned_by": "osaurus"
    }
  ]
}
```

### 2. Chat Completions - `POST /chat/completions` (also available at `POST /v1/chat/completions`)

Generate chat completions using the specified model.

> **Tool calling:** `/chat/completions` follows **strict OpenAI semantics** — when the model emits `tool_calls`, the response (or final SSE chunk) returns those calls and the **client is expected to execute them and POST the results back** in the next request. Osaurus deliberately does **not** auto-execute tools on this endpoint so it can serve as a drop-in backend for harnesses that already manage their own tool loop.
>
> If you want server-side autonomous loops, use `POST /agents/{id}/run` (it executes tools, manages iteration budget, and streams hint/done frames). If you want to expose Osaurus tools to a remote model harness, use the MCP endpoints (`GET /mcp/tools`, `POST /mcp/call`).

#### Non-streaming Request

```bash
curl http://127.0.0.1:1337/v1/chat/completions \
  -H "Content-Type: application/json" \
  -d '{
    "model": "llama-3.2-3b-instruct",
    "messages": [
      {"role": "system", "content": "You are a helpful assistant."},
      {"role": "user", "content": "Hello, how are you?"}
    ],
    "session_id": "my-session-1",
    // Optional: groups history + session tool state across turns
    // (KV cache reuse is automatic and content-addressed)
    "temperature": 0.7,
    "max_tokens": 150
  }'
```

Example response:

```json
{
  "id": "chatcmpl-abc123",
  "object": "chat.completion",
  "created": 1738193123,
  "model": "llama-3.2-3b-instruct",
  "choices": [
    {
      "index": 0,
      "message": {
        "role": "assistant",
        "content": "I'm doing well, thank you for asking! How can I help you today?"
      },
      "finish_reason": "stop"
    }
  ],
  "usage": {
    "prompt_tokens": 20,
    "completion_tokens": 15,
    "total_tokens": 35
  }
}
```

#### Streaming Request

```bash
curl http://127.0.0.1:1337/v1/chat/completions \
  -H "Content-Type: application/json" \
  -d '{
    "model": "llama-3.2-3b-instruct",
    "messages": [
      {"role": "user", "content": "Tell me a short story"}
    ],
    "stream": true,
    "temperature": 0.8,
    "max_tokens": 200
  }'
```

Streaming responses use Server-Sent Events (SSE) format:

```
data: {"id":"chatcmpl-abc123","object":"chat.completion.chunk","created":1738193123,"model":"llama-3.2-3b-instruct","choices":[{"index":0,"delta":{"content":"Once"},"finish_reason":null}]}

data: {"id":"chatcmpl-abc123","object":"chat.completion.chunk","created":1738193123,"model":"llama-3.2-3b-instruct","choices":[{"index":0,"delta":{"content":" upon"},"finish_reason":null}]}

data: {"id":"chatcmpl-abc123","object":"chat.completion.chunk","created":1738193123,"model":"llama-3.2-3b-instruct","choices":[{"index":0,"delta":{"content":" a"},"finish_reason":null}]}

data: [DONE]
```

### Function/Tool Calling

Osaurus implements OpenAI‑compatible function calling via the `tools` array and optional `tool_choice` in the request. Local model templates receive the active tool schema; a named `tool_choice` narrows that schema to the requested function instead of adding a generic prompt directive. The server parses assistant outputs for top-level `tool_calls`, tolerating minor formatting (e.g., code fences).

Supported tool type: `function`.

Request with tools (non‑stream):

```bash
curl http://localhost:1337/v1/chat/completions \
  -H "Content-Type: application/json" \
  -d '{
    "model": "llama-3.2-3b-instruct",
    "messages": [
      {"role": "user", "content": "Weather in SF?"}
    ],
    "tools": [
      {
        "type": "function",
        "function": {
          "name": "get_weather",
          "description": "Get weather by city name",
          "parameters": {
            "type": "object",
            "properties": {"city": {"type": "string"}},
            "required": ["city"]
          }
        }
      }
    ],
    "tool_choice": "auto"
  }'
```

Example non‑streaming response (simplified):

```json
{
  "id": "chatcmpl-abc123",
  "object": "chat.completion",
  "created": 1738193123,
  "model": "llama-3.2-3b-instruct",
  "choices": [
    {
      "index": 0,
      "message": {
        "role": "assistant",
        "content": "",
        "tool_calls": [
          {
            "id": "call_1",
            "type": "function",
            "function": {
              "name": "get_weather",
              "arguments": "{\"city\":\"SF\"}"
            }
          }
        ]
      },
      "finish_reason": "tool_calls"
    }
  ]
}
```

Streaming with tool calls: Osaurus emits OpenAI‑style deltas. First a role delta, then for each tool call: an id/type delta, a function name delta, and one or more argument deltas (chunked). The final chunk has `finish_reason: "tool_calls"`, followed by `[DONE]`.

```
data: {"id":"chatcmpl-xyz","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"role":"assistant"}}]}

data: {"id":"chatcmpl-xyz","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function"}]}}]}

data: {"id":"chatcmpl-xyz","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"name":"get_weather"}}]}}]}

data: {"id":"chatcmpl-xyz","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"city\":\"SF\"}"}}]}}]}

data: {"id":"chatcmpl-xyz","object":"chat.completion.chunk","choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}

data: [DONE]
```

Tool execution loop: After receiving tool calls, execute them client‑side and continue the conversation by sending the tool results as `role: tool` messages with the corresponding `tool_call_id`.

```python
import json
from openai import OpenAI

client = OpenAI(base_url="http://127.0.0.1:1337/v1", api_key="osaurus")

tools = [{
    "type": "function",
    "function": {
        "name": "get_weather",
        "parameters": {
            "type": "object",
            "properties": {"city": {"type": "string"}},
            "required": ["city"],
        }
    }
}]

resp = client.chat.completions.create(
    model="llama-3.2-3b-instruct",
    messages=[{"role": "user", "content": "Weather in SF?"}],
    tools=tools,
    tool_choice="auto",
)

tool_calls = resp.choices[0].message.tool_calls or []
for call in tool_calls:
    args = json.loads(call.function.arguments)
    # Execute your function
    result = {"tempC": 18, "conditions": "Foggy"}
    followup = client.chat.completions.create(
        model="llama-3.2-3b-instruct",
        messages=[
            {"role": "user", "content": "Weather in SF?"},
            {"role": "assistant", "content": "", "tool_calls": tool_calls},
            {"role": "tool", "tool_call_id": call.id, "content": json.dumps(result)}
        ]
    )
    print(f"Answer: {followup.choices[0].message.content}")
```

Notes and limitations:

1. Only `function` tools are supported.
2. Assistant must return arguments as a JSON‑escaped string. The server also tolerates a nested `parameters` object and normalizes it.
3. The parser accepts common wrappers like code fences and an `assistant:` prefix.
4. `tool_choice` supports `"auto"`, `"none"`, and a specific function target object.
5. **Strict OpenAI semantics**: `/chat/completions` returns the model's `tool_calls` and stops — it does not execute them server-side. The client must run the tools and POST the results back in the next request. For autonomous server-side tool loops, use `POST /agents/{id}/run` instead.

### Server-side autonomous tool loops: `POST /agents/{id}/run`

When you want Osaurus to execute tools on your behalf (manage the iteration budget, stream tool-execution hints, and only return when the model is done), use the agent run endpoint. This is the path the in-app chat UI uses.

- It takes an access key (`Authorization: Bearer osk-v1…`). The approved `osaurus` command and Osaurus's own Shortcuts actions stand in for one.

- Each pending `tool_call` is executed against the registered `ToolRegistry` (sandbox, folder, MCP, plugin tools — everything the agent has access to).
- Independent tool calls within a single model turn run **in parallel**.
- The loop runs up to 30 iterations by default (Chat → Advanced → **Max Tool Attempts**, clamped to 120); if the budget is exhausted while still requesting tools, a notice is appended to the stream so the client sees a clear reason rather than a silent stop.
- Honors client-supplied `tools` (merged with the agent's always-loaded set) and `tool_choice` (defaults to `"auto"` when tools are present).
- Tools whose policy is **Ask** are declined (with a `rejected` envelope the model can explain) because no one can click an approval card for an HTTP caller. Two exceptions answer the card instead: your iPhone, and the approved `osaurus` command on this Mac when it sends `X-Osaurus-CLI-Approval-Session: <id>` (8–64 letters, digits, `-` or `_`). Such a run's cards still show in the app, and are also returned by `GET /approvals?session=<id>` and answered with `POST /approvals/{id}` (body `{"decision": "allow_once" | "allow_for_run" | "always_allow" | "deny", "session": "<id>"}`). Both need the command's `X-Osaurus-CLI-Token`; without any credential they answer `401`, and with a key instead of the token `403 cli_only`. `osaurus agent run` uses this.
- **Authenticated remote callers** (Osaurus [Secure Channel](SECURE_CHANNEL.md), agent-scoped) that drive an agent whose owner granted a **host workspace folder** also get host file tools (`file_read` / `file_write` / `file_edit`) confined to that folder. `shell_run` / `git_commit` / `file_undo` stay denied (see the deny list below), and loopback callers never mount it.

### Aggregating Osaurus tools through MCP

The Model Context Protocol endpoints let any MCP-aware harness connect and discover Osaurus tools without committing to the agent endpoint:

- `GET /mcp/tools` — list registered tools as MCP `Tool` definitions
- `POST /mcp/call` — invoke a tool by name with structured arguments

Combine `/chat/completions` (your harness's own tool loop) with `/mcp/tools` + `/mcp/call` (Osaurus tool surface) to keep both sides authoritative.

For a stdio MCP client, `osaurus mcp` proxies the same tools, and `osaurus mcp --workflows` adds your installed workflows as `workflow_<name>` tools plus `workflow_run_status`. `osaurus mcp install --client cursor|claude-code|claude-desktop|codex` writes the client's config.

### Workflows — `GET /workflows`, `POST /workflows/{id}/run`

Owner-only routes (this Mac, or the owner over the Secure Channel):

- `GET /workflows` — installed workflows: `id`, `name`, `summary`, `tool_name`, `input_schema`, `needs_setup`, and `setup_summary` when it does.
- `POST /workflows/{id}/run` — body `{"input": {...}}`. Only Osaurus's own Shortcuts actions and the approved `osaurus` command may start a run; anyone else gets `403 app_only`. Returns the run, including `run_id` and `status`.
- `GET /workflows/runs` — recent runs, newest first (`?workflow=<id>`, `?limit=<n>`).
- `GET /workflows/runs/{id}` — one run's status, output or error, and the form it waits on.
- `POST /workflows/runs/{id}/cancel` — stops a run (`404 run_not_found`, `409 run_finished`).

`osaurus workflow list | run | status | runs | cancel` wraps these.

#### External surface deny list

Folder write and shell tools are **denied to external surfaces by default** — neither `/mcp/call` nor the `/agents/{id}/run` loop will execute `file_write`, `file_edit`, `file_undo`, `shell_run`, or `git_commit`, even while a working folder is open in the app and those tools are registered process-wide. `/mcp/call` returns `403` with `{"error": "tool_not_exposable"}`, the agent loop hands the model a structured `rejected` envelope, and the denied names are hidden from `GET /mcp/tools` listings. Rationale: these routes are reachable by any credentialed caller (an access key, the approved `osaurus` CLI, a harness token), so an external caller could otherwise rewrite the user's files or run arbitrary shell commands through the open folder session. Write access from outside the app otherwise goes through the sandbox (`sandbox_*` tools on sandboxed agents), which is isolated by construction.

The same deny list covers the knowledge/skill mutation tools (`write_knowledge`, `edit_knowledge`, `delete_knowledge`, `update_skill`), every `agent_channel_*` tool, and every built-in Apple app tool (`calendar_*`, `reminders_*`, `contacts_*`, `notes_*`, `mail_*`, `messages_*`, `location_*`, `maps_*`, `music_*`, `shortcuts_*`). The Apple tools are per-agent, approval-gated, and backed by the user's TCC grants, none of which an external caller can be shown; drive them through an agent in the app instead. See [APPLE_APPS.md](APPLE_APPS.md).

**One narrow exception — per-agent host workspace.** When an **authenticated remote** caller (Osaurus [Secure Channel](SECURE_CHANNEL.md), agent-scoped key — never loopback, plaintext, `/mcp/call`, or a cross-agent key) drives an agent that has a **working folder** (Agent → Abilities → Overview → Working Folder, or picked with the chat Folder chip), the `/agents/{id}/run` loop may execute `file_write` and `file_edit`, confined to that folder by the folder tools' own root. `file_read` is always permitted; `shell_run`, `git_commit`, and `file_undo` stay denied even then. The folder root is bound (as a task-local) only after the secure-transport, built-in, and agent-scope gates pass, so the relaxation is unreachable from any untrusted surface.

### Chats: `GET /chats`, `GET|PATCH|DELETE /chats/{id}`

The owner's chats for the owner's own devices and tools (a phone on the LAN or behind a reverse proxy, a local script). Implementation: `Networking/ChatMetadataListing.swift` (the list and the chat row) and `Networking/ChatsAPI.swift` (everything else).

| Route | Does |
| --- | --- |
| `GET /chats` | Chat rows, newest first (`updated_since`, `include_archived`, `limit` up to 1000, `q` up to 200 characters). |
| `GET /chats/{id}` | The row plus its turns, newest first, paged with `before=<turn id>` and `limit` (default 50, max 200; max 20 with `detail=full`); `next_before` is the next cursor. `detail=full` adds thinking, tool bodies and document text. |
| `GET /chats/{id}/turns/{turn}/images/{n}` | One image's bytes with its `Content-Type`. |
| `PATCH /chats/{id}` | Any of `title`, `archived`, `pinned`, through `ChatSessionsManager.rename`, `setArchived`, `setPinned` (the sidebar's calls). Returns the row. |
| `DELETE /chats/{id}` | `ChatWindowManager.deleteSession`, the sidebar's Delete. `204`; `409` while it replies. |
| `POST /chats/{id}/truncate` | `{"from_turn_id": ...}` drops that turn and the rest (an open chat through `ChatSession.deleteTurn`). From the first turn the chat stays, without turns. Returns `{"chat": row, "removed": n}`; `409` while it replies; `500` when the turns could not be deleted. |
| `GET /chats/{id}/context` | The Sync `ai.osaurus.context-usage/1` record (`SyncContextUsage.Record`), unchanged. |
| `GET /projects` | `chat_projects`: the Mac's projects, `{"projects": [{"project_id", "name", "default_agent_id", "folder": {"folder_id", "name", "hint"}, "chat_count", "updated_at"}]}`. Never a path, instructions or knowledge. |
| `PUT /chats/{id}/project` | `chat_projects`: `{"project_id": ...}` or `null`, through `ChatSessionsManager.setProject`. Returns the row. `409 confirmation_required` lists in `error.confirm` what the project changes (`project_instructions`, `project_knowledge`, `project_memory`, `project_shares_chat`, `project_folder`) and `error.digest`; send both back as `confirm` and `digest`. The digest stands for the project's contents too, so a change in between asks again. `409 chat_open_to_others` for a chat a channel, plugin, webhook, mail or paired peer can write in or read, and for every helper's chat (`ChatProjectsFeature.isOwnersAlone`). Whoever holds an all-agents key counts as the owner, an outside service that passes on other people's messages too: such a service needs an agent-scoped key. The chat's folder and the agent's sandbox and permissions never change. |
| `GET /chats/{id}/export` | `chat_export`: the chat as Markdown (`ChatSessionExporter.markdown`), at most 10 MB, with what `detail=full` shows: no system turns, secrets masked by the same `ToolDetailMask` in every text (names of attachments and of the agent too; `503 secrets_unreadable` when one can't be read), data folder paths relative, tool texts cut at 64 KB, 50 calls a turn. The Mac's own export is unchanged. |
| `GET /chats/{id}/turns/{turn}/tool_calls` | `chat_tool_details`: a turn's tool calls in full detail, `offset` (0 to 99999) and `limit` (1 to 50, default 50): `{"tool_calls": [...], "tool_calls_total": n}`, for workspace chats too. `404 turn_not_found`, `503 secrets_unreadable`. |
| `/chats/{id}/messages`, `/events`, `/stop` | Queue a message, follow the chat live, stop its reply: [CHAT_MESSAGES.md](CHAT_MESSAGES.md). `404` until released. |

**Auth.** `/chats` is in `ownerChannelRoutes`, so a remote owner key goes through the Secure Channel: in plain HTTP from another machine, or through the relay, `426 secure_channel_required`, reads and writes alike. Every per-chat route (`/chats/{id}` and below) takes only the all-agents key, on loopback (including a reverse proxy on this Mac forwarding to `127.0.0.1`) or inside the Secure Channel, with no browser `Origin` (`callerMayReadChatContent`: `callerAccessKeyIsMaster`, no `hasBrowserOrigin`, `isSecureChannel` or `isLoopbackConnection`). The approved `osaurus` CLI token, the in-app token and the key from a browser page (a listed origin included) get `403 owner_key_required`: the CLI token is a file any process running as the user can read, an agent's shell included. `GET /chats` still takes the owner callers `callerOwnsThisMac` allows, the CLI and in-app tokens on physical loopback included, but for those two `q` matches titles only, so the list cannot probe message text. Agent-scoped keys are refused at the gate (`403 agent_scope_denied`): legacy keys by the owner-only roots in `legacyAgentScopedKeyMayReach`, workspace keys by their allowlist. Unlisted browser origins get `403 browser_origin_refused`. The routes reach only chats `GET /chats` lists. `DELETE` and `truncate` answer `409` while the chat is replying.

**The chat row** adds `model` (`selectedModel`, `null` when none) and, for an agent whose effective runtime is a Claude Code harness, `coder_model` (`ClaudeCodeAgentConfig.resolvedModel`) and `effort` (`resolvedEffort`, `null` when unset); both `null` for other agents. They are the agent's settings now (`AgentManager.effectiveClaudeCodeConfig`), not a record of the run. Once the phone queue is released ([CHAT_MESSAGES.md](CHAT_MESSAGES.md)), `replying` and `reply_id` say whether a reply is being written now, wherever it began (`ChatReplies`), to callers who may read the chat: the CLI and in-app tokens never get them.

**Phone features** (`Networking/Parity/`). What the phone can do beyond these routes is one file per feature there and one line in `ParityFeatures.table`; the comments in `ParityFeature.swift` say how one plugs in. That line turns on its routes, chat row fields, fields of `GET /chats/{id}`, stream events and flag. All its routes pass the gate of `/chats/{id}`, and the key must also be on this Mac's own list (`403 key_not_accepted`; `503 key_list_unreadable` while that can't be read). Routes that change a chat another Mac answers get `409 session_hosted_elsewhere`. A feature with `needsMessageQueue` stays hidden until `chat_messages` is released. `chat_todo` adds `todo` beside `chat` in `GET /chats/{id}` (`null` without a list and in chats on another runtime; missing while a stored secret can't be read): `{"items": [{"id", "text", "status"}], "updated_at", "truncated"}`, read from the transcript.

**Tool details** (`chat_tool_details`). The calls Claude Code, Pi or a remote agent made are not in the transcript. `ChatToolTraces` keeps them beside it, one file per turn in `chat-history/tool-details/` under the at-rest encryption policy, and `tool_calls` lists them after the turn's native calls; `tool_calls_total` on every turn counts both. Under `detail=full` a call also has `duration_ms` and, for a Claude Code `Edit`, `Write` or `NotebookEdit` that succeeded, `changes`: `[{"path", "kind": "created" or "modified", "added", "removed", "diff", "truncated"}]`. Arguments, results and diffs exist for Claude Code only (`ClaudeCodeToolResults`), of `Read` only the number of lines, and nothing of what a subagent does. They are masked (`ToolDetailMask`: every secret stored for the agent or for all agents, known key formats, values of names like `API_KEY` or `db.password`) before they are kept, then cut: 16 KB per argument text, 64 KB for all arguments and for the output, 32 KB per diff, 500 calls and 2 MB per turn, 256 MB for all chats, oldest first. While a stored secret can't be read (`ToolSecrets`), a call keeps only its name, status and duration (`truncated: true`), for good. Saved once, when the reply is over and after its transcript: a crash during a reply loses them with the reply. The end of a reply waits for masking at most `replyWait`; what takes longer follows. Deleted with the turn or chat, never synced, exported or sent to a model. The Mac's own window does not show them. Masking cannot find a secret without a known format, name or value.

**Activity counts** (`chat_activity_counts` in `GET /agents/{id}` features). Every row has `waiting_messages` (integer: `ChatRelayService.waitingCounts`) and `running_subagents` (integer or `null`: `RunningSubagentStore.counts`), the stores the sidebar badges read. A harness chat's number comes from its stream (`ClaudeCodeSubagentTracker`: agent tasks in `background_tasks_changed` plus `Agent`/`Task` calls with no result, not shell commands); an Osaurus chat's from its running `SubagentSession` runs (spawn, delegation, computer use, browser use; not image or video generation). `null` means the app cannot tell: a harness that does not report subagents (pi), or a chat served by another Mac.

**Activity marks** (`chat_activity` in `GET /agents/{id}` features). For callers who may read chat content (`callerMayReadChatContent`), every row also has `activity` (`"working"`, `"waiting"`, `"failed"` or `null` when idle: `SessionActivityMonitor.indicators`, waiting before failed before working) and `failed_at` (ISO 8601 time of the kept failure, else `null`; it can be set while `activity` is `"waiting"`). Other callers get neither key. They do not depend on the phone queue's release. No reason or error text is sent, and a `GET` clears nothing.

**Search.** `GET /chats?q=` (trimmed, at most 200 characters, else `400`; blank means no filter) keeps a chat when its title contains `q` (case and diacritic insensitive) or, for an all-agents key caller only (`callerMayReadChatContent`), when `ChatSessionStore.sessionIds(withContentContaining:)` finds it: the Sync store's full-text index the All chats page uses, so message matching follows that index's tokenization (which can differ from a plain substring match) and reads at most 1000 hits, so a very common word can miss chats. It combines with `updated_since`, `include_archived` and `limit`. Cost: one indexed query plus the metadata load `GET /chats` already does; no transcript is loaded.

**What a turn carries.** `id`, `role`, `created_at`, `text` (as Sync sends it: data folder paths relative), `tool_calls` (`id`, `name`, `status`: `ok`, `error`, `pending`) and `images` (`index`, `mime`, `size`, `url`). By default never thinking, tool arguments or output, attachment document text, folder paths or secrets. `detail=full` adds `thinking` and `thinking_truncated`, tool `arguments`, `output` and `truncated`, and `documents` (`filename`, `size`, `text`, `truncated`): `ChatTurnData.thinking` (never `reasoningEncrypted` or provider thinking blocks), arguments through `SyncHostPaths.relativeToDataFolder`, output through `SyncHostPaths.toolResult`, document text from `Attachment.loadDocumentContent`, each cut at 64 KB of UTF-8 on a character boundary (`ChatsAPI.cappedText`). Thinking and tool arguments and output first go through `ToolDetailMask`, off the main thread, with known key formats, values of telling names and every secret stored for the chat's agent and for all agents, allowed in the sandbox or not (`CredentialResolver.storedSecrets`), so one a tool printed comes back as `[REDACTED:NAME]`, also when it stands in JSON, was cut off, or is shown line by line. When a stored secret can't be read, `detail=full` answers `503 secrets_unreadable`, as `/tool_calls` and `/export` do. A full page holds at most `maxFullTurnLimit` (20) turns, a larger `limit` clamped; a full turn at most `maxFullToolCalls` (50) calls and `maxFullDocuments` (50) documents, with the turn's `truncated` set when either was cut. Every page stops before the turn that would take it past `maxResponseBytes` (8 MB, never before its first turn); `next_before` is then the last turn sent, so the next page starts at the first turn left out. A document whose blob hash is not 64 lowercase hex characters is left out; `AttachmentBlobStore.read`, `exists` and `delete` refuse such a hash too (`isValidHash`), so a synced reference cannot name a file outside the blob folder. Attachment paths are never sent; `filename` is the last path component. Only paths into the Osaurus data folder are rewritten: a path the user, model or a tool wrote elsewhere (a working folder, say) stays as written. Tool-result turns are folded into the call that made them; system turns are not listed. Images are the turn's image attachments, then images it generated or shared (`SessionTurnImages`), so files outside Osaurus's generated-images and artifacts folders are never served.

Example `GET /chats/{id}?limit=1`:

```json
{"chat": {"id": "9BBCC2DE-0F7A-4C1B-9E55-2D0C8B1A7E10", "title": "Trip plan",
  "agent_id": "00000000-0000-0000-0000-000000000001", "agent_name": "Osaurus",
  "created_at": "2026-12-22T23:12:48.920Z", "updated_at": "2026-12-22T23:20:58.921Z",
  "archived": false, "pinned": false, "source": "chat", "project_id": null,
  "waiting_messages": 0, "running_subagents": 0, "activity": null, "failed_at": null},
 "turns": [{"id": "5C0E2F4A-...", "role": "assistant", "created_at": "2026-12-22T23:20:58.900Z",
  "text": "Here is the plan.", "tool_calls": [{"id": "call_1", "name": "web_search", "status": "ok"}], "images": []}],
 "next_before": "5C0E2F4A-..."}
```

The full field list for every route is in the in-app guide, `Resources/Guide/guide-server-api.md` (Chat endpoints).

### Session Grouping (`session_id`)

Provide a `session_id` to group requests into one logical conversation. It is **not** a cache key — KV cache reuse is automatic and content-addressed (see the next section). What `session_id` does control:

- Persisted conversation history for agent-backed requests.
- Per-session tool state: the system-prompt prefix (manifest, SOUL, always-loaded tool names) is frozen on the first compose for a session, and tools loaded mid-session via `capabilities_load` are re-included on later requests with the same `session_id`. This keeps the prompt prefix byte-stable, which is what lets the content-addressed cache hit.

Example follow-up turn using the same `session_id`:

```bash
curl http://127.0.0.1:1337/v1/chat/completions \
  -H "Content-Type: application/json" \
  -d '{
    "model": "llama-3.2-3b-instruct",
    "session_id": "my-session-1",
    "messages": [
      {"role": "user", "content": "And one more detail, please."}
    ]
  }'
```

Keep `session_id` stable per conversation and per model. Omitting it never disables KV reuse — identical prompt prefixes still share cached blocks — but session tool bookkeeping (frozen prefix, `capabilities_load` persistence) won't apply.

### Prefix Caching and `prefix_hash`

KV cache reuse across requests is **automatic and content-addressed** — Osaurus delegates prefix cache management to vmlx-swift's `CacheCoordinator`. Two requests that share the same prefix tokens (system prompt, tools, prior turns) automatically share the cached KV blocks. There is no client-side opt-in or cache key to manage.

For visibility, every response carries a `prefix_hash` field — a stable hash of the system prompt + canonical tool schemas that produced this generation. Clients can use it to detect when the system prefix changed across requests:

```json
{ "prefix_hash": "a1b2c3d4e5f67890..." }
```

`prefix_hash` is informational only — passing it back to the server has no effect. Keep `session_id` stable per conversation so session tool bookkeeping groups correctly; cache reuse itself does not depend on it.

### Thinking Budget

A reasoning model can spend its whole output allowance thinking. To cap how many tokens one reasoning block may use, send a budget with the request:

| Endpoint | Field |
|----------|-------|
| `POST /chat/completions` | `thinking_token_budget` (integer), or `reasoning: {"max_tokens": N}`. When both are sent, `thinking_token_budget` wins. |
| `POST /responses` | `reasoning: {"max_tokens": N}` |
| `POST /messages` (Anthropic) | `thinking: {"type": "enabled", "budget_tokens": N}` |

```bash
curl http://127.0.0.1:1337/v1/chat/completions \
  -H "Content-Type: application/json" \
  -d '{
    "model": "qwen3.6-35b-a3b-mxfp4",
    "messages": [{"role": "user", "content": "Plan a three-step refactor."}],
    "thinking_token_budget": 300
  }'
```

The budget must be a positive integer; `0` or a negative value returns `400`. When the budget is spent, the runtime requires the model's reasoning close token once and stops the block from reopening. Until then, sampling is untouched. `max_tokens` / `max_output_tokens` remain the total output cap and are never turned into a thinking budget. API requests do not inherit the in-app chat's thinking settings, so no budget applies unless the request sends one.

Every response to a request that carried a budget says whether it was applied:

- Chat Completions: `generation_metrics.reasoning_budget`. When streaming, it arrives in the `generation_metrics` chunk after the finish chunk, even without `stream_options.include_usage`.
- Responses: `generation_metrics.reasoning_budget` on the response object, including the terminal `response.completed` / `response.incomplete` event when streaming.
- Anthropic Messages: `usage.reasoning_budget`. When streaming, it is in the final `message_delta` usage.

```json
"reasoning_budget": { "requested_tokens": 300, "applied": true }
```

`applied: false` means the request was accepted and ran without a cap. This happens when:

- the model is not a local reasoning-tag model (its tokenizer has no recognized reasoning close tag such as `</think>`);
- the prompt does not open a reasoning block and the vocabulary has no open tag the model could emit;
- the request is routed to a remote provider (the budget is not forwarded upstream).

One exception: a streaming `/responses` request served by a remote provider's native Responses stream forwards that provider's events unchanged, so its terminal event has no `reasoning_budget` key. Requests without a budget get no `reasoning_budget` key. While a budget is active, speculative decoding (native MTP, DFlash, and other drafters) falls back to plain autoregressive decode for that request, so tokens per second may drop. A process-level `VMLX_REASONING_BUDGET` environment variable, if set, overrides the request value.

### Chat Templates

Osaurus defers chat templating to MLX `ChatSession`, which uses the model's configuration to format prompts. System messages are combined and passed as `instructions`; user content is supplied as the prompt to `respond/streamResponse`.

## Model Naming

Models are automatically named based on their display names in ModelManager. The API converts the model names to lowercase and replaces spaces with hyphens. For example:

| Downloaded Model                 | API Model Name                     |
| -------------------------------- | ---------------------------------- |
| Gemma 4 E2B it 4bit              | gemma-4-e2b-it-4bit                |
| Gemma 4 E4B it 4bit              | gemma-4-e4b-it-4bit                |
| Gemma 4 26B A4B it JANG 2L       | gemma-4-26b-a4b-it-jang_2l         |
| Gemma 4 31B it JANG 4M           | gemma-4-31b-it-jang_4m             |
| Qwen3.5 35B A3B JANG 2S          | qwen3.5-35b-a3b-jang_2s            |
| Qwen3.5 122B A10B JANG 4K        | qwen3.5-122b-a10b-jang_4k          |
| gpt oss 20b MLX 8bit             | gpt-oss-20b-mlx-8bit               |

## Usage with OpenAI Python Library

You can use the official OpenAI Python library with Osaurus:

```python
from openai import OpenAI

# Point to your local Osaurus server
client = OpenAI(
    base_url="http://127.0.0.1:1337/v1",  # Use /v1 for OpenAI client compatibility
    # Loopback inference accepts a placeholder. Use a real Settings access key
    # when network exposure or relay access is enabled, or for routes beyond
    # inference (agents, /mcp/*, /admin/config/*).
    api_key="osaurus-local"
)

# List available models
models = client.models.list()
for model in models.data:
    print(model.id)

# Create a chat completion
response = client.chat.completions.create(
    model="llama-3.2-3b-instruct",
    messages=[
        {"role": "system", "content": "You are a helpful assistant."},
        {"role": "user", "content": "What is the capital of France?"}
    ],
    temperature=0.7,
    max_tokens=100
)

print(response.choices[0].message.content)

# Stream a response
stream = client.chat.completions.create(
    model="llama-3.2-3b-instruct",
    messages=[
        {"role": "user", "content": "Write a haiku about coding"}
    ],
    stream=True
)

for chunk in stream:
    if chunk.choices[0].delta.content is not None:
        print(chunk.choices[0].delta.content, end="")
```

## Open Responses API

Osaurus supports the [Open Responses](https://www.openresponses.org) specification, providing a semantic, item-based API format for multi-provider interoperability.

### 3. Responses - `POST /responses` (also available at `POST /v1/responses`)

Generate responses using the Open Responses format.

#### Non-streaming Request

```bash
curl http://127.0.0.1:1337/v1/responses \
  -H "Content-Type: application/json" \
  -d '{
    "model": "llama-3.2-3b-instruct",
    "input": "Hello, how are you?",
    "instructions": "You are a helpful assistant."
  }'
```

Example response:

```json
{
  "id": "resp_abc123",
  "object": "response",
  "created_at": 1738193123,
  "status": "completed",
  "model": "llama-3.2-3b-instruct",
  "output": [
    {
      "type": "message",
      "id": "item_xyz789",
      "status": "completed",
      "role": "assistant",
      "content": [
        {
          "type": "output_text",
          "text": "I'm doing well, thank you for asking! How can I help you today?"
        }
      ]
    }
  ],
  "usage": {
    "input_tokens": 20,
    "output_tokens": 15,
    "total_tokens": 35
  }
}
```

#### Streaming Request

```bash
curl http://127.0.0.1:1337/v1/responses \
  -H "Content-Type: application/json" \
  -d '{
    "model": "llama-3.2-3b-instruct",
    "input": "Tell me a short story",
    "stream": true
  }'
```

Streaming responses use Server-Sent Events with semantic event types:

```
event: response.created
data: {"type":"response.created","sequence_number":1,"response":{...}}

event: response.in_progress
data: {"type":"response.in_progress","sequence_number":2,"response":{...}}

event: response.output_item.added
data: {"type":"response.output_item.added","sequence_number":3,"output_index":0,"item":{...}}

event: response.output_text.delta
data: {"type":"response.output_text.delta","sequence_number":4,"item_id":"item_xyz","delta":"Once"}

event: response.output_text.delta
data: {"type":"response.output_text.delta","sequence_number":5,"item_id":"item_xyz","delta":" upon"}

event: response.output_text.done
data: {"type":"response.output_text.done","sequence_number":10,"item_id":"item_xyz","text":"Once upon a time..."}

event: response.output_item.done
data: {"type":"response.output_item.done","sequence_number":11,"output_index":0,"item":{...}}

event: response.completed
data: {"type":"response.completed","sequence_number":12,"response":{...}}

data: [DONE]
```

#### Structured Input

For multi-turn conversations, use structured input items:

```bash
curl http://127.0.0.1:1337/v1/responses \
  -H "Content-Type: application/json" \
  -d '{
    "model": "llama-3.2-3b-instruct",
    "input": [
      {"type": "message", "role": "user", "content": "What is 2+2?"},
      {"type": "message", "role": "assistant", "content": "2+2 equals 4."},
      {"type": "message", "role": "user", "content": "And 3+3?"}
    ]
  }'
```

#### Tool Calling with Open Responses

```bash
curl http://127.0.0.1:1337/v1/responses \
  -H "Content-Type: application/json" \
  -d '{
    "model": "llama-3.2-3b-instruct",
    "input": "What is the weather in San Francisco?",
    "tools": [
      {
        "type": "function",
        "name": "get_weather",
        "description": "Get weather by city name",
        "parameters": {
          "type": "object",
          "properties": {"city": {"type": "string"}},
          "required": ["city"]
        }
      }
    ]
  }'
```

Tool call response:

```json
{
  "id": "resp_abc123",
  "object": "response",
  "status": "completed",
  "output": [
    {
      "type": "function_call",
      "id": "item_xyz",
      "status": "completed",
      "call_id": "call_123",
      "name": "get_weather",
      "arguments": "{\"city\":\"San Francisco\"}"
    }
  ]
}
```

To continue after a tool call, include the function output:

```bash
curl http://127.0.0.1:1337/v1/responses \
  -H "Content-Type: application/json" \
  -d '{
    "model": "llama-3.2-3b-instruct",
    "input": [
      {"type": "message", "role": "user", "content": "What is the weather in SF?"},
      {"type": "function_call_output", "call_id": "call_123", "output": "{\"temp\": 65, \"conditions\": \"Foggy\"}"}
    ]
  }'
```

### Open Responses Request Parameters

| Parameter | Type | Description |
|-----------|------|-------------|
| `model` | string | Model identifier (required) |
| `input` | string or array | Input text or array of input items (required) |
| `stream` | boolean | Enable streaming (default: false) |
| `instructions` | string | System prompt |
| `tools` | array | Available tools/functions |
| `tool_choice` | string/object | Tool selection mode ("auto", "none", "required") |
| `temperature` | float | Sampling temperature |
| `max_output_tokens` | integer | Maximum tokens to generate |
| `top_p` | float | Top-p sampling parameter |
| `top_k` | integer | Optional Osaurus extension; 0 disables this filter |
| `min_p` | float | Optional Osaurus extension for minimum-probability sampling |
| `seed` | integer | Optional Osaurus/compatible-endpoint extension; 0 is explicit |
| `repetition_penalty` | float | Optional Osaurus extension; finite and greater than 0, independent of additive frequency/presence penalties |
| `enable_thinking` | boolean | Optional explicit model-template thinking control |
| `reasoning.max_tokens` | integer | Optional Osaurus extension: positive cap on reasoning tokens. See [Thinking Budget](#thinking-budget) |
| `chat_template_kwargs` | object | Model-defined JSON variables passed to its own chat template |

Omitted extensions preserve the existing model and request defaults. These extensions are not promises that an upstream Responses provider supports them: compatible routes forward supported values, and routes without a representation reject explicit unsupported controls before inference. Chat Completions also accepts `seed`, `repetition_penalty`, and `chat_template_kwargs`.

Template variables preserve nested objects, arrays, `null`, `false`, and zero. Explicit typed thinking/reasoning options take precedence over their template aliases. Request-owned `messages`, `tools`, and `add_generation_prompt`, tokenizer-owned special-token variables, and internal transport markers cannot be overridden at the top level. Template errors are returned rather than replaced with a generic chat prompt.

---

## Memory API

Osaurus provides a persistent memory system that can be used by the app chat and agent APIs. The v2 system distills sessions in the background, then composed agent context includes one compact memory block (~800 tokens by default) holding only the facts, episodes and transcript excerpts relevant to the user's message, or nothing when none are. See [docs/MEMORY.md](MEMORY.md) for the full architecture.

### Agent Context and `/chat/completions`

`POST /chat/completions` is a strict OpenAI-compatible inference endpoint. It does not inject Osaurus agent prompts, memory, skills, or tools into the request. Client-supplied `messages`, `tools`, and `tool_choice` are passed through as the server-side inference contract.

Use these surfaces when you want Osaurus-composed agent context:

- App chat windows: system prompt, memory, folder/sandbox context, selected skills, and tools are composed by the app before inference.
- `POST /agents/{id}/run`: runs a server-side autonomous agent loop with that agent's context and tool execution.
- Plugin host inference APIs: carry the plugin's active agent context by design.

`/chat/completions` calls are not saved as chats. Insights records each one (request, response, model, tokens). `X-Osaurus-Agent-Id` is only checked against an agent-scoped key's agent; it is not a prompt/context injection switch.

Strict pass-through example:

```bash
curl http://127.0.0.1:1337/chat/completions \
  -H "Content-Type: application/json" \
  -d '{
    "model": "your-model-name",
    "messages": [
      {"role": "user", "content": "Answer using only these messages."}
    ]
  }'
```

With the OpenAI Python SDK:

```python
from openai import OpenAI

client = OpenAI(
    base_url="http://127.0.0.1:1337/v1",
    api_key="osaurus",
)

response = client.chat.completions.create(
    model="your-model-name",
    messages=[{"role": "user", "content": "Answer using only these messages."}],
)
print(response.choices[0].message.content)
```

### Memory Ingestion — `POST /memory/ingest`

Bulk-ingest conversation turns. Osaurus inserts each turn into the transcript and then, unless `skip_extraction` is set, **distills synchronously and waits for the result** before responding: it forces an on-demand cold load of the core model if it isn't already resident, runs the single distillation LLM call, and reports the outcome. A cold load can take tens of seconds for a larger core model, so allow a long client timeout (the server applies no idle cutoff on this path). Distillation produces an episode and (when warranted) a small set of pinned facts.

```bash
curl http://127.0.0.1:1337/memory/ingest \
  -H "Content-Type: application/json" \
  -d '{
    "agent_id": "my-agent",
    "conversation_id": "session-1",
    "turns": [
      {"user": "Hi, my name is Alice", "assistant": "Hello Alice! Nice to meet you."},
      {"user": "I work at Acme Corp", "assistant": "Got it, you work at Acme Corp."}
    ]
  }'
```

| Parameter | Type | Description |
|-----------|------|-------------|
| `agent_id` | string | Identifier for the agent whose memory is being populated (required). A UUID is canonicalized (uppercased) to match the agent's recall key. |
| `conversation_id` | string | Identifier for the conversation session (required) |
| `turns` | array | Array of turn objects, each with `user` and `assistant` string fields (required) |
| `session_date` | string | Optional ISO 8601 date for the whole batch (used as the episode timestamp) |
| `skip_extraction` | bool | When `true`, only insert transcript rows; skip distillation (and the synchronous wait) |

Response:

```json
{"status": "ok", "turns_ingested": 2, "distillation": "distilled", "episode_id": 42}
```

`distillation` is the outcome token (omitted when `skip_extraction` is set): `distilled`, `no_signals`, `skipped:<reason>`, `empty:<reason>`, `dead_letter:<attempts>`, or `error:<message>`. `episode_id` is present only when an episode was written. Re-ingesting the same `conversation_id` is idempotent (prior pending signals + episodes for that conversation are cleared first), so re-runs yield exactly one active episode instead of duplicates. See [docs/MEMORY.md](MEMORY.md#memory-ingestion--post-memoryingest) for the full outcome table.

### Memory Context — `POST /memory/context`

Returns the memory block a composed agent turn would inject for a message, without running inference. Use it to debug recall or to score retrieval in a benchmark. Owner-only: takes the master key or the approved `osaurus` CLI token.

```bash
curl http://127.0.0.1:1337/memory/context \
  -H "Content-Type: application/json" \
  -d '{"agent_id": "my-agent", "query": "Where does my sister live?"}'
```

| Parameter | Type | Description |
|-----------|------|-------------|
| `agent_id` | string | Agent whose memory is read (required). A UUID is canonicalized like `/memory/ingest`. |
| `query` | string | The user message to recall for (required) |
| `project_id` | string | Optional project UUID, to include that project's memory |

Response:

```json
{
  "agent_id": "my-agent",
  "context": "Current date: …\n\n## Things I remember\n- [2026-12-08] The user's sister lives in Tromsø.",
  "tokens": 24,
  "sections": ["Things I remember"],
  "latency_ms": 12,
  "candidates": [
    {"lane": "pinned", "rank": 0, "lexical": 0.5, "vector": 0.18, "fused": 0.09, "outcome": "injected", "line": "- [2026-12-08] The user's sister lives in Tromsø."}
  ]
}
```

`candidates` lists every hit the planner considered: `lane` is `pinned`, `episode` or `transcript`; `outcome` is `injected`, `belowThreshold` or `overBudget`; `vector` is absent when the hit came from text search (vector search is skipped while a local MLX model is loaded). It is omitted when memory is off for the agent. `external` (`provider`, `injected`, `latency_ms`, `error`) is present when an External Memory Provider is on. Returns `503 memory_disabled` when memory is off globally.

### List Agents — `GET /agents`

Returns all configured agents along with their `memory_entry_count`. Use this to discover agent IDs for the `X-Osaurus-Agent-Id` header. The count reflects stored memory (distilled episodes + active pinned facts), so it is non-zero once an agent has any distilled sessions even when no pinned facts were promoted.

```bash
curl http://127.0.0.1:1337/agents
```

Example response:

```json
{
  "agents": [
    {
      "id": "00000000-0000-0000-0000-000000000001",
      "name": "Osaurus",
      "description": "Default assistant",
      "default_model": null,
      "supports_vision": false,
      "is_built_in": true,
      "memory_entry_count": 42,
      "created_at": "2025-01-01T00:00:00Z",
      "updated_at": "2025-01-01T00:00:00Z"
    }
  ]
}
```

`supports_vision` reflects whether the agent's effective model is a VLM, so clients can show or hide image-attach UI without round-tripping the model registry.

---

## Owner Model, Coder and Artifact Routes

For the owner's own clients (a phone, a script): the Mac's model picker, a model's options, favourites, a Claude Code agent's model and skills, and files agents shared. Every answer comes from the same source the Mac's own control reads. All paths also answer under `/v1` and `/api`.

**Who may call.** These are locked routes: a caller needs an all-agents access key, the approved `osaurus` command's token, or the app's own token; without one they return `401`. A browser `Origin` not listed by name in Allowed Origins gets `403 browser_origin_refused`. Per route:

| Route | All-agents key | Agent-scoped key |
|---|---|---|
| `GET /models/picker`, `POST /models/options` | yes, plain HTTP from anywhere | `403 owner_only` |
| `PUT /models/options`, `PUT /models/favorites` | yes; a remote caller over plain HTTP gets `426 secure_channel_required`, as for every owner write | `403 owner_only` |
| `GET /agents/{id}/coder-model` | yes; as every `/agents` route, a remote caller needs the Secure Channel (`426`) | its own agent only (`403 agent_scope_denied` otherwise), also over the Secure Channel |
| `GET /agents/{id}/coder-skills` | yes (same as above) | `403 owner_only` |
| `PUT /agents/{id}/coder-model` | yes (same as above) | `403 owner_only` |
| `GET /agents/{id}/model`, `PUT /agents/{id}/model` | yes (same as above) | `403 owner_only` |
| `GET /artifacts/{context id}/{filename}` | yes; a remote caller needs the Secure Channel (`426`) | `403 owner_only` |
| `GET /agents/{id}/tools`, `GET /agents/{id}/avatar` | yes; a remote caller needs the Secure Channel (`426`) | `403 owner_only` |
| `GET /approvals`, `POST /approvals/{id}` (no `session`) | yes, with no browser `Origin`; a remote caller needs the Secure Channel (`426`). The command's and the app's tokens get `403` | `403` |

A caller on this Mac (a reverse proxy forwarding to `127.0.0.1` while network exposure is off) counts as local; forwarding headers such as `X-Forwarded-For` play no part in the decision. Route errors are `{"error": "<code>", "message": "<text>"}`.

### Model Picker: `GET /models/picker`

The rows the Mac's composer picker lists (chat models, ready on-device image models and available cloud image models), in its tab order, and the favourites, oldest first. The iPhone's Sync model list is built by the same function.

```json
{
  "favorites": ["local\u001fmlx-community/Qwen3-8B-4bit"],
  "models": [
    {
      "id": "mlx-community/Qwen3-8B-4bit",
      "name": "Qwen3 8B",
      "provider": "Local Models",
      "source": "local",
      "tab": "local",
      "tab_title": "Local",
      "favorite_key": "local\u001fmlx-community/Qwen3-8B-4bit",
      "kind": "chat",
      "available": true,
      "vision": false,
      "thinking": true,
      "edits": false,
      "encrypted": false,
      "params": "8B",
      "quantization": "4bit",
      "context_length": 40960
    }
  ]
}
```

`tab` and `tab_title` are the picker group, `source` is `foundation`, `local`, `remote` or `image`, `available: false` marks a bundle the Mac can't run, and `kind` is `chat` or `image` (an image row also has `image` or `cloud` controls). `privacy` (`review` or `auto`) is set when the Privacy Filter runs for a cloud model. Values that aren't known are left out.

### Model Options: `POST` / `PUT /models/options`

The picker's Model Options rows for one model, stored per model on the Mac (the same store the composer writes).

- `POST {"model": "<id>"}` reads them.
- `PUT {"model": "<id>", "option": "<option id or thinking>", "value": "high" | true | null}` stores one (`null` resets it to the default) and answers the same way.

```json
{
  "model": "openai/gpt-5.6-terra",
  "thinking": {"enabled": true, "explicit": false, "tristate": false},
  "options": [
    {"id": "reasoningEffort", "label": "Effort", "icon": "brain", "kind": "segmented",
     "explicit": false, "selected": "medium",
     "segments": [{"id": "low", "label": "Light"}, {"id": "medium", "label": "Medium"}, {"id": "high", "label": "Deep"}]}
  ]
}
```

`400 invalid_request` for a body without `model` (or a `PUT` without `option`), `400 invalid_value` for a value the option doesn't take, `404 model_not_found` for an id that isn't a picker row, `404 unknown_option`. An image model has no options (`"options": []`).

### Favourites: `PUT /models/favorites`

`{"key": "<favorite_key>", "favorite": true}` adds the model to the Mac's favourites (`false` removes it) and answers with the list: `{"favorites": ["…"]}`. `400 invalid_request` for a bad body or a key over 512 characters, `400 unknown_favorite_key` for a key no picker row shows (a stored key may still be removed).

### Claude Code Model: `GET` / `PUT /agents/{id}/coder-model`

The Claude model an agent on a Claude Code runtime launches with, and the choices the agent editor's **Claude model** control offers (Claude Code's aliases, plus a full model id when one is stored). `{id}` is the agent's UUID, its address, or `default`.

```json
{
  "agent_id": "98330637-F781-4433-ADA3-4242ABD1607B",
  "runtime": {"id": "5E1F0C2A-7B7B-4C55-9D7A-0B1C2D3E4F50", "name": "Claude Code"},
  "model": "opus",
  "label": "Opus",
  "effort": "high",
  "choices": [
    {"id": "sonnet", "label": "Sonnet"},
    {"id": "opus", "label": "Opus"},
    {"id": "fable", "label": "Fable"},
    {"id": "haiku", "label": "Haiku"}
  ]
}
```

`effort` is `null` when the CLI's own default applies. `PUT {"model": "<choice id>"}` stores the model as the agent editor does (from the agent's next message, every chat with it) and answers with the same body. `404 not_claude_code_agent` means the agent does not run on Claude Code (it uses the built-in loop or another harness); `404 agent_not_found`, `400 invalid_agent_id`, `400 invalid_model`, `400 invalid_request`.

### Agent Model and Runtime: `GET` / `PUT /agents/{id}/model`

What an agent runs on, a runtime (Claude Code, Pi) or Osaurus's own loop, its model, and the runtimes the Mac's picker offers. `GET /agents/{id}` lists `agent_model` in `features` once `~/.osaurus/config/agent-model-api.json` says `{"announced": true}` (read each time); the routes answer either way.

```json
{
  "agent_id": "98330637-F781-4433-ADA3-4242ABD1607B",
  "runtime_id": "5E1F0C2A-7B7B-4C55-9D7A-0B1C2D3E4F50",
  "model": "opus",
  "label": "Opus",
  "provider": "Claude Code",
  "locked": false,
  "runtimes": [
    {"id": "5E1F0C2A-7B7B-4C55-9D7A-0B1C2D3E4F50", "name": "Claude Code", "kind": "claude_code", "state": "ready",
     "needs_approval": false, "choices": [{"id": "opus", "label": "Opus"}]}
  ]
}
```

On Osaurus's own loop `runtime_id` is `null` and `model` is a `/models/picker` id. With a deleted runtime `runtime_id` keeps its id, and `model`, `label` and `provider` are `null`. `kind` is `claude_code` or `pi`; `state` is `ready`, `needs_sign_in`, `not_installed` or `unknown` (not checked; may be picked). `locked` means Lock Model holds the agent: `runtimes` is then empty.

`PUT {"runtime_id": "<uuid>" | null, "model": "<id>" | null, "chat_id": "<uuid>"}` picks a runtime and model. The first two keys are required. `model` is one of the runtime's `choices` ids or, with `runtime_id` `null`, the id of an available chat model for Osaurus's own loop. `chat_id` names the chat of this agent that follows an Osaurus model, since a chat keeps its own; other chats keep theirs. Everything is checked before anything is saved. The answer is the `GET` body plus `previous` (`runtime_id`, `model`, `label`, `provider` as they were, or `null` when nothing changed).

`needs_approval` is always `false`. Refusals: `400 invalid_request` (an unknown or repeated key included), `400 invalid_model`, `403 built_in_agent_not_exposable`, `404 agent_not_found`, `404 runtime_not_found`, `404 chat_not_found`, `409 model_locked`, `409 runtime_needs_sign_in`, `409 runtime_not_installed`, `409 chat_busy` for any pick but another Osaurus model while that chat is replying, `413 request_too_large` (over 16 KB), `500 record_failed`, and `500 save_failed` (the agent could not be saved, so the pick was undone, with a second line for the way back).

Each change of an agent's runtime or model, by this route, `PUT /agents/{id}/coder-model` or anything else, is one JSON line in `~/.osaurus/audit/model-changes.jsonl` (mode 0600, only ever added to), on disk before a change over HTTP is made: `v`, `id`, `at` (UTC), `source` (`http`, `config_apply` for a settings document or import, `sync` for the iPhone, `mac` for the app), `route` (`model` or `coder-model` for `http`, else `null`), `agent_id`, `agent_name`, `old` and `new` (`runtime_id`, `provider`, `model`, `label`) and `provider_changed`. If the line can't be written, the route changes nothing and answers `500 record_failed`. A change in the app goes through and logs an error. A default model that agents inherit has a `null` `agent_id`. A new agent has no line.

A runtime added, removed or changed has a line in the same file with `kind` `runtime`: `v`, `id`, `at`, `source`, `action` (`added`, `removed` or `changed`), `runtime_id`, `old` and `new` (`name`, `type`, `executable`, `argument_names`, `argument_count`, `environment_names`), `changed` and `environment_changed`. It names flags and environment variables and never holds an argument's or a variable's value.

### Claude Code Skills: `GET /agents/{id}/coder-skills`

The user-level skills the agent's Claude Code runtime loads (`<config dir>/skills/*/SKILL.md`, where the config dir is the runtime's `CLAUDE_CONFIG_DIR`, else `~/.claude`), by name, with one-line descriptions of at most 200 characters. A missing folder is an empty list. Same errors as `coder-model`.

```json
{
  "agent_id": "98330637-F781-4433-ADA3-4242ABD1607B",
  "runtime": {"id": "5E1F0C2A-7B7B-4C55-9D7A-0B1C2D3E4F50", "name": "Claude Code"},
  "skills": [{"name": "pdf", "description": "Read, fill and merge PDF files."}]
}
```

### Shared Files: `GET /artifacts/{context id}/{filename}`

The bytes of a file an agent shared, as its `share_artifact` tool result names it (`context_id`, `filename`). `Content-Type` follows the extension. Only files in that chat's own folder under `~/.osaurus/artifacts/` are served: `404 artifact_not_found` for anything else, `413 artifact_too_large` over 100 MB. The reply is always a download (`Content-Disposition: attachment`, `X-Content-Type-Options: nosniff`, `Cache-Control: no-store`).

### Continuing a Chat: `osaurus_session_id`

`POST /agents/{id}/dispatch` and `POST /agents/{id}/run` take an optional `"osaurus_session_id": "<chat id>"`: the prompt becomes that chat's next message, answered in the chat by the chat's own agent. Only the owner may name a chat: dispatch answers an agent-scoped key `403 owner_only`, and `/run` ignores the field from anyone but the owner, as it always has. For the owner, a chat that can't take it is refused with its reason, never run as a new chat: `400 invalid_request` (not a UUID), `404 session_not_found`, `409 session_agent_mismatch`, `409 session_busy`, `409 session_hosted_elsewhere`, `403 built_in_agent_not_exposable`, `500 dispatch_failed` (dispatch only).

- Dispatch answers `202 {"id", "status": "running", "poll_url", "osaurus_session_id"}`; the task id is the chat's id, and `GET /tasks/{id}` reports it again as `session_id` once the reply ends.
- `/run` streams, and still refuses Claude Code agents (use dispatch for them). `400` comes before the stream opens; `session_not_found`, `session_agent_mismatch` and `session_busy` end the stream with an error event whose `code` names the reason. With `"osaurus_create_session": true` sent by the paired phone's own key an unknown id starts that chat; from any other caller an unknown id is `session_not_found`.

### Sending Pictures and Documents: `osaurus_attachments`

`POST /agents/{id}/run` and `POST /agents/{id}/dispatch` (a new chat or one named with `osaurus_session_id`) take an optional list of files that go with the message:

```json
{
  "prompt": "What changed between these?",
  "osaurus_attachments": [
    {"type": "image", "mime": "image/jpeg", "data": "<base64>"},
    {"type": "document", "filename": "notes.pdf", "mime": "application/pdf", "data": "<base64>"}
  ]
}
```

They become the attachments the Mac's composer makes: a document is read by the same parser and reaches the model as text, a picture as a picture. Nothing is written into a working folder. On `/run` they go with the last user message, and a run that continues a chat saves them on that turn; the chat's stored pictures (for a model with vision) and documents are replayed on later runs. With files, `prompt` may be empty.

- Pictures: PNG, JPEG, GIF, WebP, HEIC (sent on as JPEG). Documents: PDF, DOCX, DOC, RTF, XLSX, PPTX, POTX, HTML, CSV, and any text file (source code, Markdown, JSON, logs). A PDF with no text becomes pictures of its first 20 pages.
- Limits on the decoded files: 8 items, 4 of them pictures, 3 MB a picture, 5 MB a document, 7 MB together. Text past 500,000 characters is cut with a note, as in the composer.
- `data` is standard padded base64 with no line breaks and no `data:` prefix. The bytes must match `mime` and the filename's extension; `application/octet-stream` leaves it to the bytes. Only the filename's last path component is kept.
- One bad item refuses the whole request before anything is sent (on `/run`, before the stream opens), as `{"error", "message", "item"}` where `item` is the index at fault: `400 invalid_attachment` (shape, base64, filename), `413 attachment_too_large`, `415 unsupported_attachment` (archives, programs, empty or damaged files, links, a type that doesn't match the bytes). `/run` also answers `415 vision_not_supported` when its model can't read pictures; a dispatched chat's task fails with that reason instead.
- Only the all-agents key may send them, from this Mac or through the Secure Channel and with no browser `Origin`. Anyone else who passes the route's other checks gets `403 owner_only`; the field is never ignored.
- `GET /agents/{id}` lists `run_attachments` and `dispatch_attachments` in `features`.

---


### Agent Tools and Avatar: `GET /agents/{id}/tools`, `GET /agents/{id}/avatar`

The rows Sync sends the iPhone in an agent's detail, built by the same code:

```json
{"tools": [{"name": "web_search", "description": "...", "enabled": true, "policy": "auto",
            "remote_safe": true, "built_in": false, "agent_enabled": true}]}
```

`policy` is `auto | ask | deny`; `blocked_by` lists ungranted requirements when there are any. The avatar route sends the agent's own image bytes (`Content-Type` from the file, `nosniff`, as a download): only a PNG, JPEG, GIF, WebP or HEIC file of 5 MB or less that, with symlinks resolved, lies inside the avatars folder. `404 no_custom_avatar` for an agent on a mascot or whose file fails those checks, `404 agent_not_found` for an unknown id.

### Approval Cards: `GET /approvals`, `POST /approvals/{id}`

Every tool approval card on this Mac's panel (a chat's, a terminal run's, a phone run's), the card on screen first:

```json
{"approvals": [{"id": "<uuid>", "tool": "web_fetch", "description": "...", "arguments": "{\"url\":\"...\"}",
                "surface": "nativeHost", "offers_run_lease": true, "presented": true, "truncated": false}]}
```

`session_id` is present on a terminal run's card. `arguments` is cut to 16 KB of UTF-8, and `truncated` is `true` when it was. `POST /approvals/{id}` with `{"decision": "deny" | "allow_once" | "allow_for_run" | "always_allow"}` answers it through the same resolution as the card's buttons: the run resumes, the Mac's panel and notification go away. `always_allow` sets the tool to run without asking for every agent, so it needs `"confirm": true` in the body (the Mac asks before it too); without it the reply is `400 confirmation_required` and the card stays open. The answer is recorded in the activity log as from the `api` surface, with the key's short id and whether it came from this Mac or the Secure Channel. The answer is narrowed to what the card offers (`allow_for_run` without `offers_run_lease`, or `always_allow` on a per-call card or one whose lasting answer is shown only on the Mac, become `allow_once`) and the reply names it: `{"decision": "allow_once", "ok": true}`. `404 approval_not_pending` when the card is gone, `400 bad_request` for another decision, `400 invalid_approval_id`.

Only an all-agents key may list or answer every card, on this Mac or inside the Secure Channel, and never with a browser `Origin` (even one Allowed Origins lists): an answer is consent to run something here. The `osaurus` command's token keeps its own rule (`?session=` and `"session"` for its own run only, `403 cli_only` otherwise), and the app's token and agent-scoped keys get `403 owner_only`.

## Credits API

### Credit Balance — `GET /credits/balance` (also available at `GET /v1/credits/balance`)

Read-only Osaurus Router credit balance for local tools. Requires a valid master access key (`Authorization: Bearer <key>`), or "Allow local API access without a key" enabled on the Credits screen. Agent-scoped keys are refused, and requests with an `Origin` header (browsers) always need a key.

```bash
curl http://127.0.0.1:1337/v1/credits/balance -H "Authorization: Bearer $OSAURUS_KEY"
```

```json
{
  "balance_credits": "72500.00",
  "balance_micro": "7250000",
  "frozen": false,
  "fetched_at": "2026-09-21T10:00:00Z",
  "stale": false
}
```

The balance is cached for 30 seconds and always reflects a value fetched from the Router. `stale: true` means the refresh failed and the last known value was returned. Errors: `403 credits_access_not_authorized`, `409 router_disabled`, `409 no_account`, `503 router_unavailable`, `502 router_error`.

---

## Notes

1. **Model Availability**: Only models that have been downloaded through the Osaurus UI will be available via the API.

2. **Performance**: The first request to a model loads it; subsequent requests skip this step. Concurrent same-model requests share a single forward pass via vmlx-swift's `BatchEngine` continuous batching. Multi-turn KV cache reuse is automatic and content-addressed via vmlx's `CacheCoordinator` — repeated prefixes (system prompt, tools, prior turns) are matched without any client opt-in. The `prefix_hash` response field is informational; `session_id` groups history but is not a cache key.

3. **Memory Management**: Models are loaded into memory on demand and governed by Server → Memory & Power → Model Memory. **Eviction Policy** controls strict one-model versus flexible multi-model residency; **Unload Model** (Automatic by default) controls idle unload timing after the final request/window lease drops. Under Automatic, models used through the API stay loaded until memory pressure or eviction (the Idle Limit does not apply to them); chat models unload when their last window closes or after the Idle Limit. To release an API-loaded model sooner, use **Unload** in the menu bar panel, or choose a fixed Unload Model wait, which applies to API models too. Idle unload releases weights and runtime buffers only — downloaded models and disk KV cache entries remain intact. `/health` keeps `loaded`, `current_model`, and `inflight`, and adds `resident_models[]` entries with `idle_unload_at` and `idle_seconds_remaining`. KV cache geometry (paged for global attention, rotating for sliding-window, SSM state for hybrid models) is owned by vmlx-swift's `CacheCoordinator`, which sizes each tier per model.

4. **GPU Acceleration**: MLX uses Apple Silicon unified memory for GPU-accelerated inference.

5. **Context Length**: Each model has its own architectural context limit (the engine respects per-layer sliding windows, e.g. Gemma-4's 1024-position windows, automatically). Osaurus does not expose a user-facing global KV cache cap any more — vmlx-swift picks model-aware defaults per release.
