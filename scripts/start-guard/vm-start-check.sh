#!/bin/bash
# Starts a new Osaurus build in the test VM with work left over from an earlier
# run, and the old build on the data the new one wrote. Run it before a release.
#
#   vm-start-check.sh <new.app> [old.app]
#
# One PASS or FAIL line per case; exit 0 only when every case passed. A case
# passes when the app is still the same process after 20 s, with no crash report.
set -uo pipefail

if [ "${1:-}" != --in-vm ]; then
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  [ $# -ge 1 ] && [ $# -le 2 ] || { sed -n '2,8p' "$0" >&2; exit 2; }
  dirs=()
  for name in new old; do
    [ $# -gt 0 ] || break
    app="$(cd "$1" 2>/dev/null && pwd)" && [ -x "$app/Contents/MacOS/osaurus" ] || { echo "not an Osaurus app: $1" >&2; exit 2; }
    dirs+=(--dir "$name:$app"); shift
  done
  exec devvm run --wait 7200 --timeout 1500 --repo "$here" "${dirs[@]}" -- /bin/bash vm-start-check.sh --in-vm
fi

A=/Applications/Osaurus.app
DATA=~/.osaurus
REPORTS=~/Library/Logs/DiagnosticReports
failed=0

pid() { pgrep -f "^$A/Contents/MacOS/osaurus" | head -1; }
reports() { find "$REPORTS" -maxdepth 1 -iname 'osaurus*.ips' 2>/dev/null; }
quit() {
  osascript -e 'with timeout of 10 seconds' -e 'tell application "Osaurus" to quit' -e 'end timeout' >/dev/null 2>&1
  for _ in 1 2 3 4 5 6 7 8 9 10; do [ -n "$(pid)" ] || break; sleep 1; done
  pkill -f "^$A/Contents/" ; sleep 1
}
use() { quit; rm -rf "$A"; /usr/bin/ditto "$HOME/dirs/$1" "$A"; }

leave() { # leave [hold] [inbox] [queue]: what an earlier run would have left
  /usr/bin/python3 - "$@" <<'P'
import json, os, sys, time, uuid
now = time.time() - 978307200  # Swift counts dates from 2001
new = lambda: str(uuid.uuid4()).upper()
folder = os.path.expanduser("~/.osaurus/chat-history")
os.makedirs(folder, exist_ok=True)
def message(**more):
    return dict(id=new(), fromChatId=new(), toChatId=new(), fromTitle="A", body="x", isAutoAck=False, replyNeeded=True,
                createdAt=now - 600, **more)
relay = dict(queued=[], unrecordedNotes=[], lastExchanges={}, createdChats=[], exchangeCounts={}, pendingReplies=[], routes=[])
if "hold" in sys.argv:
    relay["pendingReplies"] = [message(hold=dict(heldAt=now - 500, deadline=now - 60, note="n"))]
if "queue" in sys.argv:
    relay["queued"] = [dict(message=m, text="x " + m["id"].lower(), queuedAt=now - 600, handedOver=False, failedAttempts=0)
                       for m in (message(), message())]
if "hold" in sys.argv or "queue" in sys.argv:
    json.dump(relay, open(folder + "/chat-relay.json", "w"))
if "inbox" in sys.argv:
    entry = dict(id=new(), sessionId=new(), text="A result", createdMs=int((time.time() - 600) * 1000), chain=1)
    json.dump(dict(entries=[entry], chains={}), open(folder + "/host-continuations.json", "w"))
P
}
left() { # what still waits, to show that the app read it
  /usr/bin/python3 - <<'P'
import json, os
def read(name):
    try:
        return json.load(open(os.path.expanduser("~/.osaurus/chat-history/" + name)))
    except (OSError, ValueError):
        return {}
relay = read("chat-relay.json")
print("%d holds, %d results, %d queued" % (sum("hold" in m for m in relay.get("pendingReplies", [])),
      len(read("host-continuations.json").get("entries", [])), len(relay.get("queued", []))))
P
}

try() { # try <case>: start, 20 s, judge, quit
  local before after="" why="" start
  start="$(left)"
  mkdir -p "$REPORTS"; reports | while IFS= read -r f; do rm -f "$f"; done
  open -g "$A" || why="open failed"
  for _ in 1 2 3 4 5; do before="$(pid)"; [ -n "$before" ] && break; sleep 1; done
  sleep 20
  after="$(pid)"
  if [ -z "$before" ] || [ "$before" != "$after" ]; then
    why="${why:-the app ended}"
    for _ in $(seq 45); do [ -n "$(reports)" ] && break; sleep 1; done  # macOS writes the report late
  fi
  if [ -n "$(reports)" ]; then
    why="${why:-the app is up}, crash report: $(reports | head -1 | xargs basename)"
    why="$why, in $(reports | head -1 | tr '\n' '\0' | xargs -0 grep -ohE '"symbol":"[^"]*(Chat|Host|Sync)[^"]*"' | head -3 | cut -d'"' -f4 | tr '\n' ' ')"
    [ -z "${DEVVM_OUT:-}" ] || reports | while IFS= read -r f; do cp "$f" "$DEVVM_OUT/"; done
  fi
  quit
  if [ -z "$why" ]; then echo "PASS $1 (waiting before: $start; after: $(left))"
  else echo "FAIL $1: $why"; failed=1; return 1; fi
}

use new
rm -rf "$DATA"
try "new app, clean start"
rm -rf ~/base; /usr/bin/ditto "$DATA" ~/base
for case in hold inbox queue "hold inbox queue"; do
  rm -rf "$DATA"; /usr/bin/ditto ~/base "$DATA"
  # shellcheck disable=SC2086 # one word per leftover
  leave $case
  case "$case" in
    hold) label="expired hold" ;; inbox) label="waiting result" ;; queue) label="queued messages" ;; *) label="all together" ;;
  esac
  if try "new app, $label"; then rm -rf ~/last; /usr/bin/ditto "$DATA" ~/last; fi
done
if [ -d "$HOME/dirs/old" ]; then
  use old
  # The data of the last case the new app got through.
  rm -rf "$DATA"
  if [ -d ~/last ]; then /usr/bin/ditto ~/last "$DATA"; else /usr/bin/ditto ~/base "$DATA"; fi
  try "old app on the new app's data"
fi
exit $failed
