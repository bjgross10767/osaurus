# Harness runtimes

An Osaurus agent normally runs on Osaurus's own agent loop. A **harness runtime** lets an external agent harness run it instead: Claude Code, Pi, or any harness built on Pi's RPC mode (for example a `~/.local/bin/spotlight --mode rpc` wrapper). The harness owns the model, the tools, and the conversation; Osaurus starts it, relays each user message, renders what it streams back, and stops it.

This document is the contract for harness authors.

## Registering a runtime

Settings → **Agent Runtimes** → **Add Runtime**:

| Field | Meaning |
|---|---|
| Protocol | `Claude Code` (stream-json) or `Pi (RPC)` |
| Name | Shown in the agent editor and the chat composer |
| Executable | A command on the login-shell `PATH` (`pi`, `spotlight`) or a path; `~` is expanded |
| Arguments | One per line. Placeholders are substituted per launch (below) |
| Environment | Extra `KEY=value` lines. Stored unencrypted in `~/.osaurus/config/harness-runtimes.json`, so don't put secrets here. `OSAURUS_*` names are reserved |

Then pick the runtime from the chat's model picker (each runtime is a column; Claude Code lists Sonnet, Opus, Fable, and Haiku) or in the agent's Configure tab under **Runtime → Runs on**. Both set the same per-agent runtime; picking a model row moves the agent back to Osaurus's own loop. **Test** starts the runtime once: a Pi runtime must answer `get_state`, and a Claude Code runtime must report its sign-in with `claude auth status`.

In the picker, a Claude Code column shows only once its executable resolves on the login-shell `PATH` (or while the agent already runs on it), and reads **Not signed in** when `claude auth status` says so. Osaurus checks both when the picker opens (at most every 30 seconds) and the install state again when runtimes change. Picking a Claude Code row while signed out, or on a runtime whose CLI is missing, opens the same sign-in steps as Settings first; the agent moves only after **Use Claude Code**, and **Back** leaves it on its current runtime and model. When the CLI is too old to report its sign-in, the row applies at once.

### From a configuration document

The declarative config (`osaurus config apply`, `osaurus_config`, `POST /admin/config/apply`) registers runtimes under `harness_runtimes` and moves agents onto them with `runtime`:

```yaml
harness_runtimes:
  - name: Spotlight
    kind: pi_rpc            # claude_code | pi_rpc; required to add, fixed after
    executable: ~/.local/bin/spotlight
    arguments: ["--mode", "rpc", "--session-id", "{chat_id}"]
    environment: { PI_LOG_LEVEL: info }   # merged; plain values only

agents:
  - name: Researcher
    runtime: Spotlight      # or "builtin"
default_agent:
  runtime: Claude Code
  claude_code: { model: opus, allow_writes: true }
```

