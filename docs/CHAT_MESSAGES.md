# Messages from the owner's phone

The owner's phone hands every message for a chat to this Mac at once, busy or not. The Mac saves it, answers `202`, and
sends it when the chat is free. The phone follows along on an event stream and can stop a reply.

**Not released.** `ChatMessagesAPI.phoneMessageQueueIsReleased` is the only switch. While it is `false` the routes
answer `404` as unknown ones do, `features` doesn't list `chat_messages`, chat rows have no `replying` or `reply_id`, and
no saved message is read or sent. Release: set it to `true` and turn the test `notReleased` (`ChatMessagesRouteTests`)
around.

| Route | Does |
| --- | --- |
| `POST /chats/{id}/messages` | Queues a message; `interrupt` also stops the running reply ("Send now") |
| `GET /chats/{id}/messages` | Queued, running and recently finished messages |
| `DELETE /chats/{id}/messages/{client_message_id}` | Takes back a queued one |
| `GET /chats/{id}/events` | Live events (SSE) |
| `POST /chats/{id}/stop` | Stops the running reply, however it began; the queue goes on |

Fields, codes and events are in the in-app guide, `Resources/Guide/guide-server-api.md` (Live chat). Callers pass the
gate of the other per-chat routes (`callerMayReadChatContent`, see [OpenAI_API_GUIDE.md](OpenAI_API_GUIDE.md)). A Mac
that serves these routes lists `chat_messages` in `features`. `GET /chats` leaves `replying` and `reply_id` out for the
CLI and in-app tokens: a shell of an agent has the first, and could follow what every chat does. An event stream ends
when its key is revoked or expires, and none begins while the chat's queue can't be read.

## Pieces

| File | Role |
| --- | --- |
| `Networking/ChatMessagesAPI.swift` | Bodies, refusals, answers |
| `Services/ChatMessages/ChatMessageArrivals.swift` | Numbers requests as they arrive, on the event loop, so a slow one (a large PDF) is not overtaken |
| `Services/ChatMessages/ChatMessageQueue.swift` | Accepts, sends, confirms, forgets |
| `Models/Chat/ChatMessageBatch.swift` | Which waiting messages share a turn |
| `Services/ChatMessages/ChatMessageStore.swift` | The files |
| `Services/ChatMessages/ChatMessageSeal.swift` | Proves a file was written by this app |
| `Services/ChatMessages/ChatMessageKey.swift` | Which access key a message came with, and whether it still counts |
| `Services/ChatMessages/ChatTranscriptFlush.swift` | Puts the stored transcript on the drive |
| `Views/Chat/PhoneMessageChips.swift` | Waiting and failed messages over the Mac's composer, each with Remove |
| `Services/ChatMessages/ChatReplies.swift` | Is a chat replying, which reply, stop it |
| `Services/ChatMessages/ChatEventWatcher.swift`, `ChatEventHub.swift`, `Networking/ChatEventConnection.swift` | The event stream |

Delivery itself is `HostTurnDelivery`, shared with the chat relay ([CHAT_RELAY.md](CHAT_RELAY.md)), and attachments are
read by `RequestAttachments`, shared with runs and dispatches.

## Sending

- **One turn for all that wait**, texts joined by a blank line, attachments together. Split where the model or reasoning
  differ, around a text that begins with `/`, and at the limits of a single message (200,000 bytes of text, 8
  attachments, 4 pictures, 7 MB).
- **An ordinary user turn.** No header, not `hostContinuation`, not paced. A turn that answers the phone doesn't count as
  attended at the Mac, so a Claude Code turn started from the phone gets no Computer Use. Neither does a message left
  waiting in the composer that goes out because one from the phone came (`QueuedSend.isUnattended`).
- **Order.** The messages waiting in the Mac's composer (`ChatSession.queuedSends`), then the owner's messages, then relay messages and finished
  processes: `HostTurnDelivery` refuses host text while a phone message waits.
- **Closed chat.** Run in the background like a dispatch that names the chat.

| The chat | What happens |
| --- | --- |
| Asks for an approval, or a Claude Code question is open | Messages wait. Stop or an interrupt cancels the question with its reply |
| Ended its turn with a question of its own (native `clarify`) | The waiting messages are the answer |
| Is compacting or loading its transcript | Messages wait and go by themselves |
| Has a local model that answers another chat | Messages wait. For a closed chat its stored model decides, so no background run is started only to be refused |
| Is archived | Works; it stays archived |
| Is deleted on this Mac | Its messages and files are erased, its streams end |
| Can't be found (deleted elsewhere, a store that came up empty) | Nothing is erased. Once an open store and its chat list both say so, its messages fail (`chat_not_found`) and keep their text |
| Is answered by another Mac | Refused (`session_hosted_elsewhere`); messages already waiting fail |

A failed or stopped reply fails its messages and the next ones go.

