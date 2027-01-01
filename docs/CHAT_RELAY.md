# Chat relay

One chat can message another by name. Built-in tools do it: `chat_list` finds the chats, `chat_send` delivers a message, `chat_hold` lets a receiver promise a reply it will send later, `chat_archive` / `chat_unarchive` archive and restore chats, `chat_create` starts a new chat, and `chat_set_project` puts chats in [projects](PROJECTS.md). They work from native Osaurus chats and from harness chats (Claude Code and other [Agent Runtimes](HARNESS_RUNTIMES.md)).

## What happens to a message

1. The sender calls `chat_send`. A valid message is always accepted: it becomes a new user turn in the target chat and wakes it, now or, when it has to wait, later and in order (see [Queue](#queue)). A chat that is busy gets the message when it is free. A closed chat is resumed in the background. Delivery goes through `Subagent/HostTurnDelivery.swift`, the path that also returns a finished background process to its chat, and it survives a relaunch.
2. The text the receiver sees names the sender and tells it to answer with `chat_send` (`to` = the sender's chat id, `in_reply_to` = the message id), or to call `chat_hold` first when it will answer later.
3. A reply is expected for a new message unless the sender passed `reply_needed: false` (see [No reply needed](#no-reply-needed)). If the receiver's turn ends without one, and it did not hold the message, the service sends an automatic acknowledgement back. A bare acknowledgement is written into the sender's transcript without waking it. A reply with content wakes the sender.
4. A message sent with `in_reply_to` is a reply, and never asks for another reply, whenever the sending chat is the one that message was sent to and it goes back to the message's sender. That holds even when the message was already answered, acknowledged automatically, held, or past its hold deadline: a late real answer is a reply, so two chats can't ping-pong. Any other `chat_send` naming `in_reply_to` is delivered as a new message about that one (below).

### No reply needed

`chat_send` with `reply_needed: false` sends a message that asks for no answer, such as a status update or a finished result.

- The receiver's wake text ends with `No reply needed. If you want to answer anyway, use chat_send with to: "F" and in_reply_to: "M".` instead of the reply request.
- No automatic acknowledgement is sent at the receiver's turn end, so the sender is never woken or written to by one.
- The receiver may still reply. Its `chat_send` with `in_reply_to` is delivered as an ordinary reply (wakes the sender, exempt from [pacing](#pacing)) for as long as the relay remembers the message (7 days).
- The message itself is a new message: it wakes the receiver and counts for pacing.
- `chat_hold` on such a message is refused with a clear error and changes nothing: there is no acknowledgement to defer. The receiver can reply whenever it likes instead.

### Replies only from the receiver

The delivered text carries the reply instructions, so it can travel: a person can paste it into other chats, which then call `chat_send` with the same `in_reply_to`. Those sends are not replies. Each is delivered to its target as a new message with its own message id, labelled in the wake text as about the referenced message (`📨 Message from "T" (chat id F, message id M) about your message R (a new message, not the reply to it):`; "about message R" when the relay does not know the target sent R). It asks for a reply, is counted for pacing and gets the automatic acknowledgement like any new message. The referenced message is unchanged: it still waits for its real receiver, whose reply settles it as before. The `chat_send` result says so: `is_reply` is `false`, `regarding` holds the referenced id, and the note explains why it was not a reply.

The same applies to a send that goes to someone other than the message's sender and to an unknown id. The relay remembers who sent each new message to whom for 7 days (`routes` in `chat-relay.json`); after that an id counts as unknown. A second reply, or a late reply after the automatic acknowledgement, from the receiver back to the sender is still a reply.

## Queue

Messages between chats are never refused or dropped, and only one to a more trusted agent waits for someone to act ([Trust levels](#trust-levels)). Each chat gets the messages sent to it in the order they were sent, whoever sent them.

- Every accepted message joins its receiver's queue (`queued` in `chat-relay.json`) and is saved before it is offered to the chat.
- **One turn for all that wait.** When the chat is free, every message waiting for it goes in one turn, in send order. Each keeps its own header (sender, chat id, message id) and reply instructions, and replies, holds and automatic acknowledgements work for each one separately. A turn carries at most 20 messages or 24,000 characters (`ChatRelayEngine.maxBatchMessages`, `maxBatchCharacters`); the rest goes in the next turn.
- **Confirmed delivery.** The chat reports whether it took the turn (`ChatSession.takeHostTurn`). If it did not, nothing changes and the message is offered again. If it did, the message is marked `handedOver`, and it leaves the queue once its text is found in the chat's stored transcript. After a relaunch the queue is compared with the stored transcript before anything is sent: a message already there is not sent twice, and one whose turn was lost is sent again. Every message's text has its id, which makes this check exact.
- A message waits for one of these reasons (`queue_reason`):
  - `busy`: the chat is running a turn, its transcript is loading, it is compacting, it waits for an answer to a question or approval, another device or the phone is replying in it, a local model is busy in another window, or a message the person queued is ahead.
  - `paced`: see [Pacing](#pacing).
  - `starting`: the chat is closed and is being resumed to take the message.
  - `approval`: the sender is less trusted than the receiver's agent, and the owner has not answered the card yet. See [Trust levels](#trust-levels).
- The queue is offered again when a turn or background run ends, a transcript finishes loading, a question is answered or closed, a compaction or phone reply ends, a person types, a pacing delay ends, and at launch. Every 30 seconds (`ChatRelayService.queueRetryInterval`) is the backstop.
- **People go first.** A message the person queued, on the Mac or from their phone ([CHAT_MESSAGES.md](CHAT_MESSAGES.md)), is sent before any relay message and is never replaced by one. Several that wait go in together, as one turn. When a run was stopped or failed, the person's queued message stays theirs to edit for 2 minutes (`ChatSession.parkedQueuedSendGrace`); if relay messages still wait then, it is sent, and they follow. A relay turn does not touch the draft, the picked skill or the one-turn settings in the composer.
- An open question holds messages until it is answered. If the person closes its card without answering, messages go ahead.
- Queued messages do not expire: waiting for a busy chat has no limit and is never counted as a failure.
- **Delivered, or back to the sender.** A delivery fails when the chat began the turn and lost it (its harness could not start, quit, or refused the text). The message is offered again after a rest of 20 seconds that doubles each time. After 4 failed deliveries (`ChatRelayEngine.maxFailedAttempts`; the count is saved) it goes back to its sender, with its text, as a turn that wakes the sender: `📨 Your message M to "T" (chat id F) could not be delivered: ...`. When F's agent is less trusted than the sender's, the notice names the chat by its id only, as a hold does. A message whose receiver was deleted, or whose agent is no longer on this Mac, goes back at once. A returned message that its sender can't take either is written into the sender's transcript without a turn, and is never returned again. A turn the person stopped, or that came while the chat was busy, is not a failure.
- A chat with waiting messages shows a small tray badge with the count in the sidebar. Clicking it, or choosing **Deliver Waiting Messages** from the chat's menu, ends any pacing delay. It is a shortcut, not a requirement. The count is also `waiting_messages` on each `GET /chats` row. Beside it, a chat running subagents shows their number (`RunningSubagentStore`, information only; `running_subagents` on the row).
- A queued message is bookkept as accepted: it has its message id, a reply to it is recognized, and it is owed a reply. The automatic acknowledgement only follows once it is in the receiver's transcript.
- State saved by earlier versions loads: messages the old loop guard or wake limit had paused go out by themselves, and messages an earlier version had already passed to `HostContinuationInbox` are delivered from there first. A saved file that can't be read is copied to `unreadable-<time>-chat-relay.json` instead of being written over.

A message that reached the transcript counts as delivered even if the run answering it then fails or the app quits during it, the same as a message a person typed.

## Trust levels

Every agent has a trust level (`AgentTrustLevel`: Restricted, Standard, Full), set only on the agent's page and kept in `config/agent-trust.json` (`AgentTrustStore`). `AgentStartPolicy.mayStart(caller:target:)` is the one rule for every way an agent starts another.

- A message to an agent at the sender's level or below goes as described above. Its text is unchanged.
- A message to a more trusted agent stays in the queue with `approval` until the owner clicks **Allow** or **Deny** on this Mac. The card has no time limit, is asked again after a relaunch, and covers one message. It is taken back when a changed level makes it unneeded, and the message goes as any other. It does not hold up other messages for the same chat. A declined message goes back to its sender with its text.
- The sender's level is its agent's, or lower while a less trusted agent is behind its turn. That lower level stays with the chat until the person types in its composer on the Mac that runs it (not from the phone, a channel, the API or another Mac), so an agent in the middle can't pass a message on with its own level.
- The first reply to a question goes without a card, whoever sends it. From a less trusted agent it arrives in a turn of its own that limits the chat, also for the turns after it, until the person types there: Osaurus tools ask first, and Claude Code runs without its shell and its file changes and can't change Osaurus's configuration. A line above the composer says so. While the chat's harness still runs background subagents the reply waits (`busy`), because limiting the chat restarts the harness. A receiver that can't be limited so (another harness, a chat hosted on another Mac) needs the card for the reply too, and so does a reply from a chat that was itself only lowered by a less trusted agent: a limit never spreads past the chat that asked that agent. The chat that asked gets a note that the reply waits, and a turn if the owner declines it.
- Text from a less trusted agent is fenced with the message id, so it can't pose as another message or as Osaurus. A hold or an automatic acknowledgement from its chat reads as Osaurus's own words, so it names the chat by id, leaves out the note and the title, and a renewed hold is not told again.
- `chat_archive`, `chat_unarchive` and `chat_set_project` on a more trusted agent's chat are refused.

## Tools

### `chat_list`

| Argument | Required | Meaning |
| -------- | -------- | ------- |
| `query`  | no | Case-insensitive substring filter on the chat title |
| `limit`  | no | Most chats to return. Default 25, maximum 100 |
| `archived` | no | `exclude` (default) lists active chats, `only` archived chats, `include` both |
| `project`  | no | Only chats in this project (name or id; see [Projects](#projects)) |

Returns chats sorted by last activity, newest first. Each entry has `id` (lowercase UUID), `title`, `last_active` (ISO 8601), `is_open` (open in a window or held by a live session), `is_harness_agent`, `archived`, `created_by` (the chat that started it with `chat_create`) when set, `project` (the project's name) when the chat is in one, and `waiting_messages` when messages sent to it are queued. The caller's own chat is left out. The result also carries `total_matching` and `truncated`.

### `chat_send`

| Argument | Required | Meaning |
| -------- | -------- | ------- |
| `to`          | yes | Chat title or chat id |
| `message`     | yes | Message text, 1 to 8000 characters |
| `in_reply_to` | no  | Id of a message sent to this chat that is being answered (see [Replies only from the receiver](#replies-only-from-the-receiver)) |
| `reply_needed` | no | Default `true`. `false`: the receiver is told no reply is needed and no automatic acknowledgement is sent (see [No reply needed](#no-reply-needed)) |

A title matches exactly after trimming, ignoring case. On success the result has `message_id`, `to_chat_id`, `to_title`, `is_reply` (whether it was delivered as the reply to `in_reply_to`), `reply_needed` (whether the receiver was asked to reply), `regarding` (the referenced id, when `in_reply_to` was given but the send was not a reply), `status` and a note on what happens next.

- `status: "delivered"`: the receiving chat has it and has started a turn.
- `status: "queued"`: accepted and waiting in the receiver's queue (see [Queue](#queue)). `queue_position` is its place in line (1 is next) and `queue_reason` is `busy`, `paced`, `starting` or `approval`. The note says why in plain words, that it arrives by itself, and not to send it again. A message to a closed chat is `starting`.

| Situation | Result |
| --------- | ------ |
| No chat matches | Error, nothing sent |
| The only match is an archived chat | Error saying that chat is archived and must be unarchived first (`chat_unarchive`), nothing sent |
| Two or more chats match the title | Error listing every match (id, title, last active), nothing sent. Retry with the id |
| `to` is the caller's own chat | Error, nothing sent |
| Empty or over-long message | Error, nothing sent |
| The receiver is busy or closed, or the two chats are being paced | Accepted, `status: "queued"` |

### `chat_hold`

| Argument | Required | Meaning |
| -------- | -------- | ------- |
| `message_id` | yes | Id of a message another chat sent to this one that is still waiting for its reply |
| `note`       | no  | Short note for the sender, up to 500 characters |

Use it when the reply comes after the current turn ends, for example once background work finishes. It works only for a message that is waiting for a reply from the calling chat; anything else (an unknown id, a message already answered, a message sent to another chat, the caller's own message, a message sent with `reply_needed: false`) is refused and nothing changes.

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
| `project` | no | Project name or id to put the chat in (see [Projects](#projects)) |
| `create_project` | no | With `project`: create the project when no project has that name. Default `false` |
| `open`    | no | `true` opens the chat in a new window. Default `false`: created in the background |

- Agent names match exactly after trimming, ignoring case. A name shared by several agents creates nothing and lists them (id, name); retry with the id. Hidden built-in agents and the Architect can't be named. Native and harness agents both work.
- The chat is created through `ChatSessionsManager.createNew`, the existing headless creator: an empty chat row (source `.chat`, not archived) saved to the chat store and added to the sidebar list, so `chat_list` and `chat_send` reach it. With `open: true`, `ChatWindowManager.openSessionInNewWindow` then shows it.
- Without `message` the chat is empty and idle. With one, the message goes through the relay exactly as a `chat_send` from the calling chat: it is labelled with the sender, wakes the new chat (run headless when it is not open), requires a reply, and pacing, the queue, automatic acknowledgement and `chat_hold` all apply. The reply comes back to the calling chat. A message that is empty or too long is refused before anything is created; any other error after creation is reported in `message_error`, and the chat stays.
- The result has `ok`, `chat_id`, `title`, `agent_id`, `agent_name`, `opened`, `project_id` and `project_name` when a project was given, and `message_id` and `message_status` (`delivered` or `queued`) when a message was given.
- A chat may start at most 10 chats an hour (`ChatRelayEngine.maxChatsCreatedPerHour`); more are refused with a clear error, before anything (chat or project) is created.
- Each created chat is recorded with the chat that created it (`createdChats` in `chat-relay.json`), which `chat_list` shows as `created_by`. Nothing is ever deleted; archive with `chat_archive`.

## Projects

A [project](PROJECTS.md) groups chats that share instructions, knowledge and memory. Two tools put chats in projects; neither can edit or delete a project.

`chat_create` takes `project` (and `create_project`) as above. `chat_set_project` changes an existing chat:

| Argument | Required | Meaning |
| -------- | -------- | ------- |
| `to`             | yes | Chat title or chat id. Active (not archived) chats, the calling chat included |
| `project`        | no  | Project name or id to move the chat into. Omit it or pass `null` to take the chat out of its project |
| `create_project` | no  | Create the project when no project has that name. Default `false` |

- A project name matches exactly after trimming, ignoring case; an id works too. A name shared by several projects changes or creates nothing and lists them (id, name); retry with the id.
- An unknown name is refused (nothing is created or changed) unless `create_project` is `true`, which makes a project with that name through `ProjectManager.create(name:)`: no instructions, knowledge or folder; set those in Settings. An id is never created. An empty `project` string is refused rather than read as "remove".
- `chat_create` stamps the project on the new session (`ChatSessionsManager.createNew(projectId:)`) before it is shown or messaged, the same as the sidebar project group's New Chat. Every refusal (unknown or ambiguous agent, the hourly limit, unknown or ambiguous project) is checked before `create_project` makes anything, so a refused `chat_create` never leaves an empty project. If chat creation still fails after the project was made, that new project is removed again (`ProjectManager.delete(id:)`); an existing project is never touched.
- `chat_set_project` calls `ChatSessionsManager.setProject(id:projectId:)`, the sidebar's Move to Project: it persists the project and updates an open window so the next turn uses the new project's context. The result has `ok`, `chat_id`, `title`, `project_id` and `project_name` (both `null` when the chat has no project now) and `changed`; a chat already in that project returns `changed: false`.
- `chat_list` shows each chat's `project` and filters with `project`. An unknown or ambiguous project there is an error; nothing is created.

## Pacing

Every delivered message costs a turn, so two chats that keep messaging each other with no person involved are slowed down, never stopped. The first 3 exchanges (`ChatRelayEngine.freeExchanges`: turns started by new messages, in either direction) go at once. After that each new message between the two waits after the previous exchange:

| Exchanges so far | 3 | 4 | 5 | 6 | 7 or more |
| ---------------- | - | - | - | - | --------- |
| Wait | 15 s | 30 s | 60 s | 120 s | 180 s |

- The wait counts from the end of the turn the previous exchange started, so it is a real pause however long the turn took. A turn that carries several messages from one chat is one exchange.
- A person typing in either chat, or Deliver Waiting Messages, starts the count over.
- Only the pair is paced. A message from another chat goes at once and takes the paced messages ahead of it along in the same turn, so the order holds and nobody waits for a slow pair.
- Replies are exempt. A `chat_send` whose `in_reply_to` names a message the target sent to the caller (open, answered, acknowledged, held or expired, including one sent with `reply_needed: false`) is never paced and does not count. A reply never asks for another reply, so answering cannot start a loop. A `chat_send` whose `in_reply_to` names anything else counts like a new message; it is delivered as a new message about the referenced one, which needs its own reply.
- `HostContinuationInbox.maxChain` limits results of background processes only. Relay messages neither count toward it nor are held by it.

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
- Messages are limited to 8000 characters. Delivered messages still open for a reply are forgotten after 7 days (a held message is settled by its 24-hour deadline instead).

## Code

| Piece | Location |
| ----- | -------- |
| Tools | `Tools/ChatListTool.swift`, `Tools/ChatSendTool.swift`, `Tools/ChatHoldTool.swift`, `Tools/ChatArchiveTool.swift`, `Tools/ChatUnarchiveTool.swift`, `Tools/ChatCreateTool.swift`, `Tools/ChatSetProjectTool.swift` |
| Tool backend and sender lookup | `Services/ChatRelay/ChatRelayToolBackend.swift` |
| Address resolution | `Services/ChatRelay/ChatAddressResolver.swift`, `ChatRelayProjectResolver.swift` (projects) |
| Queue, pacing, replies, holds, acknowledgements | `Services/ChatRelay/ChatRelayService.swift`, `ChatRelayEngine.swift` |
| Putting a turn into an open or closed chat, and confirming it | `Subagent/HostTurnDelivery.swift`, `ChatSession.takeHostTurn` in `Views/Chat/ChatView.swift` |
| Relay state (queue included) | `Models/ChatRelay/ChatRelayState.swift` |
| Waiting-messages badge and Deliver Waiting Messages | `Views/Chat/ChatSessionSidebar.swift` (`SessionRow`) |
| Message type and rendering | `Models/ChatRelay/ChatRelayMessage.swift`, `Services/ChatRelay/ChatRelayFormatter.swift` |
| Setting | `Models/ChatRelay/ChatRelayConfiguration.swift` |
| Tests | `Tests/ChatRelay/` |