An installer can also ship a runtime in an Osaurus bundle (`harness_runtimes` in `osaurus-bundle.json`, installed with `osaurus import install --yes`); see [OSAURUS_BUNDLES.md](OSAURUS_BUNDLES.md#6a-harness-runtime-reference).

Runtimes apply before agents, so one document can add a runtime and move an agent onto it. A `runtime` that names no registered runtime fails validation; it never falls back to `builtin`. Adding a runtime, changing its command line or environment, moving an agent onto a harness, and turning on `allow_shell` or `allow_osaurus_config_writes` (Default agent only) are high-risk plan lines that need approval.

### Argument placeholders

| Placeholder | Value |
|---|---|
| `{chat_id}` | The Osaurus chat UUID (lowercase) |
| `{agent_id}` | The agent UUID (lowercase) |
| `{cwd}` | The process's working directory |
| `{system_prompt_file}` | A private (0600) file holding the agent's system prompt, e.g. `--append-system-prompt {system_prompt_file}` |

New Pi runtimes start with:

```
--mode
rpc
--session-id
{chat_id}
```

When a Pi runtime's arguments don't place `{system_prompt_file}` and the agent has a system prompt, Osaurus appends `--append-system-prompt <private file>` itself. A wrapper that doesn't accept that flag should place `{system_prompt_file}` where it wants the file.

## Process lifecycle

- **One process per chat.** It starts on the chat's first message and stays up across turns.
- **Working directory.** The chat's folder, or a private per-chat scratch folder (`~/.osaurus/harness/<chat id>/`) when the chat has none. A folder that can't be read fails the turn with an error naming it; Osaurus never silently falls back to scratch.
- **Restarts.** The process is restarted on the next message after the chat's folder, the agent's system prompt, the agent's Claude Code options, the Osaurus tools it is given (the agent's tool settings, its granted plugin and MCP tools, or, for the Default agent, its teammates), or the runtime's settings change. It is also restarted after it exits or crashes. A running turn is never interrupted for a restart, and the composer locks the folder while a reply is streaming.
- **Resuming.** Claude Code resumes with `--resume <chat id>`. Pi has no RPC command to load a session by an id Osaurus picks, so a Pi runtime resumes only if its arguments key the session on `{chat_id}` (for example `--session-id {chat_id}`). Otherwise a restart starts a fresh harness conversation, and Osaurus warns before a folder change. The Osaurus transcript is always kept.
- **Stop.** Pi gets `{"type":"abort"}`; Claude Code gets a stream-json `interrupt` control request with `cancel_queued`, so a message still waiting behind another turn doesn't run after all; one dropped that way gets no `result`, and the interrupt's receipt settles it. If the turn hasn't settled 8 seconds later, the process is killed and the next message relaunches (and, where supported, resumes) it. Any Osaurus tool call the harness still has open for the chat (a teammate's run, a workflow test) is cancelled when the turn ends, whether or not the harness cancels it itself.
- **Shutdown.** Osaurus closes stdin. If the process hasn't exited 5 seconds later it gets `SIGTERM`, then `SIGKILL` 3 seconds after that. This happens when the chat is closed or deleted, when its tab is torn down, when the agent moves to another runtime (idle processes only), when the runtime is edited or deleted (idle processes only), and when Osaurus quits.
- **Framing.** stdout is JSON Lines split on LF only. U+2028 and U+2029 inside a record are safe. stderr is kept as a bounded tail and shown when the process exits unexpectedly.

### Moving a chat to another model or account

A harness gets only the newest message and keeps its own history, so one that joins a chat late, or returns to it, has missed turns. The next message then carries them.

- **Owners.** Osaurus records per chat which turns each *history owner* has seen. An owner is where the session lives: for Claude Code the effective config directory (`CLAUDE_CONFIG_DIR` in the runtime's environment, else Osaurus's own, else `~/.claude`), so two runtimes that share one are one owner; for Pi the runtime. A runtime whose executable is a script that sets `CLAUDE_CONFIG_DIR` itself can't be told apart. Records are in `~/.osaurus/config/harness-history/<chat id>.json` and go with the chat. A Pi runtime that can't resume has seen nothing once its process ends, so its record is kept in memory only.
- **When turns count as seen.** Once the harness took the message (below), never before. After a failed or stopped message the same turns go with the next one. That message itself is not told to the harness that never took it, only to another one. Turns are matched by id, and a person's message by its text too, so an edited one counts as new and a deleted one is never carried. Replies a harness writes in its own turns count as seen by that harness.
- **What is carried.** *Summary* (default): the last 6 exchanges nearly in full (24,000 characters in all), and for older ones the request and its outcome (8,000 characters). A valid conversation summary of the chat stands in for the turns it covers. *Full History*: the text, up to 200,000 characters, oldest messages left out first, and the text says how many. *Start Fresh*: nothing, now or later, including what a continued chat took over. Reasoning, images and messages kept from models are left out; tool calls become a name and an outcome.
- **Condensing with a model.** Only when a Compaction Model is set, it writes the condensed older part. A local one is used only if it is already loaded. After 30 seconds or on any error the built-in outline goes instead.
- **How it is sent.** On stdin with the message, inside `<earlier_conversation>`, which says it is background and not new instructions. Claude Code gets it as a text block of its own before the person's; Pi gets it before the text in `message`. The chat's own message doesn't change.
- **Commands.** Claude Code runs `/name` only at the start of a prompt, so a message that starts with a command goes alone and the turns wait for the next message.
- **Chats from before this was recorded.** Nothing says which harness saw their turns. If the chat has no Claude Code session file in the owner's config directory, that owner has seen none. If it has, the file's first and last dates say when the session ran: turns from before it began or after it last ran are carried, and older-than-the-records turns in between count as seen. The message that opened the session is dated a little before the file's first line, so the last message up to that line, and what follows, counts as in it; the replies to the last message sent while it ran do too, however late they ended. Another account's turns that fall between the two dates can't be told apart and are not carried. Osaurus reads at most the first and last 1 MB of the file, once per change, keeps only the two dates, and takes an end it can't date for open. Once the harness takes a message, the records above take over. Pi doesn't tell, so with Pi those turns always count as seen.
- **Lost sessions.** When a session file Osaurus saw before is gone, that owner has seen nothing. When `--resume` finds no conversation, the retry starts a new session and carries the whole chat, with a notice in the reply. When `--session-id` is already in use, the retry resumes it and leaves out the turns from before records were kept.
- **The person's say.** The line above the composer names the destination, and its menu sets the mode for this switch; the choice is kept across relaunches. Runs with no window use that choice, else Settings > Chat > **When Switching Models**. Chats on another Mac or a remote agent show nothing: their host sends the message.