One waiting list per sender, one way in. Messages typed at the Mac wait in `ChatSession.queuedSends`
(`ChatDraftStore`), relay messages in `ChatRelayEngine`, the phone's here. All but the first go in through
`HostTurnDelivery`, which offers a chat one turn at a time and says what came of it (`HostTurnOutcome`).

Messages typed at the Mac go in together too, never joined with the phone's or a relay message. `QueuedSend.nextBatch`
ends a turn where the phone's rules do, and also where generation settings, inference source or task intent differ, at a
message with a picked skill, and between messages that go unattended and ones that don't. A turn counts as typed only
when every message in it was. A message with a file the model can't take goes
alone, and so does each one for a model that makes pictures or video. After a relaunch, or
when a closed chat is opened again, they are back as separate queued messages and wait until the person sends.

In a chat another Mac answers, only the turn the person sends goes. What couldn't join it stays queued until they send
again or choose **Send Now**: that Mac's "done" and the end of its reply can arrive in either order, so this Mac can't
tell when the next turn is safe to send.

## When Claude Code doesn't take it

A turn written to a Claude Code process counts only once the process says it has it (`HarnessEvent.messageTaken`, see
[HARNESS_RUNTIMES.md](HARNESS_RUNTIMES.md)). Until then it shows in the chat but isn't stored, and its messages are
still `queued` on disk.

- **Lost try.** The process could not start, quit or ignored the text: the turn leaves the chat, the reply ends with
  `reason: not_taken`, and the messages are offered again with the same turn id, after a rest of 20 seconds that doubles
  each time. A new message from the owner ends the rest, also one that came during the try. A run a closed chat refuses
  without a reason to wait is a lost try too.
- **Four lost tries** (`ChatMessageQueue.maxAttempts`, the relay's number; the count is saved): `failed`,
  `not_delivered`. It never goes again by itself.
- **Stopped by the owner:** `failed`, `stopped`, whether the process had it or not. The turn stays in the chat.
- **Osaurus quits:** messages that no chat has taken stay in line for the next launch, also when their run still waited
  for a slot. One the process was given and hasn't confirmed keeps its mark (below).

Waiting for a busy chat is not a try and has no limit.

**The app ends during a try.** The record is marked (`handedOver`) and saved before the chat is offered the message, and
the mark goes when the try is over. At launch the transcript is asked first. A mark still there and no turn means:

- **Claude Code or Pi chat** (then or now): `failed`, `interrupted`, with its text. The process finishes what it has
  without Osaurus, and nothing on disk says for certain whether it had this: Claude Code's session file keeps some
  messages in another form, and has lines that look like messages and aren't. So it is neither called done nor sent
  again. The owner decides.
- **Native chat:** a lost try, as nothing runs without the app. One that takes the app down with it stops after four.

## The key it came with

A record holds the id of its access key (`ChatMessageKey`: nonce, issuer, counter, expiry; never the key). It is checked
when the request comes, when the message's turn comes, and as the turn enters the chat (`ChatSession.takeOwnerTurn`), since
a closed chat's run can wait long for its slot. Revoked, deleted or expired: the message fails with its text. While the
Mac's list of keys can't be read, it waits.

It is checked twice more after that (`ChatSession.checkPhoneKey`), as loading and preparing take time: when the run begins,
and right before `HarnessSession.send` or the first call of the model. The reply then ends as `key_revoked` or
`key_expired`. In a Claude Code or Pi chat the message leaves the chat again and keeps its text in the queue. In a native
chat it stays where it is (its `turn_id` is set), marked so that no model reads it, now or in a later turn; others sent
together with it end the same way. Once the model or the process has the message, revoking the key no longer stops the
reply. Stop does.

A key with a good signature that is not on this Mac's own list (made on another Mac with the same Osaurus ID) is refused
with `403`, `key_not_accepted`.

## Never lost, never twice

- The answer is sent after the file is written, flushed to the disk (`F_FULLFSYNC`) and renamed into place.
- A message's id is derived from the chat and the phone's id for it (`ChatMessageRecord.messageId`). The user turn of a
  batch has the id of its first message, and `ChatTurnData.phoneMessageIds` names them all. It is set before the turn is
  saved for the first time, so the stored transcript alone says which messages were sent.
- The text and files of a message are kept until its turn is found in the stored transcript and that is on the drive. The
  sync core's database runs in SQLite's WAL mode, where a commit can be read back and still be lost with the power, so
  `ChatTranscriptFlush` flushes its log (and new attachments) with `F_FULLFSYNC` first. After a relaunch every
  unfinished message is compared with the transcript first. Its turn is there: it is not sent again, and ends `done` when
  the reply was saved whole, else `failed` (`interrupted`). It is not there: it waits again, unless a Claude Code or Pi
  process may have it (above) or its reply had been running for 2 seconds or more without being found, when tools may
  have run; then it is `interrupted` too, and keeps its text.
- **A failed message the chat doesn't have keeps its text and files** (`ChatMessageRecord.isUndelivered`, `turn_id`
  `null`), without a time limit, and counts toward the 50. The owner sends it again with the same id, which replaces the
  record and starts its tries over, or takes it back.
