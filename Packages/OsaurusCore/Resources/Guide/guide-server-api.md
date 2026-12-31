---
title: Server and API
summary: The local OpenAI-compatible HTTP server — endpoints, port, auth, and using Osaurus from other apps.
order: 110
---

# Server and API

Osaurus runs a local HTTP server so other apps, scripts, and SDKs can use your models. It speaks the OpenAI API (plus Anthropic and Ollama formats).

## Basics

- Default base URL: `http://127.0.0.1:1337`. The port and network exposure are changed only in the Server tab of the Settings UI (the chat assistant cannot change them); changing port/exposure restarts the server.
- List models: `GET /v1/models` — the models exposed in Server → Exposed Models: downloaded local models, connected remote provider models, and `foundation` (Apple's on-device model) when available.
- Chat: `POST /v1/chat/completions` (SSE streaming with `stream: true`). Also `POST /v1/responses` (Open Responses), Anthropic's `POST /v1/messages`, and Ollama's `/api/chat`.
- OpenAI SDK: set `base_url="http://127.0.0.1:1337/v1"` and any placeholder key (e.g. `"osaurus"`) on loopback; use a real access key from the Server tab if network exposure is on, or to reach anything beyond inference.

## Local access

On this Mac the inference routes need no key: listing models (`/v1/models`, `/api/tags`), chat and completions (`/v1/chat/completions`, `/v1/completions`, `/v1/responses`, `/v1/messages`, Ollama's `/api/chat`, `/api/generate`, `/api/show`), embeddings, image and video generation, transcription, `/health`, `/mcp/health`, `/admin/cache-stats` and `/admin/generation-settings`. Other routes (agents and their runs, `/attention`, workflows, tasks, memory, `/mcp/tools` and `/mcp/call`, `/admin/config/*`, `/admin/import/*`, `/admin/runtime-settings`, and any route added later) take one of:

- an access key (`Authorization: Bearer osk-v1…`);
- the `osaurus` command's approval (next section);
- Osaurus's own token, which only Siri / Shortcuts inside the app hold.

Without one they return `401`.

- Browser requests to those routes need their origin listed by name in **Allowed Origins (CORS)** (`*` does not count) as well as a key; others get `403` (`browser_origin_refused`). The inference routes answer any local page.
- An all-agents key reaches everything, and whoever holds one counts as you: a service that uses one to pass on messages from other people makes their chats yours too (their answers may then draw on your projects). Give such a service a key for one agent. An agent-scoped key is confined exactly as it is for a remote caller.
- Local harness tokens keep reaching the inference and MCP routes. Scripts can pass `--access-key KEY` or `OSAURUS_API_KEY` to the `osaurus` command. Without either, `osaurus import` still queues the bundle, and it applies the next time Osaurus opens.
- The old 6-digit iPhone pairing (`/pair/hello`, `/pair/code`, `/pair/confirm`, `/pair/unpair`) answers `410 update_required`; the iPhone app connects through Sync instead.

## Approving the osaurus command

The `osaurus` command (`list`, `run`, `config`, `mcp`, `workflow`, `agent`, …) does not need an access key. The first time a command run from Terminal is refused, Osaurus shows **Allow the osaurus command-line tool?** on this Mac. **Allow** gives the command a token it keeps in `~/.osaurus/cli/access-token` (readable only by you); later commands send it as `X-Osaurus-CLI-Token` and work without a prompt.

- The token works only from this Mac over loopback, never from the network, a relay, or a browser page. Osaurus stores only its hash.
- **Don't Allow**, closing the prompt, or two minutes without an answer refuse the command. After **Don't Allow**, new requests are refused for 30 seconds.
- A command with no terminal (an MCP host, a script) never raises the prompt; it fails with a hint to run any `osaurus` command in Terminal once.
- Settings → Server → Network & Access → Authentication → **Command-Line Tool Access** shows whether the command is approved and has **Revoke**.
- The prompt is `POST /cli/access` (body `{"command": "list"}`); it answers `200` with `token`, `403 cli_access_denied`, `408 cli_access_timeout`, `409` while another prompt is open, or `429` during the cooldown.

## Workflows and agents from the command line

- `osaurus workflow list | run | status | runs | cancel` runs your installed workflows. A form the run asks for is answered in the terminal; without one, the command exits `3` and the form waits in Osaurus. See the Workflows topic.
- `osaurus agent list` and `osaurus agent run <name|id|default> -p "…"` run an agent with its own model, memory and tools; piped input is added to the prompt, the answer goes to stdout and tool activity to stderr. `--session ID` continues a conversation. See the Agents topic.
- Routes behind them, all owner-only: `GET /workflows` (each workflow's id, name, `tool_name`, input schema and setup state), `GET /workflows/runs` (`?workflow=` and `?limit=`, newest first), `GET /workflows/runs/{id}`, `POST /workflows/runs/{id}/cancel` (`404 run_not_found`, `409 run_finished`), and `POST /workflows/{id}/run`, which only Osaurus's own Shortcuts actions and the approved command may call (`403 app_only` otherwise).
- An approved command's agent run in a terminal sends `X-Osaurus-CLI-Approval-Session`; its Ask cards show on this Mac as usual and are also listed by `GET /approvals?session=ID` and answered with `POST /approvals/{id}` (body `{"decision": "allow_once", "session": "ID"}`). Without the approved token those requests are refused with `403 cli_only`.

## Using Osaurus from Codex CLI

OpenAI's Codex CLI can run against your local models. Settings → Server → Connect Apps has a **Use with Codex CLI** card: pick a model, then **Copy** the generated config or click **Add to ~/.codex** to write it. Osaurus adds a `[model_providers.osaurus]` table to `~/.codex/config.toml` (inside marked comments it maintains; the rest of the file is untouched) and writes an `osaurus` profile at `~/.codex/osaurus.config.toml` holding `model` and `model_provider`. Start Codex with `codex --profile osaurus`. `CODEX_HOME` is honoured when set.

- Codex only speaks the Responses API (`wire_api = "responses"`), so requests land on `POST /v1/responses`.
- With network exposure off, Codex on the same Mac needs no key. With it on, the generated block adds `env_key = "OSAURUS_API_KEY"`; create an access key and export that variable in the shell running Codex.
- If `config.toml` already defines `model_providers.osaurus` by hand, the write is refused rather than duplicated; remove the manual table first.
- The profile's `model_context_window` is what the server actually keeps: the model's context length, capped by **KV Retention Override** under Settings… (⌘,) → Server → Performance → Cache. A blank override uses the Memory Safety profile. Codex compacts the thread against it.
- Each Codex thread is its own conversation for the on-disk prompt cache (its `prompt_cache_key` becomes the session id), so resuming a thread reuses its cached prefix.
- To resume a non-interactive run, put the profile before the subcommand: `codex exec --profile osaurus resume --last "…"`. Placed after `resume` the flag is rejected, and without it Codex uses OpenAI instead of Osaurus.

## Two ways to run tools

- `POST /v1/chat/completions` is strict OpenAI semantics: Osaurus returns `tool_calls` and your client executes them. No Osaurus memory or skills are injected.
- `POST /agents/{id}/run` runs a full server-side agent loop (what in-app chat uses): the agent executes its own tools, with memory and context. Tool iterations follow Settings → Chat → Advanced → Max Tool Attempts (30 by default, up to 120).
- Tools set to Ask are declined on an HTTP run, since nobody can click the card, except for your iPhone and the approved `osaurus agent run` in a terminal, which answer it.
- Dangerous tools (`file_write`, `file_edit`, `shell_run`, `git_commit`, …) are denied to external HTTP callers by default. An authenticated remote run (Secure Channel, agent-scoped key) of an agent with a working folder gets `file_read`, `file_write` and `file_edit` confined to that folder.

## Model picker, Claude Code model and shared files

Owner routes for your own clients (a phone, a script), answered from the same source the Mac's controls read. Each needs a key or the command's approval like any other locked route; an agent-scoped key gets `403 owner_only` except where noted. Errors are `{"error": "<code>", "message": "…"}`.

- `GET /models/picker`: the picker's rows in its tab order, and the favourites: `{"favorites": ["…"], "models": [{"id", "name", "provider", "source", "tab", "tab_title", "favorite_key", "kind", "available", "vision", "thinking", "encrypted", …}]}`.
- `POST /models/options` with `{"model": "<id>"}`: that model's Model Options rows, `{"model", "thinking", "options": [{"id", "label", "kind", "selected", "segments", …}]}`. `PUT` with `{"model", "option", "value"}` stores one (`null` resets it). `404 model_not_found`, `404 unknown_option`, `400 invalid_value`.
- `PUT /models/favorites` with `{"key": "<favorite_key>", "favorite": true}`: adds or removes a favourite; answers `{"favorites": [...]}`. A key no picker row shows is `400 unknown_favorite_key` (a stored one may still be removed).
- `GET /agents/{id}/coder-model`: a Claude Code agent's Claude model and choices, `{"agent_id", "runtime": {"id", "name"}, "model", "label", "effort", "choices": [{"id", "label"}]}`. `PUT` with `{"model": "<choice id>"}` stores it (owner only). An agent that doesn't run on Claude Code gets `404 not_claude_code_agent`. An agent-scoped key may read its own agent's.
- `GET /agents/{id}/model`: what an agent runs on and its model, `{"agent_id", "runtime_id", "model", "label", "provider", "locked", "runtimes": [{"id", "name", "kind", "state", "needs_approval", "choices": [{"id", "label"}]}]}`; `runtime_id` is `null` on Osaurus's own loop. `PUT` with `{"runtime_id", "model", "chat_id"}` picks a runtime and model as the chat's model picker does (`runtime_id` `null` for one of Osaurus's own models; `chat_id`, optional, is the chat that should follow) and also answers `previous`. Built-in agents are refused. Each change of an agent's runtime or model, made here or anywhere in the app, adds a line to `~/.osaurus/audit/model-changes.jsonl`; without it a change over HTTP is refused (`500 record_failed`). `GET /agents/{id}` lists `agent_model` in `features` once `~/.osaurus/config/agent-model-api.json` says `{"announced": true}`.
- `GET /agents/{id}/coder-skills`: the skills that agent's Claude Code runtime loads, `{"agent_id", "runtime", "skills": [{"name", "description"}]}`.
- `GET /artifacts/{context id}/{filename}`: a file an agent shared, only from that chat's folder in `~/.osaurus/artifacts/`, always sent as a download.
- `GET /agents/{id}/tools`: the tool catalog with this agent's switches, `{"tools": [{"name", "description", "enabled", "policy", "remote_safe", "blocked_by", "built_in", "agent_enabled"}]}`, the rows Sync sends your iPhone.
- `GET /agents/{id}/avatar`: the agent's own avatar image, as Sync sends it; `404 no_custom_avatar` for an agent on a mascot.
- `GET /approvals`: the approval cards waiting on this Mac (a chat's, a terminal run's or a phone run's), except those only someone at this Mac may answer, such as an agent starting a more trusted one or a high-risk settings change asked for from outside the app, `{"approvals": [{"id", "tool", "description", "arguments", "surface", "offers_run_lease", "presented", "truncated", "session_id"}]}`; `arguments` is cut to 16 KB (`truncated: true`). `POST /approvals/{id}` with `{"decision": "deny" | "allow_once" | "allow_for_run" | "always_allow"}` answers it as the card's buttons do and returns the answer applied, `{"decision", "ok": true}`. `always_allow` lets the tool run for every agent without asking, so it also needs `"confirm": true` (else `400 confirmation_required`). The activity log records the answer as from the API, with the key's short id and whether it came from this Mac or the Secure Channel. Only an all-agents key may, with no browser `Origin`; the command's token, the app's token and an agent-scoped key get `403`.
- `osaurus_session_id` on `POST /agents/{id}/dispatch` and `POST /agents/{id}/run` continues one of your chats (owner only); a chat that can't take the message is refused with its reason (`session_not_found`, `session_agent_mismatch`, `session_busy`, …). Dispatch answers with the chat's id as `osaurus_session_id`.
- `osaurus_attachments` on the same two routes sends pictures and documents with the message, read as the chat composer reads them: `[{"type": "image", "mime": "image/jpeg", "data": "<base64>"}, {"type": "document", "filename": "notes.pdf", "mime": "application/pdf", "data": "<base64>"}]`. At most 8 files, 4 of them pictures, 3 MB a picture, 5 MB a document, 7 MB together. One bad file refuses the whole request: `400 invalid_attachment`, `413 attachment_too_large`, `415 unsupported_attachment`, `415 vision_not_supported` (`/run` on a model that can't read pictures). Only an all-agents key may, with no browser `Origin` (`403 owner_only` otherwise).
- The Default agent can be messaged with `POST /agents/00000000-0000-0000-0000-000000000001/dispatch`, for a new chat or with `osaurus_session_id`, while it runs on a harness such as Claude Code. Only the all-agents key works, sent from this Mac or through the Secure Channel and never from a browser page; the `osaurus` command, an agent's or workspace key and a call without a key are refused. Settings changes it proposes show a card on this Mac that the phone can't answer. No other built-in agent can be reached, and no other route reaches the Default agent this way.

From another machine, writes (`PUT`) and the `/agents`, `/approvals` and `/artifacts` routes need the Secure Channel (`426 secure_channel_required` over plain HTTP); a reverse proxy on this Mac counts as local while network exposure is off. Full shapes: docs/OpenAI_API_GUIDE.md.

## Sessions and caching

Pass an optional `session_id` to group turns; KV-cache reuse is automatic. Prefix caching, paged KV, and the on-disk cache are configured in Settings → Server → Performance → Cache (cache changes unload loaded models to take effect); they are not part of the declarative configuration document.

## Turning the server off

The Server page's **Stop Server** (or **Turn Server Off** in the menu bar) turns the server off until Osaurus next opens. Shortcuts and the `osaurus` command turn it back on, and `osaurus serve` always starts it. Chat in Osaurus and Sync with your iPhone work with the server off; everything on this page needs it on.

## Server settings you can change

Port, network exposure, Sampling Defaults (temperature / top-p / top-k / max tokens — leave unset to use each model's own defaults), continuous batching, concurrent sequences, and cache toggles, on the Server sub-pages: Network & Access, Generation, Performance and Memory & Power. Server → **API Reference** lists every endpoint with copyable examples; Insights shows live request/response traffic.

## MCP surface

`GET /mcp/tools` and `POST /mcp/call` expose Osaurus tools over HTTP; `osaurus mcp` runs Osaurus as a stdio MCP server for other AI apps, and `osaurus mcp --workflows` adds your workflows as tools. `osaurus mcp install --client cursor|claude-code|claude-desktop|codex` registers it with an app and approves the command (see the MCP topic). Approve the command once (run `osaurus mcp install` or `osaurus agent list` in Terminal and click **Allow** in Osaurus); a host can also pass `--access-key KEY` or `OSAURUS_MCP_ACCESS_KEY`.

## Configuration endpoints (loopback only)

The declarative configuration surface (see the Declarative Configuration topic) is also exposed over local HTTP for automation:

- `GET /admin/config/export` — the current setup as a YAML document (never contains secrets).
- `POST /admin/config/plan` — body `{"yaml": "<document>"}` (or `{"template": "<name>"}`), optional `"prune": true`; returns the diff without changing anything.
- `POST /admin/config/apply`: same body; high-risk changes return `409` with the risk list until re-sent with `"confirm_high_risk": true`. That only asks: a card opens in Osaurus on this Mac, and nothing is applied until someone clicks **Allow** on it. Declined, or not answered within 5 minutes, returns `403` and changes nothing. If the settings changed while the card was open so that the document would now do something else, it returns `409` with `plan_changed` and changes nothing. No key, phone or API call can answer this card.

Unlike other admin routes, these are strictly restricted to local (loopback) callers — an access key never admits a remote caller, even with network exposure on. Local callers also need a key or the command's approval. The `osaurus config` CLI wraps these endpoints; it uses its approval from Osaurus (see below), or `--access-key KEY` / `OSAURUS_API_KEY` when given.

## Model download endpoints (loopback only)

`POST /admin/config/apply` starts downloads for listed models without waiting for them. These routes follow them, with the same rules: loopback only, and local callers need a key or the command's approval.

- `GET /admin/downloads` — downloads that are in progress, paused, or failed. `state` is `downloading`, `paused`, `failed`, `completed`, or `not_started`; `progress` is 0–1; fields that aren't known yet are `null`:

  ```json
  {"downloads": [{"id": "mlx-community/Qwen3-4B-4bit", "state": "downloading", "progress": 0.42,
    "bytes_received": 1063256064, "total_bytes": 2531584000, "bytes_per_second": 31457280,
    "eta_seconds": 46.7, "error": null}]}
  ```
- `GET /admin/downloads?model=<repo id>` — that one model's entry in any state (for example `completed` once it finishes); an empty list if the model is unknown.
- `POST /admin/downloads/cancel` — body `{"model": "<repo id>"}`; cancels an in-progress or paused download. Returns `409` if the model isn't downloading and `404` if it's unknown.

## Chat endpoints

Read and manage your chats from your own devices and from local tools. Every route below takes your **all-agents** access key (`Authorization: Bearer osk-v1…`), sent:

- from this Mac, which includes a reverse proxy running on this Mac that forwards to Osaurus over `127.0.0.1`;
- from another machine, inside the Secure Channel only. In plain HTTP from another machine, or through the relay, it gets `426` (`secure_channel_required`), reads included: chats are as private as agents and runs.

`GET /chats` (the list, titles and metadata only) also takes, on this Mac, the `osaurus` command's approval or Osaurus's own token; for them `q` matches titles only. Every route that reads or changes one chat (`/chats/{id}` and everything under it) refuses those two with `403` (`owner_key_required`): any program running as you, an agent's shell included, can read the `osaurus` command's token, so it must not open your chats. The key from a browser page is refused the same way, even from an origin listed in **Allowed Origins**.

An agent-scoped key is refused (`403`, `agent_scope_denied`), its own agent's chats included, and so is a browser origin not listed in **Allowed Origins** (`403`, `browser_origin_refused`). No credential returns `401`. With **Expose to Network** on, loopback is not trusted, so a keyed caller on this Mac also needs the Secure Channel.

None of them return thinking, tool arguments or output or document text unless you ask for `detail=full` on `GET /chats/{id}`, and none return folder or attachment paths.

**A chat row**, as `GET /chats` lists it and the other routes return it:

```json
{"id": "9BBCC2DE-0F7A-4C1B-9E55-2D0C8B1A7E10", "title": "Trip plan",
 "agent_id": "00000000-0000-0000-0000-000000000001", "agent_name": "Osaurus",
 "model": "gemma-4-12b-it-4bit", "coder_model": null, "effort": null,
 "created_at": "2026-12-22T23:12:48.920Z", "updated_at": "2026-12-22T23:20:58.921Z",
 "archived": false, "pinned": false, "source": "chat", "project_id": null,
 "waiting_messages": 0, "running_subagents": 0, "activity": null, "failed_at": null,
 "replying": false, "reply_id": null}
```

`replying` is `true` while a reply is being written, wherever it began; `reply_id` names that reply (`null` when another device writes it).

`waiting_messages` and `running_subagents` are the sidebar's two badges. `waiting_messages` counts messages from other chats that wait to get into this one (not messages you typed or sent from the phone). `running_subagents` counts the subagents the chat is running now, in its reply or in the background, never shell commands or other jobs; it can be above 0 while the chat is not replying. It is `null` when this Mac cannot tell: a chat on a runtime that does not report subagents, or one that runs on another Mac. Both are read with the list; no event carries them. `GET /agents/{id}` lists `chat_activity_counts` in `features`.

`activity` and `failed_at` are the sidebar's marks: `activity` is `"working"`, `"waiting"` (for your answer), `"failed"` or `null` when the chat is idle, and `failed_at` is when the failed turn ended (`null` without one). A chat that is waiting keeps its `failed_at`. Reading them does not clear the red X; opening the chat on this Mac or a new turn does. No error text is sent. Only the all-agents key gets these two fields. `GET /agents/{id}` lists `chat_activity` in `features`.

`model` is the model picked in the chat (`null` when none). For an agent that runs on Claude Code, `coder_model` is the model Claude Code launches with (`sonnet` unless the agent sets one) and `effort` its effort setting (`null` when it uses Claude Code's default); both are `null` for every other agent. They come from the agent's current settings, not from when the chat ran.

- `GET /chats` lists chats, newest first. Query: `updated_since` (ISO 8601, chats updated at or after it), `include_archived` (default `false`), `limit` (default 200, at most 1000), `q` (up to 200 characters: chats whose title contains it, ignoring case, or, with the all-agents key, whose messages match it in the same full-text search as the sidebar's **Search titles and messages**); a bad value returns `400`. `truncated` is `true` when more chats matched than `limit`:
  ```json
  {"chats": [<chat row>], "truncated": false}
  ```
- `GET /chats/{id}` returns the row and its turns, **newest first**. Query: `limit` (default 50, at most 200) and `before` (a turn id: the page of turns older than it). `next_before` is the `before` for the next, older page, `null` when there is none. Tool results are folded into the turn that called the tool. `tool_calls[].status` is `ok`, `error` or `pending` (no result recorded). `images[].url` is the image route below. `detail=full` adds, per turn, `thinking` (the reasoning text, `null` when none) with `thinking_truncated`, each tool call's `arguments` and `output` (`null` with no result yet) with `truncated`, and `documents` (`filename`, `size` in bytes, `text`, `truncated`) for attached documents. Each of those texts stops at 64 KB and its flag is then `true`. The secrets saved for your agent or for all agents are masked in thinking and tool arguments and output (`[REDACTED:NAME]`); `503` (`secrets_unreadable`) means one can't be read now, so nothing was sent. With `detail=full` a page holds at most 20 turns (a larger `limit` is lowered to 20) and a turn at most 50 tool calls and 50 documents; the turn's `truncated` is `true` when either list was cut. Any page also stops at about 8 MB: fewer turns than `limit` come back, and `next_before` continues from the first turn left out:
  ```json
  {"chat": <chat row>,
   "turns": [
     {"id": "5C0E2F4A-...", "role": "assistant", "created_at": "2026-12-22T23:20:58.900Z", "text": "Here is the plan.",
      "tool_calls": [{"id": "call_1", "name": "web_search", "status": "ok"}], "images": []},
     {"id": "1A2B3C4D-...", "role": "user", "created_at": "2026-12-22T23:20:40.100Z", "text": "Plan a trip",
      "tool_calls": [], "images": [{"index": 0, "mime": "image/png", "size": 48213,
      "url": "/chats/9BBCC2DE-.../turns/1A2B3C4D-.../images/0"}]}],
   "next_before": null}
  ```
- `GET /chats/{id}/turns/{turn}/images/{n}` returns the image bytes with their `Content-Type` (`image/png`, `image/jpeg`, `image/gif`, `image/webp`, `image/heic`); `404` when the chat, turn or image is not there.
- `PATCH /chats/{id}` with any of `{"title": "...", "archived": true, "pinned": false}` renames, archives or pins it the way the sidebar does, open windows included, and returns the updated chat row. An empty title, a non-boolean flag or a body with none of them returns `400`.
- `DELETE /chats/{id}` deletes the chat the way the sidebar's Delete does and returns `204`; `409` while the chat is replying.
- `POST /chats/{id}/truncate` with `{"from_turn_id": "<turn id>"}` removes that turn and every turn after it, for editing and resending from a turn. Returns `{"chat": <chat row>, "removed": 3}` (`removed` counts the turns `GET /chats/{id}` lists); `409` while the chat is replying or when it changed while being read.
- `GET /chats/{id}/context` returns how full the chat's context is for its agent and model: the same `ai.osaurus.context-usage/1` record Sync sends the iPhone:
  ```json
  {"v": 1, "agentId": "00000000-0000-0000-0000-000000000001", "model": "gemma-4-12b-it-4bit", "updatedMs": 1766445961004,
   "usage": {"tokens": 3022, "usable_tokens": 111411, "max_tokens": 131072, "ratio": 0.027, "near_limit": false,
     "hard_overflow": false, "window_source": "model_config", "context": [{"id": "system", "label": "System prompt",
     "tokens": 812, "tint": "purple"}], "messages": [{"id": "conversation", "label": "Conversation", "tokens": 2210,
     "tint": "blue"}], "auto_disabled": null}}
  ```

### Projects, checklist and export

For the same callers as the other single-chat routes. `GET /agents/{id}` lists `chat_projects`, `chat_todo` and `chat_export` in `features`. Errors are `{"error": {"code": "...", "message": "...", "type": "..."}}`; `403` (`key_not_accepted`) means the key is not on this Mac's own list, `503` (`key_list_unreadable`) that the list can't be read now: try again.

- `GET /projects` lists this Mac's projects: `{"projects": [{"project_id", "name", "default_agent_id", "folder", "chat_count", "updated_at"}]}`. `folder` is `null` or `{"folder_id", "name", "hint"}`, never a path. `chat_count` leaves out archived chats.
- `PUT /chats/{id}/project` with `{"project_id": "..."}` moves the chat into a project, with `{"project_id": null}` out of it, and returns the chat. When the project changes something for the chat, the answer is first `409` (`confirmation_required`) with `error.confirm`: `project_instructions` (they join the chat's prompt), `project_knowledge` (the agent may read more collections), `project_memory` (it recalls what the project's other chats said), `project_shares_chat` (what is said in this chat from then on goes into the project's shared memory, Claude Code chats included), `project_folder` (new chats you start on the Mac from this one open the project's folder, which turns the agent's sandbox off). To go on, send the same codes back as `"confirm": [...]` and `error.digest` as `"digest"`; when the project changed in between you are asked again. The move itself never changes the chat's folder, the sandbox or tool permissions. Other refusals: `404` (`chat_not_found`, `project_not_found`), `409` (`chat_open_to_others`: people outside can write in the chat or read it, through a channel, plugin, webhook, mail or a paired peer, or it is a helper's chat, and its answers could show them the project; `session_hosted_elsewhere`).
- `GET /chats/{id}` has `todo` beside `chat`: the agent's checklist, `{"items": [{"id": "1", "text": "Read the spec", "status": "completed"}], "updated_at": "...", "truncated": false}`, or `null`. `status` is `pending` or `completed`. Claude Code chats have none.
- `GET /chats/{id}/export` returns the chat as Markdown. The agent's stored secrets are masked (`503`, `secrets_unreadable`, when one can't be read now), system turns are left out and long tool texts are cut. A password the agent has no record of can still be in it: check it before you share it. `413` (`export_too_large`) over 10 MB.

### What the agent did

`GET /agents/{id}` lists `chat_tool_details` in `features`. The tool calls of Claude Code are kept with their turn and listed in `tool_calls` like those of other agents: commands, file edits, task lists and results.

- Every turn has `tool_calls_total`. With `detail=full` a turn lists its first 50 calls; `GET /chats/{id}/turns/{turn}/tool_calls?offset=50&limit=50` returns the next ones, `{"tool_calls": [...], "tool_calls_total": 120}`. `404` (`turn_not_found`), `503` (`secrets_unreadable`: a saved secret can't be read now, try again).
- With `detail=full` a call also has `duration_ms` (or `null`) and, after an edit by Claude Code, `changes`: `[{"path", "kind", "added", "removed", "diff", "truncated"}]`, `kind` being `created` or `modified`.
- Keys and passwords the Mac recognizes are replaced with `[REDACTED:...]` before anything is saved. It cannot recognize every secret: a password in a command's output can still be there. While the Mac can't read its saved secrets, as when it is locked, new calls keep only their name, status and duration.
- Long texts are cut (`truncated`), and the oldest details go when all chats together have more than 256 MB. They are saved when a reply ends: if Osaurus quits in the middle of one, its details are lost. Deleting a turn or chat deletes them. Replies from before this version have none.

### Live chat

Send messages without waiting for the chat, follow it live, and stop it. For the same callers as the other single-chat routes. They are not turned on in this version: until `GET /agents/{id}` lists `chat_messages` in `features`, they answer `404` and chats carry no `replying` or `reply_id`. Errors are `{"error": {"code": "...", "message": "...", "type": "..."}}`.

- `POST /chats/{id}/messages` queues a message, busy or not, for native and Claude Code chats:
  ```json
  {"client_message_id": "5B0E0C4E-6C0B-4E0B-9B0B-0E7E6B1F2A11", "text": "And run the tests"}
  ```
  Optional: `osaurus_attachments`, and in native chats `model` and `reasoning`. The answer is `202` once the message is saved on this Mac:
  ```json
  {"client_message_id": "5B0E0C4E-...", "message_id": "A3C1...", "status": "queued", "queue_position": 1,
   "queue_reason": "busy", "duplicate": false, "interrupted": false, "message": {"...": "..."}}
  ```
  `status` is `started` when it went in at once. `queue_reason` is `busy`, `behind`, `starting`, `question`, `compacting`, `loading` or `local_model`. When the chat is free, all waiting messages go in as one turn, joined by blank lines; they are split where the model or reasoning differ, around a text that begins with `/`, and at 200,000 bytes of text, 8 attachments, 4 pictures or 7 MB. A message typed on the Mac goes first, messages from other chats go after. Send the same `client_message_id` again after a timeout: it is never sent twice (ids are kept 7 days, and longer as long as the turn is in the chat). With other content it returns `409` (`message_id_conflict`), after a delete `410` (`message_deleted`).
  `"interrupt": {"reply_id": "..."}` also stops that reply, if it is still the one running, so the waiting messages go now; `interrupted` says whether it did.
  Other refusals: `400` (`invalid_request`, `local_command`, `not_supported_for_coder`, `model_not_found`, `invalid_attachment`), `403` (`built_in_agent_not_exposable`; `key_not_accepted`: the key is not on this Mac's own list), `404` (`chat_not_found`), `409` (`session_hosted_elsewhere`), `413` (`message_too_long`, `attachment_too_large`), `415` (`unsupported_attachment`), `429` (`queue_full`: 50 per chat; `attachment_storage_full`: 256 MB waiting), `500` (`storage_failed`: send it again).
- `GET /chats/{id}/messages` lists what is queued, running and recently finished (newest 100), oldest first, with `replying`, `reply_id` and `set_aside_at` (when the owner last set aside a queue this Mac could not read: messages from before that are unknown, not deleted). Each has `client_message_id`, `message_id`, `turn_id` (the turn in `GET /chats/{id}` that holds it; shared by messages sent together), `status` (`queued`, `running`, `done`, `failed`), `reason` (`reply_failed`, `stopped`, `interrupted` when Osaurus quit during the reply or while handing the message to Claude Code, so it may have run, `not_delivered` when four tries to send it failed, `key_revoked` or `key_expired` when the access key it came with ended first, `chat_not_found` when its chat is gone, or why else it could not be sent), `detail`, `queue_position`, `queue_reason`, `text` (while the chat doesn't have it: queued, or failed with `turn_id` `null`), `attachments` (how many), `created_at`, `started_at` and `finished_at`. A failed message is not sent again by itself. One that never reached the chat (`turn_id` is `null`) stays listed with its text: send the same `client_message_id` and content again to retry it, or delete it.
- `DELETE /chats/{id}/messages/{client_message_id}` takes back a message that is queued or failed without reaching the chat: `{"deleted": true}`, also when repeated; `409` (`message_started`) once it is in the chat or being handed to it; `500` (`storage_failed`) when that could not be saved, and it still waits.
- `POST /chats/{id}/stop` stops the running reply, however it began, and keeps what it wrote. Send `{"reply_id": "..."}` so a late stop can't hit the next reply. Returns `{"stopped": true, "reply_id": "...", "stale": false}`; `stale` is `true` when another reply (or none) was running. Waiting messages go on right away: delete them first to stop everything.
- `GET /chats/{id}/events` streams server-sent events: `state` (everything now), `replying`, `message` (a queued message changed), `queue_set_aside` (`set_aside_at`), `text` (`turn_id`, `offset` in UTF-16 units, `delta`, `replace` when the text was rewritten), `tool` (name, label, status, `duration_ms`, arguments, output and the diffs in `changes` up to 8 KB each, secrets masked), `turn_finished` (`outcome`: `done`, `failed`, `stopped`), `resync` (events were missed; a `state` follows), `chat_deleted` and, after 15 quiet seconds, `heartbeat`. Reconnect with the last `id` as `Last-Event-ID` or `?last_event_id=` to get what you missed. At most 4 streams per chat and 16 in all (`429`, `too_many_streams`).

An unknown chat or turn returns `404`, and so does a chat `GET /chats` does not list. A malformed id returns `400`. Turn text is the chat's text, with paths into Osaurus's data folder made relative; system turns and tool results are not listed. Every path also answers under `/v1`.
