# Chat relay

One chat can message another by name. Built-in tools do it: `chat_list` finds the chats, `chat_send` delivers a message, `chat_hold` lets a receiver promise a reply it will send later, `chat_archive` / `chat_unarchive` archive and restore chats, and `chat_create` starts a new chat. They work from native Osaurus chats and from harness chats (Claude Code and other [Agent Runtimes](HARNESS_RUNTIMES.md)).

## What happens to a message

1. The sender calls `chat_send`. The message becomes a new user turn in the target chat and wakes it. A chat that is busy gets the message when it is free. A closed chat is resumed in the background. Delivery reuses the host-continuation path that returns a finished background process to its chat (`Subagent/HostContinuationInbox.swift`), so it survives a relaunch.
2. The text the receiver sees names the sender and tells it to answer with `chat_send` (`to` = the sender's chat id, `in_reply_to` = the message id), or to call `chat_hold` first when it will answer later.
3. A reply is always expected for a new message. If the receiver's turn ends without one, and it did not hold the message, the service sends an automatic acknowledgement back. A bare acknowledgement is written into the sender's transcript without waking it. A reply with content wakes the sender.
4. A message sent with `in_reply_to` is a reply and never asks for another reply.

## Tools

### `chat_list`

| Argument | Required | Meaning |
| -------- | -------- | ------- |
| `query`  | no | Case-insensitive substring filter on the chat title |
| `limit`  | no | Most chats to return. Default 25, maximum 100 |
| `archived` | no | `exclude` (default) lists active chats, `only` archived chats, `include` both |

Returns chats sorted by last activity, newest first. Each entry has `id` (lowercase UUID), `title`, `last_active` (ISO 8601), `is_open` (open in a window or held by a live session), `is_harness_agent`, `archived`, and `created_by` (the chat that started it with `chat_create`) when set. The caller's own chat is left out. The result also carries `total_matching` and `truncated`.

### `chat_send`

| Argument | Required | Meaning |
| -------- | -------- | ------- |
| `to`          | yes | Chat title or chat id |
| `message`     | yes | Message text, 1 to 8000 characters |
| `in_reply_to` | no  | Id of the message being answered |

A title matches exactly after trimming, ignoring case. On success the result has `message_id`, `to_chat_id`, `to_title` and a note that a reply will arrive in the sender's chat.

| Situation | Result |
| --------- | ------ |
| No chat matches | Error, nothing sent |
| The only match is an archived chat | Error saying that chat is archived and must be unarchived first (`chat_unarchive`), nothing sent |
| Two or more chats match the title | Error listing every match (id, title, last active), nothing sent. Retry with the id |
| `to` is the caller's own chat | Error, nothing sent |
| Empty or over-long message | Error, nothing sent |
| Loop guard (below) | Error, nothing sent |

### `chat_hold`

| Argument | Required | Meaning |
| -------- | -------- | ------- |
| `message_id` | yes | Id of a message another chat sent to this one that is still waiting for its reply |
| `note`       | no  | Short note for the sender, up to 500 characters |

Use it when the reply comes after the current turn ends, for example once background work finishes. It works only for a message that is waiting for a reply from the calling chat; anything else (an unknown id, a message already answered, a message sent to another chat, the caller's own message) is refused and nothing changes.

- The turn-end automatic acknowledgement is skipped for a held message.
- The sender gets one note in its transcript, without being woken: `📨 "T" is working on your message R and will reply later. Note: <note> No reply needed.` (the `Note:` part only when a note was given).
- The real reply is an ordinary `chat_send` with `in_reply_to`. It clears the hold and wakes the sender.
- If no reply is sent within 24 hours, the sender gets an automatic acknowledgement then, without being woken: `📨 "T" did not reply to your message R within 24 hours (automatic acknowledgement). No reply needed.` Deadlines are checked when the relay starts, every 10 minutes, and at the end of any chat's turn.
- Holding again resets the 24 hours, replaces the note and sends the sender a fresh note.
- Holds are saved with the rest of the relay state and survive a relaunch.

The result has `message_id`, `from_chat_id` (where to send the reply), `deadline` (ISO 8601) and a note.

## Archive and unarchive

| Tool | Argument | Matches among |
| ---- | -------- | ------------- |
| `chat_archive`   | `to`: chat title or chat id | Active (not archived) chats, the calling chat included |
| `chat_unarchive` | `to`: chat title or chat id | Archived chats only |

Titles resolve the same way as for `chat_send`: exact after trimming, ignoring case. A chat may archive itself, for example when its work is done.

- Both call `ChatSessionsManager.setArchived(id:archived:)`, the same flag the sidebar's Archive sets. It does not change the chat's last activity and it updates open windows. Nothing is ever deleted, and there is no delete tool.
- The result has `ok`, `chat_id`, `title`, `archived` (the state now) and `changed`. A chat already in the requested state returns `ok` with `changed: false`.
- A title that matches two or more chats changes nothing; the error lists every match (id, title, last active). Retry with the id.
- An archived chat can't be messaged: `chat_send` does not find it and says it must be unarchived first.

## Starting a new chat

`chat_create` starts a new chat with an agent.

| Argument | Required | Meaning |
| -------- | -------- | ------- |
| `agent`   | no | Agent name or id. Default: the calling chat's own agent (the Default agent when unknown) |
| `title`   | no | Title, up to 200 characters. Kept: the automatic title only replaces the default "New Chat" |
| `message` | no | First message, 1 to 8000 characters |
| `open`    | no | `true` opens the chat in a new window. Default `false`: created in the background |

- Agent names match exactly after trimming, ignoring case. A name shared by several agents creates nothing and lists them (id, name); retry with the id. Hidden built-in agents and the Architect can't be named. Native and harness agents both work.
- The chat is created through `ChatSessionsManager.createNew`, the existing headless creator: an empty chat row (source `.chat`, not archived) saved to the chat store and added to the sidebar list, so `chat_list` and `chat_send` reach it. With `open: true`, `ChatWindowManager.openSessionInNewWindow` then shows it.
- Without `message` the chat is empty and idle. With one, the message goes through the relay exactly as a `chat_send` from the calling chat: it is labelled with the sender, wakes the new chat (run headless when it is not open), requires a reply, and the loop guard, automatic acknowledgement and `chat_hold` all apply. The reply comes back to the calling chat. A message that is empty or too long is refused before anything is created; one the relay refuses after creation is reported in `message_error`, and the chat stays.
- The result has `ok`, `chat_id`, `title`, `agent_id`, `agent_name`, `opened`, and `message_id` when a message was delivered.
- A chat may start at most 10 chats an hour (`ChatRelayEngine.maxChatsCreatedPerHour`); more are refused with a clear error.
- Each created chat is recorded with the chat that created it (`createdChats` in `chat-relay.json`), which `chat_list` shows as `created_by`. Nothing is ever deleted; archive with `chat_archive`.

## Loop guard

At most 3 automatic exchanges (new messages in either direction) are allowed between the same two chats without a person typing in either of them. After that a new message between the pair is refused with a clear error until someone types in one of the chats.

Replies are exempt. A `chat_send` whose `in_reply_to` names a message the target sent to the caller, and that is still waiting for the caller's reply, is never refused by the guard and does not count. A reply never asks for another reply, so answering what is owed cannot start a loop. A `chat_send` whose `in_reply_to` names anything else (an unknown id, a message already answered, a message between other chats) counts like a new message and can be refused; if allowed it is still delivered as a reply.

## Setting

**Chat relay: let every agent message other chats** is stored as `allAgentsEnabled` in `chat-relay-settings.json` in the Osaurus config directory (`ChatRelayConfigurationStore`). It defaults to off. There is no Settings screen toggle yet; edit the file (`{"allAgentsEnabled": true}`) and relaunch.

| Setting | Availability | Approval |
| ------- | ------------ | -------- |
| Off (default) | Opt-in built-in tools. An agent has them only when it loads them with `capabilities` or has them picked in manual tool mode | Each call asks for approval (`.ask`), unless the per-tool policy says otherwise |
| On | Every agent has all the chat tools, native and harness, including the Orchestrator | No approval prompt (`.auto`) |

Harness agents reach the tools through the `osaurus mcp` bridge. With the setting on, `HarnessToolSurface.names` lists them for every agent and `HarnessGrantStore.agentPolicyAllows` accepts them without a per-agent pick.

## Security

- Every chat tool is in `ToolRegistry.externallyDeniedToolNames`. The HTTP API, the `/agents/{id}/run` loop, agent channels and external MCP callers cannot list or call them.
- One exception: a call that carries a live harness token bound to a chat. The bridge verifies the token and binds that chat as `ChatExecutionContext.harnessChatId` (`HTTPHandler.executeBridgeCall`); `/mcp/tools` and `/mcp/call` let the chat tools through only for such a call.
- The sender is never an argument. `chat_send` and `chat_hold` take the calling chat's id and title from the execution context: `harnessChatId` for a harness call, the current session id for a native chat turn. A call with no chat context, or an external call with no verified harness chat, is refused. Extra arguments such as `from` are not in the schema and are ignored.
- Messages are limited to 8000 characters, and pending replies expire after 7 days (a held message is settled by its 24-hour deadline instead).

## Code

| Piece | Location |
| ----- | -------- |
| Tools | `Tools/ChatListTool.swift`, `Tools/ChatSendTool.swift`, `Tools/ChatHoldTool.swift`, `Tools/ChatArchiveTool.swift`, `Tools/ChatUnarchiveTool.swift`, `Tools/ChatCreateTool.swift` |
| Tool backend and sender lookup | `Services/ChatRelay/ChatRelayToolBackend.swift` |
| Address resolution | `Services/ChatRelay/ChatAddressResolver.swift` |
| Delivery, replies, holds, acknowledgements, loop guard | `Services/ChatRelay/ChatRelayService.swift`, `ChatRelayEngine.swift` |
| Message type and rendering | `Models/ChatRelay/ChatRelayMessage.swift`, `Services/ChatRelay/ChatRelayFormatter.swift` |
| Setting | `Models/ChatRelay/ChatRelayConfiguration.swift` |
| Tests | `Tests/ChatRelay/` |