- A message's files are removed after the save that drops its text.
- A message whose attachments can't be read three times fails (`attachment_unreadable`) and the next ones go.
- DELETE answers after its save. When that fails the message is back in line and the answer is `storage_failed`.
- Finished ids are kept for 7 days, at most 2,000 per chat. A later resend is recognized by the transcript as long as its
  turn is there.

## Files

`chat-history/messages/` (0700): `<chat>.json` with the records, and `<message>.files` with the attachments of a message
until its turn is stored, both 0600. At most 50 messages wait per chat and 256 MB of attachments in all; beyond that the
request gets `429`. Text, files and names never reach a log: the activity log has the route and status only.

**Sealed.** What these files hold is sent to an agent as the owner's own words, and an agent with a shell can write here.
Each file begins with a number and an HMAC over its name (the chat's or message's id), that number and its content, made
with a key only the app reads from its Keychain (`ChatMessageSeal`). The newest number of each chat is kept in the
Keychain too, so an old genuine copy is refused.

This keeps out a program that only writes files, such as an agent's tool. It is no protection from another program that runs as
the same user: one that can change the app's Keychain items may plant a key of its own, or remove the numbers so that old
copies pass.

**A file that can't be used stays where it is**: damaged, not this app's, an old copy, or its key is gone. It is never
taken for an empty queue: the chat's queue answers `storage_failed`, takes nothing in and sends nothing, and a notice in
that chat on the Mac says so. The Access Keys tab (Server → Network & Access) lists all such chats, also those not on this Mac any more.
In both places the person can set the file aside (moved to `set-aside/`, kept), after which the phone can send to the
chat again.

**Set aside is not deleted.** The phone would otherwise take the empty queue for a deletion and drop its own copies. So
`GET .../messages` and `state` have `set_aside_at`, and streams get `queue_set_aside`. The time is in the kept file's name
(`<milliseconds>-<chat>.json.aside`), so it survives a relaunch. A copy that was only next to the messages is
`<milliseconds>-copy-...` and doesn't count. Deleting the chat renames its files to `<milliseconds>-deleted-...`.
Finished messages are trimmed (7 days, 2,000) only once they had reached the chat.

**A lost key** concerns only the chats whose files it sealed. Reading never makes a key. The next save for another chat
makes a new one, which changes nothing for the old files: they can't be read without their own key, stay as they are, and
open again if their key is restored. Files sealed since then with the new key are then the ones that can't be read; they
are kept too. A new key is only ever added (`Keychain.addItem`), never put in place of one.

**A locked Keychain** says nothing about a file. It is tried again by itself. Until then no chat takes messages
from the phone, as there may be a key. The Access Keys tab says so, with or without saved files
(`ChatMessageQueue.isKeyBlocked`: looked up when the tab opens and when a save fails).

**Encrypted** when at-rest encryption is on, and converted with the rest of the storage
(`StorageDatabaseCatalog.policyAwareDirectories`). A plaintext file next to an encrypted one is set aside.

**Attachments nobody owns** (a crash between two writes) are removed at launch, once every chat's file can be read. Those
older than the last file set aside are kept: they may belong to it.

## Replies and stopping

`ChatReplies.current(in:)` looks at the open sessions, the background run, the phone's `/run` and replies written by
another device. Each reply made here has an id of its own (`ChatSession.replyId`, for a background run given before it
starts). `stop(in:replyId:)` compares and stops in one step on the main actor, so a late stop can't hit the next reply.
It uses the way each kind of reply is stopped already: `cancelTask`, `ChatSession.stop()`, or the run's own Stop. Partial
text stays. A Claude Code turn is interrupted; its background jobs go on unless Claude Code ignores the interrupt for 8
seconds and its process is ended.

A turn Claude Code starts by itself is a reply with an id of its own and no user turn (`turn_id` `null`).

## The event stream

`ChatEventWatcher` looks at a followed chat ten times a second while it replies (twice a second otherwise) and hands a
copy to `ChatEventHub`, which works out the difference, cleans and masks it, on a queue of its own. Nothing on the main
actor or in a reply waits for a client.

- The hub keeps the newest 1,000 events, at most 1 MB, per chat, and goes on for 2 minutes after the last stream closed,
  so a client that reconnects with `Last-Event-ID` gets what it missed. Otherwise it gets `resync` and the whole `state`.
- A connection has one write under way and at most 1 MB waiting. Over that it drops events and starts the client over; a
  write that takes 60 seconds closes it. A heartbeat follows 15 quiet seconds.
- 4 streams per chat, 16 in all.
- Tool arguments, output and diffs go through `ToolDetailMask` and are cut at 8 KB each; those of a Claude Code call come from `ChatToolTraces`. `state` has them for a reply's last 50 tools only. While a stored secret can't be read a tool goes out without arguments, output and `changes`, `truncated: true`; the secrets are asked for again every 5 seconds. Text is `SyncHostPaths.streamableReply`.
  Thinking is not sent.
