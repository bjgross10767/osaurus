# Messages from the owner's phone

The owner's phone hands every message for a chat to this Mac at once, busy or not. The Mac saves it, answers `202`, and
sends it when the chat is free. The phone follows along on an event stream and can stop a reply.

| Route | Does |
| --- | --- |
| `POST /chats/{id}/messages` | Queues a message; `interrupt` also stops the running reply ("Send now") |
| `GET /chats/{id}/messages` | Queued, running and recently finished messages |
| `DELETE /chats/{id}/messages/{client_message_id}` | Takes back a queued one |
| `GET /chats/{id}/events` | Live events (SSE) |
| `POST /chats/{id}/stop` | Stops the running reply, however it began; the queue goes on |

Fields, codes and events are in the in-app guide, `Resources/Guide/guide-server-api.md` (Live chat). Callers pass the
gate of the other per-chat routes (`callerMayReadChatContent`, see [OpenAI_API_GUIDE.md](OpenAI_API_GUIDE.md)). A Mac
that has these routes lists `chat_messages` in `features`.

## Pieces

| File | Role |
| --- | --- |
| `Networking/ChatMessagesAPI.swift` | Bodies, refusals, answers |
| `Services/ChatMessages/ChatMessageArrivals.swift` | Numbers requests as they arrive, on the event loop, so a slow one (a large PDF) is not overtaken |
| `Services/ChatMessages/ChatMessageQueue.swift` | Accepts, sends, confirms, forgets |
| `Models/Chat/ChatMessageBatch.swift` | Which waiting messages share a turn |
| `Services/ChatMessages/ChatMessageStore.swift` | The files |
| `Services/ChatMessages/ChatReplies.swift` | Is a chat replying, which reply, stop it |
| `Services/ChatMessages/ChatEventWatcher.swift`, `ChatEventHub.swift`, `Networking/ChatEventConnection.swift` | The event stream |

Delivery itself is `HostTurnDelivery`, shared with the chat relay ([CHAT_RELAY.md](CHAT_RELAY.md)), and attachments are
read by `RequestAttachments`, shared with runs and dispatches.

## Sending

- **One turn for all that wait**, texts joined by a blank line, attachments together. Split where the model or reasoning
  differ, around a text that begins with `/`, and at the limits of a single message (200,000 bytes of text, 8
  attachments, 4 pictures, 7 MB).
- **An ordinary user turn.** No header, not `hostContinuation`, not paced. A turn that answers the phone doesn't count as
  attended at the Mac, so a Claude Code turn started from the phone gets no Computer Use.
- **Order.** The message in the Mac's composer slot, then the owner's messages, then relay messages and finished
  processes: `HostTurnDelivery` refuses host text while a phone message waits.
- **Closed chat.** Run in the background like a dispatch that names the chat.

| The chat | What happens |
| --- | --- |
| Asks for an approval, or a Claude Code question is open | Messages wait. Stop or an interrupt cancels the question with its reply |
| Ended its turn with a question of its own (native `clarify`) | The waiting messages are the answer |
| Is compacting or loading its transcript | Messages wait and go by themselves |
| Has a local model that answers another chat | Messages wait |
| Is archived | Works; it stays archived |
| Is deleted | Its messages and files are erased, its streams end |
| Is answered by another Mac | Refused (`session_hosted_elsewhere`); messages already waiting fail |

A failed or stopped reply fails its messages and the next ones go.

## Never lost, never twice

- The answer is sent after the file is written, flushed to the disk (`F_FULLFSYNC`) and renamed into place.
- A message's id is derived from the chat and the phone's id for it (`ChatMessageRecord.messageId`). The user turn of a
  batch has the id of its first message, and `ChatTurnData.phoneMessageIds` names them all. It is set before the turn is
  saved for the first time, so the stored transcript alone says which messages were sent.
- The text and files of a message are kept until its turn is found in the stored transcript. After a relaunch every
  unfinished message is compared with the transcript first. Its turn is there: it is not sent again, and ends `done` when
  the reply was saved whole, else `failed` (`interrupted`). It is not there: it waits again, unless its reply had been
  running for 2 seconds or more without being found, when tools may have run; then it is `interrupted` too.
- Finished ids are kept for 7 days, at most 2,000 per chat. A later resend is recognized by the transcript as long as its
  turn is there.

## Files

`chat-history/messages/` (0700): `<chat>.json` with the records, and `<message>.files` with the attachments of a message
until its turn is stored, both 0600 and encrypted when at-rest encryption is on. At most 50 messages wait per chat and
256 MB of attachments in all; beyond that the request gets `429`. Text, files and names never reach a log: the activity
log has the route and status only.

## Replies and stopping

`ChatReplies.current(in:)` looks at the open sessions, the background run, the phone's `/run` and replies written by
another device. Each reply made here has an id of its own (`ChatSession.replyId`, for a background run given before it
starts). `stop(in:replyId:)` compares and stops in one step on the main actor, so a late stop can't hit the next reply.
It uses the way each kind of reply is stopped already: `cancelTask`, `ChatSession.stop()`, or the run's own Stop. Partial
text stays. A Claude Code turn is interrupted; its background jobs go on unless Claude Code ignores the interrupt for 8
seconds and its process is ended.

## The event stream

`ChatEventWatcher` looks at a followed chat ten times a second while it replies (twice a second otherwise) and hands a
copy to `ChatEventHub`, which works out the difference, cleans and masks it, on a queue of its own. Nothing on the main
actor or in a reply waits for a client.

- The hub keeps the newest 1,000 events, at most 1 MB, per chat, and goes on for 2 minutes after the last stream closed,
  so a client that reconnects with `Last-Event-ID` gets what it missed. Otherwise it gets `resync` and the whole `state`.
- A connection has one write under way and at most 1 MB waiting. Over that it drops events and starts the client over; a
  write that takes 60 seconds closes it. A heartbeat follows 15 quiet seconds.
- 4 streams per chat, 16 in all.
- Tool arguments and output go through `SecretScrubber` and are cut at 8 KB. Text is `SyncHostPaths.streamableReply`.
  Thinking is not sent.
