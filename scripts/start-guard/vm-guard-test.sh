#!/bin/bash
# The start guard end to end in the test VM, with two real builds that both crash
# on an expired hold, started by launchd as on the real Mac:
#
#   vm-guard-test.sh <installed.app> <last-good.app>
#
# Expected: 2 crashes, back to the good build, 2 crashes, files set aside, app up.
set -uo pipefail

if [ "${1:-}" != --in-vm ]; then
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  [ $# -eq 2 ] || { sed -n '2,7p' "$0" >&2; exit 2; }
  exec devvm run --wait 7200 --timeout 1200 --repo "$here" --dir "bad:$1" --dir "good:$2" -- /bin/bash vm-guard-test.sh --in-vm
fi

A=/Applications/Osaurus.app
OWN="$HOME/Library/Application Support/osaurus-start-guard"
UPDATES="$HOME/Library/Application Support/osaurus-update"
PLIST="$HOME/Library/LaunchAgents/com.bjg.osaurus-start-guard.plist"
failed=0
pid() { pgrep -f "^$A/Contents/MacOS/osaurus" | head -1; }
hash_of() { codesign -dvvv "$1" 2>&1 | sed -n 's/^CDHash=//p'; }
check() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; failed=1; fi; }
until_true() { local end=$((SECONDS + $1)); until eval "$2"; do [ $SECONDS -lt $end ] || return 1; sleep 1; done; }

mkdir -p "$OWN" "$UPDATES/previous-20261231-154354" ~/Library/LaunchAgents ~/Library/Logs/DiagnosticReports ~/.osaurus/chat-history
rm -rf "$A"; ditto ~/dirs/bad "$A"; ditto ~/dirs/good "$UPDATES/previous-20261231-154354/Osaurus.app"
BAD="$(hash_of "$A")"; GOOD="$(hash_of "$UPDATES/previous-20261231-154354/Osaurus.app")"
echo "installed $BAD, last good $GOOD"
cp start_guard.py start-guard.sh "$OWN/"
sed "s|__HOME__|$HOME|g" com.bjg.osaurus-start-guard.plist >"$PLIST"
/usr/bin/python3 -I "$OWN/start_guard.py" mark-good "$GOOD"
/usr/bin/python3 -I "$OWN/start_guard.py" release "$A" --commit c538c5da8 --revert-safe true
/usr/bin/python3 - <<'P'
import json, os, time, uuid
now = time.time() - 978307200
new = lambda: str(uuid.uuid4()).upper()
m = dict(id=new(), fromChatId=new(), toChatId=new(), fromTitle="A", body="x", isAutoAck=False, replyNeeded=True,
         createdAt=now - 600, hold=dict(heldAt=now - 500, deadline=now - 60, note="n"))
json.dump(dict(queued=[], unrecordedNotes=[], lastExchanges={}, createdChats=[], exchangeCounts={}, pendingReplies=[m], routes=[]),
          open(os.path.expanduser("~/.osaurus/chat-history/chat-relay.json"), "w"))
P

launchctl bootstrap "gui/$(id -u)" "$PLIST" || exit 1
until_true 30 '[ -s "$OWN/state.json" ]'
for n in 1 2; do  # what a person does: open it, and open it again
  open -g "$A"
  until_true 90 "grep -q 'start crash $n of' '$OWN/guard.log' 2>/dev/null"
done
until_true 400 'grep -q "set aside" "$OWN/guard.log" && [ -n "$(pid)" ]'
until_true 200 'grep -q "stays up" "$OWN/guard.log"'

echo "--- guard.log"; cat "$OWN/guard.log"; echo "--- launchd.log"; cat "$OWN/launchd.log"; echo "---"
cp "$OWN"/*.log "$OWN"/*.json "$DEVVM_OUT/" 2>/dev/null
check "the good build is installed" '[ "$(hash_of "$A")" = "$GOOD" ]'
check "the bad build is kept in bad-<time>" '[ "$(hash_of "$UPDATES"/bad-*/Osaurus.app)" = "$BAD" ]'
check "4 start crashes counted" '[ "$(grep -c "start crash" "$OWN/guard.log")" = 4 ]'
check "the relay file is in recovery/<time>" 'ls ~/.osaurus/recovery/*/chat-relay.json >/dev/null 2>&1'
check "the app is up, answers, and the count is back to zero" \
  '[ -n "$(pid)" ] && curl -fsS -m 5 http://127.0.0.1:1337/health >/dev/null && grep -q "stays up" "$OWN/guard.log"'
launchctl bootout "gui/$(id -u)/com.bjg.osaurus-start-guard"
pkill -f "^$A/Contents/"
exit $failed