Osaurus's own loop sends the whole transcript with each request, so nothing is needed when a chat moves to it.

### Turns Claude Code starts by itself

When a background task or subagent finishes, Claude Code answers it in a turn nobody sent, with a `result` of its own.

- **Whose turn a `result` ends.** Osaurus sends a `uuid` with each message. A `result` ends the open reply when it lists that uuid (`user_message_uuids`, or `user_message_uuid` before 2.1.259), or when no background delivery started the turn: its `origin` is absent, as for commands, blocked prompts, errors and older CLIs. A `result` whose `origin.kind` is `task-notification`, `peer` (a subagent's report), `coordinator` or `channel` and that doesn't list the uuid neither ends nor fails the reply, even when it arrives first.
- **A message that never gets a result.** Claude Code sends none for a message a hook dropped while another turn ran, and before 2.1.265 it doesn't say that it took a message into its own turn. After a `result` that leaves the message open, the reply waits up to 30 seconds for the next turn to begin (`init`), then settles, or fails when Claude Code never took the message. Time spent in a turn doesn't count.
- **In the chat.** A turn Claude Code starts itself becomes a reply with no message before it, under the line "Continued after a background task". It takes the path of every reply: streamed, saved, with tool activity, the running ring, Stop, unread marks and notifications, and messages sent meanwhile wait for it. A closed chat is continued in the background, like a chat that gets a relay message. Output is kept from the first event until the chat takes it, so a chat that is busy or still loading loses nothing. A turn with no output shows nothing, unless it failed.
- **A message sent just as one starts.** Claude Code takes the message into the turn it is in. The reply then holds that turn's whole output.
- **Relaunches.** Changed settings never cut such a turn off; the relaunch waits for its end.
- **Computer Use** stays blocked: nobody asked for the turn.

A Pi harness ends every turn with `agent_settled` and starts none itself, so none of this applies to it.

### When a message counts as received

- **The rule.** Claude Code 2.1.265 and later names each message it takes in, on the first reply frame and on the `result`. Until then the message has only been written to the process. Pi and older Claude Code versions never name one, so there a message counts as received once it was written and the turn gave output or ended without an error.
- **Messages Osaurus delivers** (a chat relay message, a finished process) stay in their queue until then: the turn shows in the chat but isn't saved, and nothing is acknowledged to the sender. When the turn ends without it, the message goes back to the front of the line and is offered again after 20 seconds, then 40, up to 10 minutes. It is never dropped. Deliver Waiting Messages tries at once.
- **Stop.** Whether a stopped message was received is known once Claude Code settles. One it had begun with stays in the chat; one it hadn't goes back in line.
- **Messages a person typed** stay in the chat and show the failure.
- **A silent process.** A message fails after 5 minutes in which no turn begins and the process writes nothing. The next message starts a new process.
- **Sending again** uses a new `uuid`: Claude Code ignores one it has already seen, even a cancelled one.

## Environment

Every harness process gets these variables. They always win over the runtime's own environment lines.

| Variable | Value |
|---|---|
| `OSAURUS_CHAT_ID` | The Osaurus chat UUID. Stable across restarts; use it as your chat or case key |
| `OSAURUS_AGENT_ID` | The UUID of the agent the chat runs as |
| `OSAURUS_AGENT_TOKEN` | A credential scoped to that agent (below). Present it as `Authorization: Bearer <token>` |
| `OSAURUS_API_BASE` | The local server, e.g. `http://127.0.0.1:1337`, from the configured port. The OpenAI-compatible API is under `/v1`. The server may be stopped; `GET /health` tells you |
| `OSAURUS_WORKING_DIRECTORY` | The working directory the process started in (the chat's folder or its scratch folder) |
| `OSAURUS_MCP_BRIDGE_GRANT` | The same token, under the name `osaurus mcp` (the stdio MCP proxy) reads, so a harness that runs the proxy is attributed to the agent automatically |

The rest of the environment is Osaurus's own, with these changes:

- `PATH` is the user's login-shell `PATH` (so tools installed by mise, nvm, asdf, Homebrew, and similar managers resolve), with the directory of a `#!/usr/bin/env node` script's interpreter placed first.
- `CLAUDECODE` and any inherited `OSAURUS_MCP_BRIDGE_GRANT` are removed.
- For Claude Code, `ANTHROPIC_API_KEY` is also removed, so runs stay on the user's signed-in Claude subscription.

## The agent token

`OSAURUS_AGENT_TOKEN` is minted for one process, given only to that process (through its environment, never its arguments), and revoked when the process exits or Osaurus quits. It has no time limit while the process lives, and it keeps working if the Osaurus server is stopped and started again. It also carries the chat: tools called with it run as that chat (the Architect's draft tools act on the chat's draft, and a workflow's forms ask in the chat while it is open in a window).

It is honored only on connections from this Mac's loopback interface, even when the server is exposed to the network. With it, a harness can call:

| Route | Use |
|---|---|
| `GET /health`, `GET /mcp/health` | Liveness |
| `GET /mcp/tools`, `POST /mcp/call` | Osaurus tools, as the agent |
| `GET /v1/models`, `/v1/tags`, `/v1/show` | Model discovery |
| `POST /v1/chat/completions`, `/v1/completions`, `/v1/messages`, `/v1/responses` | Inference on Osaurus's local and cloud models, e.g. as a Pi provider with base URL `$OSAURUS_API_BASE/v1` |

Any other route (`/admin/*`, `/agents/*`, pairing, credits, and the rest) returns `403` with error code `harness_token_scope`.

On the MCP routes the token binds the agent's identity, so tools behave as they would for that agent, but it never widens what the agent may do:

- `/mcp/tools` lists, and `/mcp/call` runs, only the tools the agent's own tool settings allow, narrowed to the token's list when it has one. A Claude Code token lists exactly the agent's resolved surface: the built-in tools its settings turn on, its workflow tools, its granted plugin and MCP tools, and `osaurus_inspect` / `osaurus_help`; for the Default agent that is `status`, `run_workflow`, and the inspect tools. Tools whose permission is **Ask** are refused, because nobody can approve a prompt from inside a harness.
- The exception is `run_workflow` while the token's chat is open in a window. The call then runs as that chat's own call (not an external surface, prompts allowed, the chat's folder), so a teammate the Default agent hands a request to shows its approvals and macOS permission panels in the app, and the run's card attaches to the harness's tool row. A harness call never parks the turn: it waits for the run, forms included. With no window open it stays external and any prompt is refused.
- `osaurus_inspect` and `osaurus_help` (read-only, no secrets) work for any agent whose token grants them.
- `osaurus_config` (configuration changes) is refused unless the runtime grants it, and only ever runs for the Default agent. Today that means the Default agent on Claude Code with **Allow Osaurus configuration changes** on. An apply raises a card on this Mac that neither the phone, the API nor the command line can answer; after 5 minutes without an answer nothing is changed.
- `clarify` asks the person a question and returns their answer (`HarnessClarifyBridge`). A Claude Code agent's token lists it when the agent's **Clarify** setting is on, in auto or manual tool mode, and `/mcp/tools` shows it to any token bound to a chat, because Claude Code reads its tool list once per process. `/mcp/call` runs it only while a person can answer in the token's chat: a window shows the chat and its turns come from that window (source `chat` or `imported`). On an API, channel, automation, delegation or shared-agent run a call returns "No one is here to answer; ask in your reply instead." so the model asks in plain text. The description tells the model to ask any question that needs the person's answer before it continues, with 2 to 4 options and its recommended option first, and not to repeat the question in its reply.
- While the question is open the chat shows the question card, its sidebar row and tab show the waiting question mark, and a blocking attention item (kind `clarification`, the chat's session id) sends the "has a question" notification and reaches the paired phone, exactly like a built-in loop's question. An answer from the card, the notification's Reply field or the phone is the call's result and closes the others. The card closes after 14 minutes; Stop closes it and returns "The person stopped this turn before answering"; either way the waiting state and the notification clear.
- Always refused: the built-in loop's control tools (`todo`, `complete`, `speak`), and `prompt_working_folder` (it would restart the harness mid-turn).
- Never listed for a Claude Code agent: the capability loaders (`capabilities*`, since Claude Code's tool list is fixed at launch, granted tools are listed directly), `configurator_handoff` and `architect_handoff` (they run a sub-loop on a built-in model), and tools whose result only becomes a chat card inside Osaurus's own loop (`share_artifact`, `image`, `video`, `render_chart`).
- `computer_use` runs Osaurus's own Computer Use loop, never on the harness's model. It is listed and callable only when all of these hold: the agent's **Computer Use** switch is on (Agents > *agent* > Abilities > Subagents > Computer Use) with Tools on; a Computer Use model is set, the agent's own (Abilities > Subagents > Computer Use > Model) or the default in Models > Model Defaults > **Computer Use Model** (the third step of the usual order, the agent's chat model, never applies to a harness agent); and the call comes from a turn a person started in a chat window on this Mac. A turn started by an automation, a channel, the API, a paired device, or a delegated run is refused with "Computer Use runs only from a chat open on this Mac". With no model set, the call is refused with an error naming both places to set one; a set model that isn't installed or connected stops the run with an error naming it. The call then runs as the open chat's own call: the run's live steps attach to the harness's tool row and stay there when it ends, approval and take-over cards show in that chat's window, and Autonomy, Agent Ceilings, per-app rules, Max Steps per Run, Lock App While Working, Accessibility and Screen Recording checks, and Stop all apply as in a native chat. Stopping the chat's turn cancels the run.
- Refused with an "external harness" error: Browser Use. It runs Osaurus's own sub-loop on the agent's model, which a harness agent doesn't have.
- A revoked or unknown token presented on the bridge header is rejected; it never falls back to unauthenticated loopback access.

A `POST /mcp/call` body is `{"name": "<tool>", "arguments": {…}}`. `osaurus mcp` forwards the client's id for the call (Claude Code's `_meta["claudecode/toolUseId"]`) as `X-Osaurus-Tool-Call-Id`, so Osaurus can tie the call to the tool row the chat shows: a live run attaches to it, and when the call ends the row shows the arguments Osaurus received and the result it returned (kept per chat, newest 200 calls, each field cut at 64,000 characters, dropped when the chat's harness closes). A call can run as long as its tool does (`workflow_test` runs a whole workflow), so don't put a short timeout on it. `osaurus mcp` waits 15 minutes by default; set `OSAURUS_MCP_CALL_TIMEOUT` (seconds) to change that.

## The Architect on a harness

The Architect (the workflow designer) can run on Claude Code or Pi. Its surface is fixed, whatever the runtime or its Claude Code options say:

- **Instructions.** Its own built-in instructions, plus the person's extra instructions, plus a harness section: the draft is its only output, `clarify` returns the person's answer from the chat's question card, and it stops after `workflow_propose_save`.
- **Tools.** `workflow_draft`, `workflow_test`, `workflow_runs`, `workflow_discover`, `workflow_propose_save`, `osaurus_inspect` (the narrowed form its own loop gets), and `clarify`. Its token grants exactly these and never `osaurus_config`; `clarify` is listed only for a token that names it. The Architect keeps its own description and asks whenever its card can show, without the notification.
- **Questions.** `clarify` (`HarnessClarifyBridge`) shows the question on the open chat's question card and holds the tool call until the person answers; the answer is the call's result. The card closes after 14 minutes, under Claude Code's 15-minute MCP tool timeout, and says when. Closing the card, the time running out, or no window showing the chat returns a failure that tells the model to ask in a plain reply. Stop closes the card. No built-in harness tools: Claude Code runs with `--tools ""`, Pi with `--no-builtin-tools`.
- **Server.** The tools need the Osaurus server. When it isn't reachable at launch, the Architect is told its tools aren't connected and says so instead of improvising; the process relaunches with the tools once the server is back.
- **Save card.** A successful `workflow_propose_save` raises the same Save card as on Osaurus's own loop when the turn ends. Only the card's Save writes.

## Pi RPC

Osaurus speaks Pi's `--mode rpc` protocol (tested against Pi 0.83).

Sent to the harness:

- `{"id", "type": "prompt", "message", "images": [{"type": "image", "data": <base64>, "mimeType"}]}`, one per user message. Only the newest message is sent; the harness keeps its own history. Attached documents are inlined into `message` as text.
- `{"type": "abort"}` on Stop.
- `{"type": "extension_ui_response", "id", …}` answering a dialog with `value`, `confirmed`, or `cancelled: true`.
- `{"id", "type": "get_state"}` after a prompt is accepted with no `agent_start`, to tell a prompt that an extension command consumed (no run will follow) from one still starting. Test also sends one.

Read from the harness:

- A `prompt` response with `success: false` fails the turn. "No API key", "/login", and "no model selected" errors read as a sign-in problem.
- `message_update` with `text_delta` and `thinking_delta` streams text and reasoning.
- `tool_execution_start` and `tool_execution_end` show as tool activity.
- `auto_retry_*`, `compaction_*`, and `extension_error` show as notices.
- `extension_ui_request`: `select`, `confirm`, `input`, and `editor` open a dialog in the chat (cancelled on Stop or when the chat is headless). `notify` and `setStatus` become inline notices. Terminal-only requests are ignored.
- `message_end` carries usage for tokens per second. A final `stopReason: "error"` fails the turn.
- `agent_settled` ends the turn.

Osaurus can't confine a Pi harness's tools. Narrow them with `--tools` in the runtime's arguments.

Pi has no MCP client. For the Architect, Osaurus loads a bundled extension (`-e <app bundle>/osaurus-pi-extension.ts`) that lists the token's tools from `GET $OSAURUS_API_BASE/mcp/tools`, registers each as a Pi tool with its JSON Schema, and runs it through `POST /mcp/call` with the `X-Osaurus-Bridge-Grant` header. `workflow_propose_save` returns `terminate: true`, so the turn ends on the Save card. Other agents' Pi runs don't load it; a harness author can do the same from their own extension with `OSAURUS_AGENT_TOKEN`.

## Claude Code

The runtime launches:

```
claude --print --input-format stream-json --output-format stream-json --verbose
       --include-partial-messages --strict-mcp-config --model <alias>
       [--effort <level>] --thinking-display summarized [--system-prompt-snapshot off]
       (--session-id | --resume) <chat id> <permission flags>
       [--mcp-config <file>] [--append-system-prompt-file <file>] <runtime arguments>
```

Verified against Claude Code 2.1.212 and 2.1.308; self-started turns and interrupt receipts against 2.1.356.

The per-agent settings below are the agent's **Claude Code Options**: on a custom agent's Configure tab, and on Settings → Orchestrator for the Default agent.

- **Effort and thinking.** `--effort` is passed only when the agent's **Claude effort** is set; Default leaves Claude Code on its own per-model default. `--thinking-display summarized` makes Claude Code stream thinking summaries. In `--print` mode it ignores the `showThinkingSummaries` setting and sends empty thinking, so the flag is required.

- **Execution mode.** *Agent* runs with `--permission-mode dontAsk` and an allow list: `Read`, `Grep`, and `Glob`; `Edit(//<real folder path>/**)` when **Allow file changes** is on (symlinks resolved, so `/tmp/x` becomes `//private/tmp/x`); `Bash` when **Allow shell commands** is on; and the agent's Osaurus tools (`mcp__osaurus__<name>`) when **Use Osaurus Tools** is on, the default. *Text only* disables every tool.
- **Visible built-ins.** `--tools` names the only built-ins the model sees: `Read`, `Grep`, `Glob`, `TodoWrite` (where the CLI still has it; unknown names are ignored), plus `Edit`, `Write`, `NotebookEdit` with file changes and `Bash`, `Monitor` with shell commands. It is an allow list because new CLI releases add built-ins (sub-agents, agent teams, scheduling, worktrees) that a deny list never names. `--disallowedTools` stays as a second layer.
- **Refusals.** A call `dontAsk` refuses shows a tool card naming the setting to change. A call to a tool the run doesn't have ("No such tool available") says so instead of the generic failure. A `can_use_tool` control request (a permission prompt routed to the host) is denied at once, and any other control request is refused, so a turn never waits on a question nobody can answer.
- **Writes and shell.** File edits are limited to the chat's folder. Shell commands can't be confined.
- **System prompt.** The agent's system prompt is passed through a 0600 file, never through argv. When the CLI supports it, `--system-prompt-snapshot off` makes a resumed session read the current prompt instead of replaying the first turn's, so a relaunch after the prompt or the server's state changed takes effect.
- **Osaurus tools.** Claude Code reaches them through `osaurus mcp` and the per-process token. The same resolved list goes to the token, to the proxy's `--tools`, and (namespaced) to `--allowedTools`, so the server stays the trust boundary. The system prompt file says which tools are attached, or why none are (Use Osaurus Tools off, the agent's tools off, the server down, or the bundled CLI missing). For the Default agent it also lists its teammates from the `run_workflow` catalog, since Osaurus's own composed prompt never reaches a harness. Tool cards show the tools without the `mcp__osaurus__` prefix. `MCP_TOOL_TIMEOUT` is set to 15 minutes unless the runtime's environment sets it, so long `workflow_test` and delegated runs finish.
- **Context usage.** The composer's context chip shows Claude Code's own numbers, not an Osaurus estimate (Osaurus never sees Claude Code's system prompt, tools or compaction). The size is the last main-loop API call's `input_tokens + cache_read_input_tokens + cache_creation_input_tokens`, read from the `usage` on each `assistant` message; calls that carry a `parent_tool_use_id` (subagents) are skipped. This is the same sum Claude Code's status line reports as the tokens in the context window. The window is the main model's `contextWindow` from the `result` frame's `modelUsage`; until one arrives it is estimated from the model id (1M for `[1m]` variants, Fable, Sonnet 5+, Haiku 5.5+ and Opus 4.7+, otherwise 200K) and the popover says so. Taking the newest call means a compaction shows as a drop. The chip turns amber at 85% of the window, as for native chats. The window is the model's full window, not Claude Code's auto-compact window (400K by default on 1M models), which the stream does not report. The latest reading per chat is kept in `~/.osaurus/config/harness-context-usage.json`, so the chip shows after a relaunch; deleting the chat removes it. A new chat shows no chip until its first reply.
- **Background work.** The chat keeps its running ring (sidebar row, tab, agent icon) while Claude Code is still working after a turn ends: background shell commands, Monitor watches, background subagents and workflows, and long MCP calls it moved to the background. Osaurus reads Claude Code's `system/background_tasks_changed` frames, each the full live set, and leaves out entries marked `ambient` (Claude Code's own housekeeping). When a task ends (`system/task_notification`), Claude Code answers it in a turn of its own that Osaurus didn't send; the ring holds from the notification until that turn's `result` frame, so it doesn't blink off between the two. The ring stops when the set is empty and no such turn is open, or when the process exits. MCP server processes never count. Stop works on a turn as before and does nothing more to background work; if the process is killed after the 8 second grace, its work ends with it and so does the ring. Needs Claude Code 2.1.203 or later; older versions report no background work, so their chats show the ring only during a turn.
- **Session ids.** The chat id doubles as the Claude Code session id. If Osaurus guesses wrong about whether a session exists ("already in use" or "No conversation found"), it retries once with the other flag.
- **Fast mode (`/fast`).** In a chat whose agent runs on Claude Code, type `/fast` to toggle [fast mode](https://code.claude.com/docs/en/fast-mode), or `/fast on` / `/fast off` to set it (case-insensitive). The command is handled by Osaurus: it never reaches the model and starts no turn. In any other chat the text is sent as usual. The setting is per chat, off by default, and kept in `~/.osaurus/config/claude-code-fast-mode.json`. While it is on, the launch adds `--settings` with `"fastMode": true`, merged into a `--settings` the runtime's own arguments already pass (inline JSON is merged in place; a settings file is merged into a private 0600 copy, so the user's file is never rewritten). A non-interactive session reads fast mode only at start, so a change stops an idle chat's process and the next message relaunches it with `--resume`, keeping the conversation; during a reply it applies from the next message. The chat shows local notices: turning it on in a chat with history first warns that fast mode keeps its own cache, so the whole conversation so far (with an estimated message and token count) is re-processed and billed again at fast-mode prices, and suggests a new chat or `/clear` first; then "Fast mode ON ↯", plus a usage-credits note the first time in that chat. Turning it off notes the conversation is billed once more at normal prices. Fast mode needs a supported model and, on subscription plans, usage credits turned on; see the Claude Code fast mode docs for the requirements. **Showing it.** While fast mode is on, the composer's chip row shows an amber "↯ Fast" chip (tooltip "Fast mode is on: billed to usage credits. Click to turn off."); clicking it runs the same path as `/fast off`, including its notice and the process relaunch. Chats with it on also show a small "↯" beside their title in the sidebar, so every chat that has it on is visible without opening it. Both follow the setting as it changes and read the store's in-memory state. **Telling the agent.** While it is on, the launch's appended system prompt gains one line ("Fast mode is on for this chat (Osaurus /fast); it bills to Claude usage credits. Tell the user if asked.") so the model can answer "is fast mode on?"; nothing is added when it is off. **Out of credits.** Claude Code's docs say that when usage credits run out mid-session it retries each rejected fast request at standard speed and, in stream-json mode, emits a `system` message with subtype `notification` carrying "Fast mode disabled · Out of usage credits" once per turn, with fast mode left on in the process. Osaurus watches for that frame (the text is matched in any top-level string field, since the docs name the text but not the field), shows "Fast mode is unavailable: usage credits are off. Fast mode was turned off for this chat." and turns the chat's setting off, so the next message relaunches at standard speed.
- **Upgrading.** Earlier builds ran Claude Code as `claude-code/<alias>` models. On launch, any agent whose own or inherited model is one of those ids moves to the Claude Code runtime with that alias as its **Claude model**. An agent that already has an explicit runtime keeps it. The dead model ids are cleared, so the check costs nothing afterwards, and an agent restored from an old backup still gets moved.
- **Rate limits.** Headless runs never execute Claude Code's status line, so Osaurus records each `rate_limit_event` frame in `~/.osaurus/config/claude-code-rate-limits.json` (0600, written atomically, at most about once a second) for other local tools to read. The shape is `{"version":1,"limits":[{"runtime_id","runtime_name","config_dir","rate_limit_type","status","utilization","resets_at","updated_at","utilization_updated_at"}]}`. There is one row per runtime and window (`five_hour`, `seven_day`, ...), replaced whenever Claude Code reports that window again, so it updates during turns, not on a timer. `config_dir` is the runtime's `CLAUDE_CONFIG_DIR` or `null`; one frame can update several windows (`unifiedWindows`); a frame that omits `utilization` keeps the last one reported for the same window, and `utilization_updated_at` says when that was; `utilization` and `resets_at` are `null` when nothing is known; times are ISO 8601. The file holds no message content and no credentials.

## What doesn't run on a harness (yet)

- A `run_workflow` hand-off to a harness agent. Harness agents are left out of the Orchestrator's roster.
- `/agents/{id}/run`.
- Browser Use for a harness agent, and Computer Use for one with no Computer Use model set or from a turn no person started in a chat window on this Mac.
- Apple app tools called directly by a custom agent on Claude Code (they stay external-only); the Default agent reaches them by handing the request to an agent that has them.
- `clarify` and other Osaurus tools in non-Architect Pi runs.

Each of these returns a typed error naming the harness rather than silently running the agent on Osaurus's loop with different settings. Multiple folders per chat (Claude Code's `--add-dir`) are not supported.
