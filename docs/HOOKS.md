# Hooks

Hooks are your own shell commands that Osaurus runs at fixed points in an agent's work: before and after a tool call, when you send a message, on a chat's first message, and when a turn ends. They follow the [Claude Code hooks reference](https://code.claude.com/docs/en/hooks) as closely as Osaurus allows, so a hook written for Claude Code usually works here unchanged.

Hooks are off by default. Turn them on with **Run Hooks** in Tools & MCP → All Tools. The **Hooks File** row below it shows how many hooks loaded and lists every entry Osaurus had to skip.

## The file

Hooks live in `~/.osaurus/config/hooks.json` (inside the active Instance's data folder). The shape is Claude Code's `hooks` block:

```json
{
  "hooks": {
    "PreToolUse": [
      {
        "matcher": "shell_run|file_write",
        "hooks": [
          { "type": "command", "command": "~/bin/check-tool.sh", "timeout": 10 }
        ]
      }
    ],
    "Stop": [
      { "hooks": [{ "type": "command", "command": "say done" }] }
    ]
  }
}
```

Three levels: an event name, a list of matcher groups, and in each group the `hooks` (handlers) to run.

The file is local to this Mac and is edited by hand:

- It is plain JSON, never synced to other devices, and not part of the encrypted backup export (which only carries `.osec` files).
- `osaurus_config` cannot change it: hooks are not one of its sections.
- No agent can write it, even when `~/.osaurus` or a folder above it is the working folder. Every agent write path (`file_write`, `file_edit`, `file_copy` destinations, redaction, database exports) refuses the file and every folder above it, after resolving `..`, symlinks and letter case, with "hooks.json can only be edited by you, outside Osaurus." `shell_run` refuses a command that names the file, the config folder or the data folder, and its Seatbelt profile denies writing, deleting or renaming the file and the folders above it at the kernel level, so a path built at run time is refused too. Reading the file stays allowed.
- Osaurus re-reads it whenever it changes on disk, so you don't need to restart.

A broken entry (bad JSON type, unknown event, unsupported field) is skipped with a warning in the settings pane; the rest of the file still loads.

### Handler fields

| Field | Supported | Notes |
| :- | :- | :- |
| `type` | `"command"` only | `http`, `mcp_tool`, `prompt` and `agent` entries are skipped with a warning. |
| `command` | yes | Run with `/bin/sh -c` (shell form). |
| `args` | yes | Exec form: `command` is resolved on `PATH` and run with these arguments, no shell. |
| `timeout` | yes | Seconds. Default 60 for every event. |
| `surfaces` | Osaurus only | Outside surfaces this hook also runs for. See [Safety](#safety). |
| `if` | no | The hook is skipped with a warning (running it unfiltered could be wrong). |
| `shell` | `"bash"` only | Runs in `sh`, as on macOS in Claude Code. `powershell` is skipped. |
| `async`, `asyncRewake` | no | Warned; the hook runs in line instead. |
| `onFailure` | no | Warned; a failed hook never blocks. |
| `statusMessage`, `once` | ignored | |

### Matchers

The `matcher` follows Claude Code's rules:

| Matcher | Meaning |
| :- | :- |
| `"*"`, `""` or omitted | Every occurrence. |
| Only letters, digits, `_`, `-`, spaces, `,` and `\|` | Exact names, separated by `\|` or `,`. |
| Anything else | Unanchored regular expression (`^mcp_` matches names starting with `mcp_`). |

PreToolUse, PostToolUse and PostToolUseFailure match the Osaurus tool name (`shell_run`, `file_write`, an MCP tool's exposed name, ...). SessionStart matches the source, which is always `startup` in Osaurus. A matcher on UserPromptSubmit or Stop is ignored, as in Claude Code. The same command listed twice for one event runs once.

## Events

| Event | When | Can block |
| :- | :- | :- |
| `PreToolUse` | After a tool call's arguments pass validation, before the approval card and the tool body. | Yes |
| `PostToolUse` | After a tool call succeeds. Not after a failed one, or a command that exited non-zero. | No (feedback only) |
| `PostToolUseFailure` | After a tool call that ran ends in failure (a thrown error, an error result or a non-zero exit). See [Failed calls](#failed-calls). | No (feedback only) |
| `UserPromptSubmit` | When you send a typed message in a chat, before the model sees it. | Yes |
| `SessionStart` | Before the first message of a new chat reaches the model (source `startup`). | No |
| `Stop` | When a turn ends cleanly (not after you press Stop or on an error). | Yes (keeps the agent working) |

PreToolUse, PostToolUse and PostToolUseFailure fire at the one tool check every surface shares (`ToolRegistry.execute`), so they cover in-app chats, subagents and workflow steps a chat starts, and Osaurus tools called by a Claude Code (or other harness) chat through the local bridge. They do not see the harness's own built-in tools (Claude Code's Bash, Edit, and so on): Claude Code runs its own `~/.claude/settings.json` hooks for those.

UserPromptSubmit, SessionStart and Stop fire for Osaurus agent chats. They do not fire for a harness chat (the harness runs its own), a chat answered by another Mac, or a delegated subagent session. A Stop hook's continuation does not fire UserPromptSubmit.

In a parallel tool batch, PreToolUse runs for each call while approvals are resolved, in model order, before any call executes; a block there stops the rest of the batch the same way a denied approval does.

### Failed calls

PostToolUseFailure fires once for a call whose tool body ran and came back as a failure. It does not fire when the call never ran or was refused: an unknown tool, arguments that fail validation before the tool starts, a PreToolUse deny, a Deny on the approval card or a policy refusal. A result of kind `rejected`, `user_denied` or `permission_denied` counts as a refusal even when the tool itself returns it. A cancelled call does not fire it either.

A command that exits non-zero (`shell_run`, `sandbox_exec`) fires PostToolUseFailure instead of PostToolUse, as in Claude Code, although Osaurus still shows the model a successful result carrying `exit_code`. Its `error` is `Exit code N` on the first line, then stderr and stdout. A command you stop yourself is not a failure.

The hook cannot block or change the result; it can only add text next to it.

## Input

Each hook gets one JSON object on stdin.

Common fields:

| Field | Notes |
| :- | :- |
| `hook_event_name` | The event. |
| `session_id` | The Osaurus chat id (empty for a tool call with no chat). |
| `cwd` | The chat's working folder, or your home folder. Also the process's working directory. |
| `origin` | Osaurus only: `chat`, `harness`, `api`, `plugin`, `channel`, `automation` or `remote`. |
| `model` | The model of the turn, when known. |
| `osaurus_agent_id` | Osaurus only: the agent the call runs as. |

Event fields:

| Event | Fields |
| :- | :- |
| PreToolUse | `tool_name`, `tool_input` (the validated arguments), `tool_use_id` |
| PostToolUse | `tool_name`, `tool_input`, `tool_response` (the tool's result envelope), `tool_use_id`, `duration_ms` |
| PostToolUseFailure | `tool_name`, `tool_input`, `tool_use_id`, `error` (the failed result as the model receives it, usually the JSON envelope with `ok: false`, `kind` and `message`; for a non-zero exit, `Exit code N` and the output), `is_interrupt` (always `false`), `duration_ms` |
| UserPromptSubmit | `prompt` |
| SessionStart | `source` (`startup`) |
| Stop | `stop_hook_active`, `last_assistant_message` |

Environment: the hook inherits Osaurus's environment plus `OSAURUS_HOOK_EVENT`, `OSAURUS_PROJECT_DIR` and, so Claude Code scripts keep working, `CLAUDE_PROJECT_DIR` (both set to `cwd`).

## Output

Exit codes, as in Claude Code:

- **0**: success. JSON on stdout (one object, nothing else) is applied. On UserPromptSubmit and SessionStart, plain stdout is added as context.
- **2**: block. stderr is the reason (a blocking JSON decision's reason wins). On PreToolUse the call stays blocked even if the JSON says `allow`. On PostToolUse and PostToolUseFailure the tool already ran, so stderr is only shown to the model next to the result.
- **Anything else**, a crash, a timeout, a command that will not start, or stdout that looks like JSON but cannot be read: a non-blocking error. The action goes ahead and the failure is logged (category `hooks`). A JSON object that validates still decides whatever the exit code.

JSON fields Osaurus reads:

| Field | Events | Effect |
| :- | :- | :- |
| `hookSpecificOutput.permissionDecision` | PreToolUse | `deny` blocks the call with `permissionDecisionReason` shown to the model. `ask` shows the approval card for this call even where a setting would skip it (and refuses the call where no one can answer). `allow` skips the card where a setting could skip it; the tool row then reads "Allowed by hook" and the call's audit trail (chat history, Insights) records `hook_allow`. `defer` is read as no decision. Precedence: deny > ask > allow. |
| `hookSpecificOutput.updatedInput` | PreToolUse | Replaces the arguments; validated again before the gate. |
| `hookSpecificOutput.additionalContext` | all | Added for the model: next to the tool result (`hook_context` array in the result JSON), as a `hook-context.md` attachment on the message (UserPromptSubmit, SessionStart), or as the continuation (Stop). |
| `decision: "block"` + `reason` | UserPromptSubmit, PostToolUse, PostToolUseFailure, Stop; PreToolUse (deprecated form of deny) | Blocks the prompt (reason shown above the composer, your draft is put back), adds the reason next to the tool result, or keeps the agent working with the reason as its next instruction. |
| `hookSpecificOutput.updatedToolOutput` (or `updatedMCPToolOutput`) | PostToolUse | Replaces the result the model sees. |
| `continue: false` + `stopReason` | UserPromptSubmit, Stop | Blocks the prompt; ends the turn on Stop (wins over a block). |
| `systemMessage` | all | Logged only. |

A Stop hook that blocks sends its text back as a "Stop hook feedback" message, and the agent keeps working. After eight continuations in a row Osaurus ends the turn anyway, as Claude Code does; `stop_hook_active` is true on every continuation. A Stop exit 2 with blank stdout and a "No such file" or "can't open" stderr is read as a wrong script path, not a block.

Text fields are capped at 10,000 characters.

## Safety

- **Off by default.** Nothing runs until you turn on Run Hooks.
- **Native surfaces only by default.** Hooks fire for `chat` (in-app chats and what they start) and `harness` (Osaurus tools a harness chat calls). Events from the HTTP API or MCP callers (`api`), plugins (`plugin`), Agent Channels (`channel`), schedules, watchers, webhooks and email (`automation`), and runs hosted for another device or teammate (`remote`) fire a hook only when its entry opts in: `"surfaces": ["api"]`. Text from those surfaces can be written by someone else, so check `origin` and treat the input as untrusted.
- **Fail open.** A hook that crashes, times out or prints garbage never blocks. Only exit code 2 or an explicit decision does.
- **Gates stay.** A hook cannot loosen a Deny policy, macOS permissions, the external-surface deny list, per-call tools (sends, deletes, configuration changes) or MCP tools their server marks destructive: those keep their card even on `allow`.
- **Tests never run your hooks.** A test process never reads `hooks.json` from your real `~/.osaurus`.
- Hooks run as you, outside any sandbox, with your environment, exactly like Claude Code command hooks. Only put commands you trust in the file.

## Differences from Claude Code

- Events not fired yet: PostToolBatch, PermissionRequest, PermissionDenied, Notification, SubagentStart, SubagentStop, SessionEnd, PreCompact, PostCompact, StopFailure, Interrupt and the rest. Entries for them are kept out with a warning.
- Only `command` handlers. No `if`, `async`, `asyncRewake`, `onFailure`, `once`, `statusMessage` or PowerShell.
- Default timeout is 60 seconds for every event (Claude Code: 600, and 30 for UserPromptSubmit).
- One user file only: no project, local, managed, plugin, skill or agent hook locations, and no `/hooks` menu.
- SessionStart fires on a chat's first message with source `startup` only (no `resume`, `clear`, `compact` or `fork`); its context reaches the model with that message. Output fields `initialUserMessage`, `sessionTitle`, `watchPaths` and `reloadSkills` are ignored.
- UserPromptSubmit: `sessionTitle`, `suppressOriginalPrompt` and `attachments` are not supported. Context rides as a visible `hook-context.md` attachment rather than a hidden system reminder.
- PreToolUse `ask` and `allow` apply to the Osaurus approval card (see above); `defer` has no meaning. Tool names are Osaurus's (`shell_run`, `file_write`, ...), not Claude Code's (`Bash`, `Write`).
- Input fields not sent: `transcript_path` (chats live in a database, not a file), `prompt_id`, `permission_mode`, `effort`, `context_window`, `scratchpad_dir`, `agent_id`/`agent_type`, `mcp_server`, Stop's `background_tasks` and `session_crons`, SessionStart's resume fields.
- `continue: false` is not honored on PreToolUse, PostToolUse or PostToolUseFailure; `systemMessage` is logged, not shown; `terminalSequence` and `classifierContext` are ignored.
- Several hooks for one event run in parallel; when more than one returns `updatedInput` or `updatedToolOutput`, the last in file order wins.
