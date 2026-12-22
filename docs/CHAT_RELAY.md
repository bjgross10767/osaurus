# Chat relay

One chat can message another by name. Two built-in tools do it: `chat_list` finds the chats, `chat_send` delivers a message. They work from native Osaurus chats and from harness chats (Claude Code and other [Agent Runtimes](HARNESS_RUNTIMES.md)).

## What happens to a message

1. The sender calls `chat_send`. The message becomes a new user turn in the target chat and wakes it. A chat that is busy gets the message when it is free. A closed chat is resumed in the background. Delivery reuses the host-continuation path that returns a finished background process to its chat (`Subagent/HostContinuationInbox.swift`), so it survives a relaunch.
2. The text the receiver sees names the sender and tells it to answer with `chat_send` (`to` = the sender's chat id, `in_reply_to` = the message id).
3. A reply is always expected for a new message. If the receiver's turn ends without one, the service sends an automatic acknowledgement back. A bare acknowledgement is written into the sender's transcript without waking it. A reply with content wakes the sender.
4. A message sent with `in_reply_to` is a reply and never asks for another reply.

## Tools

### `chat_list`

| Argument | Required | Meaning |
| -------- | -------- | ------- |
| `query`  | no | Case-insensitive substring filter on the chat title |
| `limit`  | no | Most chats to return. Default 25, maximum 100 |

Returns chats sorted by last activity, newest first. Each entry has `id` (lowercase UUID), `title`, `last_active` (ISO 8601), `is_open` (open in a window or held by a live session) and `is_harness_agent`. The caller's own chat is left out. The result also carries `total_matching` and `truncated`.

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
| Two or more chats match the title | Error listing every match (id, title, last active), nothing sent. Retry with the id |
| `to` is the caller's own chat | Error, nothing sent |
| Empty or over-long message | Error, nothing sent |
| Loop guard (below) | Error, nothing sent |

## Loop guard

At most 3 automatic exchanges (waking messages in either direction) are allowed between the same two chats without a person typing in either of them. After that `chat_send` between the pair is refused with a clear error until someone types in one of the chats.

## Setting

**Chat relay: let every agent message other chats** is stored as `allAgentsEnabled` in `chat-relay-settings.json` in the Osaurus config directory (`ChatRelayConfigurationStore`). It defaults to off. There is no Settings screen toggle yet; edit the file (`{"allAgentsEnabled": true}`) and relaunch.

| Setting | Availability | Approval |
| ------- | ------------ | -------- |
| Off (default) | Opt-in built-in tools. An agent has them only when it loads them with `capabilities` or has them picked in manual tool mode | Each call asks for approval (`.ask`), unless the per-tool policy says otherwise |
| On | Every agent has both tools, native and harness, including the Orchestrator | No approval prompt (`.auto`) |

Harness agents reach the tools through the `osaurus mcp` bridge. With the setting on, `HarnessToolSurface.names` lists them for every agent and `HarnessGrantStore.agentPolicyAllows` accepts them without a per-agent pick.

## Security

- Both tools are in `ToolRegistry.externallyDeniedToolNames`. The HTTP API, the `/agents/{id}/run` loop, agent channels and external MCP callers cannot list or call them.
- One exception: a call that carries a live harness token bound to a chat. The bridge verifies the token and binds that chat as `ChatExecutionContext.harnessChatId` (`HTTPHandler.executeBridgeCall`); `/mcp/tools` and `/mcp/call` let the two chat tools through only for such a call.
- The sender is never an argument. `chat_send` takes the sender's chat id and title from the execution context: `harnessChatId` for a harness call, the current session id for a native chat turn. A call with no chat context, or an external call with no verified harness chat, is refused. Extra arguments such as `from` are not in the schema and are ignored.
- Messages are limited to 8000 characters, and pending replies expire after 7 days.

## Code

| Piece | Location |
| ----- | -------- |
| Tools | `Tools/ChatListTool.swift`, `Tools/ChatSendTool.swift` |
| Tool backend and sender lookup | `Services/ChatRelay/ChatRelayToolBackend.swift` |
| Address resolution | `Services/ChatRelay/ChatAddressResolver.swift` |
| Delivery, replies, acknowledgements, loop guard | `Services/ChatRelay/ChatRelayService.swift`, `ChatRelayEngine.swift` |
| Message type and rendering | `Models/ChatRelay/ChatRelayMessage.swift`, `Services/ChatRelay/ChatRelayFormatter.swift` |
| Setting | `Models/ChatRelay/ChatRelayConfiguration.swift` |
| Tests | `Tests/ChatRelay/` |
