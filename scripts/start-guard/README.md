# Start guard

Gets the Osaurus Mac app running again when it crashes at start. A LaunchAgent
runs one short pass at login, when a crash report appears, and every 60 seconds.

## What it does

A start crash is a crash report of `/Applications/Osaurus.app`'s main program
less than 60 seconds after its launch. The guard counts them in a row for the
installed build. A run of 60 seconds or more that answers
`http://127.0.0.1:1337/health` sets the count back to zero. At 2 in a row, with
the app not running:

1. **Go back.** The last good build is swapped in, the bad one goes to
   `bad-<time>/`, and the app is opened. Skipped when the installed build is good
   itself, when no good build is kept, or when the installed build, or one that
   ran after the good one, is not marked safe to go back from.
2. **Set waiting work aside.** `chat-relay.json`, `host-continuations.json` and
   the message files in `messages/` move from `~/.osaurus/chat-history` to
   `~/.osaurus/recovery/<time>/`, and the app is opened. Chats, settings and
   databases stay. The app starts with empty lists when these files are missing.
3. **Stop.** After 2 more start crashes, or with nothing to set aside, it
   notifies once and does nothing until a healthy run or a new build.

After step 1 or 2 the guard opens the app a second time if the first try
crashes. Before step 1 it never opens the app: after a single crash that is up
to you.

It waits while the app runs, while the installer has a staged build to put in,
while a model switch runs, and while `~/.osaurus/watchdog/pause` exists.

A build is **good** after 1 hour of healthy running time in total and 2 healthy
starts, or when marked by hand.

## Files

In `~/Library/Application Support/osaurus-start-guard/`: `state.json` (counts and
good marks), `releases.json` (which builds are safe to go back from, by CDHash),
`guard.log`, `launchd.log`. The builds are in
`~/Library/Application Support/osaurus-update/`. Keep the last good build's
`previous-<time>/` folder there: without it there is nothing to go back to.

## Commands

    G="$HOME/Library/Application Support/osaurus-start-guard/start_guard.py"
    /usr/bin/python3 "$G" status
    /usr/bin/python3 "$G" mark-good [app or CDHash]     # default: the installed app
    /usr/bin/python3 "$G" release <staged app> --commit <commit> --revert-safe true|false

Run `release` at staging, on the signed app. It is found by CDHash, so it does
not matter where the installer moves the app. No entry means not safe.

## Install

    D="$HOME/Library/Application Support/osaurus-start-guard"
    P="$HOME/Library/LaunchAgents/com.bjg.osaurus-start-guard.plist"
    mkdir -p "$D" && cp start_guard.py start-guard.sh "$D/"
    sed "s|__HOME__|$HOME|g" com.bjg.osaurus-start-guard.plist > "$P"
    launchctl bootstrap "gui/$(id -u)" "$P"

## Turn it off

For a while (this also pauses the watchdog): `touch ~/.osaurus/watchdog/pause`,
and remove the file to go on. For good:

    launchctl bootout "gui/$(id -u)/com.bjg.osaurus-start-guard"
    rm ~/Library/LaunchAgents/com.bjg.osaurus-start-guard.plist

## Putting set-aside work back

Quit Osaurus and move the files from `recovery/<time>/` back to `chat-history/`,
only with a build that no longer crashes on them. This replaces what the app
wrote since: messages sent in the meantime, and their open replies, are lost. A
file in `messages/` older than the newest one the app saved for that chat is
refused by the app.

## Tests

    /usr/bin/python3 -m unittest discover -s scripts/start-guard
    scripts/start-guard/vm-guard-test.sh <installed.app> <last-good.app>   # the guard with real builds
    scripts/start-guard/vm-start-check.sh <new.app> [old.app]              # before every release

`vm-start-check.sh` starts a new build with an expired hold, a waiting result and
queued messages, each alone and all together, then the old build on the data the
new one wrote. Both run in the test VM through `devvm`, never on this screen. The
VM's data has no real chats, so a passing old build says that it starts, not that
it can read everything the new one stores.
