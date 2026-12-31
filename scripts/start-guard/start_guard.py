#!/usr/bin/env python3
"""Gets Osaurus running again when it crashes at start. See README.md.

    start_guard.py pass                       one check (the LaunchAgent runs this)
    start_guard.py status                     what the guard knows; changes nothing
    start_guard.py mark-good [app or CDHash]  mark a build good by hand (default: the installed one)
    start_guard.py release <app> --commit C --revert-safe true|false
                                              record whether going back from this build is safe
"""
import argparse
import ctypes
import datetime
import fcntl
import json
import os
import struct
import subprocess
import sys
import time
import urllib.request

START_SECONDS = 60       # a crash sooner than this after launch is a start crash
CRASHES = 2              # start crashes in a row before each step
GOOD_SECONDS = 3600      # a build is good after this much healthy running time
GOOD_STARTS = 2          # ... and this many healthy starts
FIRST_LOOK_BACK = 600    # with no state yet, older crash reports say nothing about now
STALE_SWITCH = 600       # a model switch takes a minute or two; an older lock was left behind
REVERTED, SET_ASIDE, STOPPED = 1, 2, 3
WAITING_WORK = ("chat-relay.json", "host-continuations.json")

NEW_STATE = {
    "cdhash": "",        # the installed build
    "last_pass": 0.0,
    "reset_at": 0.0,     # launches before this no longer count
    "crashes": [],       # launch times of the start crashes in a row
    "step": 0,           # the last step taken since the last healthy run
    "open": False,       # the app still has to be opened
    "tell": [],          # notifications not delivered yet
    "swap": {},          # a swap that has begun: bad, good, from, to
    "aside": "",         # the recovery folder being filled
    "run": {},           # the running app: id, cdhash, counted, ok
    "builds": {},        # CDHash: seconds, starts, good, seen
}


class Mac:
    """Everything the guard reads from or does to the Mac. The tests replace it."""

    def __init__(self, home=os.path.expanduser("~"), app="/Applications/Osaurus.app"):
        support = os.path.join(home, "Library/Application Support")
        self.app = app
        self.updates = os.path.join(support, "osaurus-update")
        self.own = os.path.join(support, "osaurus-start-guard")
        self.reports = os.path.join(home, "Library/Logs/DiagnosticReports")
        self.data = os.path.join(home, ".osaurus")

    def now(self):
        return time.time()

    def sleep(self, seconds):
        time.sleep(seconds)

    def running(self):
        """(id, age in seconds) of the main app, or None. By full path: its helpers have the same name."""
        out = subprocess.run(["/bin/ps", "-axo", "pid=,etime=,lstart=,comm="], capture_output=True, text=True,
                             errors="replace", env={"LC_ALL": "C"}, timeout=30, check=True).stdout
        exe = (self.app + "/Contents/MacOS/osaurus").lower()
        for line in out.splitlines():
            part = line.split(None, 7)
            if len(part) == 8 and part[7].strip().lower() == exe:
                units = [int(n) for n in part[1].replace("-", ":").split(":")]
                age = sum(n * size for n, size in zip(reversed(units), (1, 60, 3600, 86400)))
                return " ".join([part[0]] + part[2:7]), age
        return None

    def runs_from(self, app):
        """Whether an open app was started from the bundle that is now at `app`."""
        run = self.running()
        if not run:
            return False
        out = subprocess.run(["/usr/sbin/lsof", "-a", "-p", run[0].split()[0], "-d", "txt", "-Fn"],
                             capture_output=True, text=True, errors="replace", timeout=60).stdout
        return "n%s/Contents/MacOS/" % app in out

    def healthy(self):
        try:
            with urllib.request.urlopen("http://127.0.0.1:1337/health", timeout=5) as answer:
                return answer.status == 200
        except Exception:
            return False

    def installer_waiting(self):
        return os.path.isdir(os.path.join(self.updates, "staged/Osaurus.app")) and subprocess.run(
            ["/usr/bin/pgrep", "-f", r"^(/bin/)?bash .*/install-on-quit\.sh"], capture_output=True).returncode == 0

    def _signature(self, app, field):
        out = subprocess.run(["/usr/bin/codesign", "-dvvv", app], capture_output=True, text=True, errors="replace",
                             timeout=60).stderr
        return next((line.split("=", 1)[1] for line in out.splitlines() if line.startswith(field + "=")), "")

    def cdhash(self, app):
        return self._signature(app, "CDHash")

    def properly_signed(self, app):
        """Its signature is whole and by the same team as the installed app."""
        team = self._signature(app, "TeamIdentifier")
        return team not in ("", "not set") and team == self._signature(self.app, "TeamIdentifier") and subprocess.run(
            ["/usr/bin/codesign", "--verify", "--deep", "--strict", app], capture_output=True, timeout=300).returncode == 0

    def uuid(self, app):
        """The main program's build id (LC_UUID), which its crash reports carry. They do not carry the CDHash."""
        with open(app + "/Contents/MacOS/osaurus", "rb") as fh:
            magic, _, _, _, count, size, _, _ = struct.unpack("<8I", fh.read(32))
            commands = fh.read(size) if magic == 0xFEEDFACF else b""
        at = 0
        while count and at + 8 <= len(commands):
            kind, length = struct.unpack_from("<2I", commands, at)
            if kind == 0x1B:
                return commands[at + 8:at + 24].hex()
            at, count = at + max(length, 8), count - 1
        return ""

    def swap(self, a, b):
        """Exchanges two bundles in one step, so there is an app at both paths at every moment."""
        libc = ctypes.CDLL(None, use_errno=True)
        if libc.renamex_np(os.fsencode(a), os.fsencode(b), 2):  # RENAME_SWAP
            code = ctypes.get_errno()
            raise OSError(code, os.strerror(code))

    def open_app(self):
        return subprocess.run(["/usr/bin/open", "-g", self.app], capture_output=True, timeout=60).returncode == 0

    def notify(self, text):
        try:
            sys.path.insert(0, os.path.expanduser("~/Claude/scripts"))
            import notify_lan_client as client
            return bool(client.send("alerts", "Osaurus start guard", text, surface="ntfy",
                                    caller=client.caller_for("osaurus_mac"), server_legacy=True).get("ok"))
        except Exception:
            return False


def write_json(path, value):
    with open(path + ".tmp", "w") as fh:
        json.dump(value, fh, indent=2, sort_keys=True)
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(path + ".tmp", path)


def free_path(path):
    """`path`, or with a number behind it when that is taken: a move never replaces anything."""
    n, candidate = 1, path
    while os.path.lexists(candidate):
        n, candidate = n + 1, "%s-%d" % (path, n + 1)
    return candidate


class Guard:
    def __init__(self, mac):
        self.mac = mac
        self.state_file = os.path.join(mac.own, "state.json")
        self.releases_file = os.path.join(mac.own, "releases.json")
        self.st = {}

    # State

    def log(self, text):
        with open(os.path.join(self.mac.own, "guard.log"), "a") as fh:
            fh.write("[%s] %s\n" % (time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(self.mac.now())), text))

    def stamp(self):
        return time.strftime("%Y%m%d-%H%M%S", time.localtime(self.mac.now()))

    def lock(self, wait=False):
        os.makedirs(self.mac.own, exist_ok=True)
        self.lock_file = open(os.path.join(self.mac.own, "lock"), "w")
        try:
            fcntl.flock(self.lock_file, fcntl.LOCK_EX | (0 if wait else fcntl.LOCK_NB))
            return True
        except BlockingIOError:
            return False

    def load(self, keep_damaged=True):
        self.st = json.loads(json.dumps(NEW_STATE))
        start = self.mac.now() - FIRST_LOOK_BACK
        self.st.update(last_pass=start, reset_at=start)
        try:
            with open(self.state_file) as fh:
                saved = {**self.st, **json.load(fh)}
            for key, default in NEW_STATE.items():
                kinds = (int, float) if isinstance(default, float) else type(default)
                if not isinstance(saved[key], kinds):
                    raise ValueError(key)
            if not all(isinstance(b, dict) for b in saved["builds"].values()):
                raise ValueError("builds")
            self.st = saved
        except FileNotFoundError:
            pass
        except (ValueError, KeyError, TypeError) as error:
            if keep_damaged:
                kept = free_path("%s.damaged-%s" % (self.state_file, self.stamp()))
                os.rename(self.state_file, kept)
                self.log("the state file was damaged (%s); starting anew, kept as %s" % (error, kept))

    def save(self):
        write_json(self.state_file, self.st)

    def build(self, cdhash):
        return self.st["builds"].setdefault(cdhash, {"seconds": 0, "starts": 0, "good": False, "seen": 0})

    def releases(self):
        try:
            with open(self.releases_file) as fh:
                found = json.load(fh)
            return found if isinstance(found, dict) else {}
        except (OSError, ValueError):
            return {}

    def name(self, cdhash):
        entry = self.releases().get(cdhash)
        return str((entry.get("commit") if isinstance(entry, dict) else "") or cdhash)[:9]

    def revert_safe(self, cdhash):
        entry = self.releases().get(cdhash)
        return isinstance(entry, dict) and entry.get("revert_safe") is True

    # One pass

    def run(self):
        mac = self.mac
        self.load()
        now = mac.now()
        installed = mac.cdhash(mac.app)
        if not installed:
            if not self.st.get("no_app"):
                self.log("no signed app at %s; waiting for one" % mac.app)
            self.st["no_app"] = True
            return self.save()
        self.st["no_app"] = False
        self.st["reset_at"] = min(self.st["reset_at"], now)  # the clock was set back
        self.finish_swap(installed)
        if installed != self.st["cdhash"]:
            self.new_build(installed)
        self.build(installed)["seen"] = now
        self.collect_crashes()
        self.st["last_pass"] = now
        running = mac.running()
        if running:
            self.note_run(running, installed)
        self.save()
        if not running and not self.on_hold():
            if self.st["aside"]:
                self.set_aside(now)
            elif len(self.st["crashes"]) >= CRASHES and self.st["step"] < STOPPED:
                self.act(installed, now)
            if self.st["open"]:
                if mac.open_app():
                    self.log("opened Osaurus")
                    self.st["open"] = False
                else:
                    self.log("opening Osaurus failed; trying again on the next pass")
                self.save()
        self.deliver()

    def on_hold(self):
        """Someone else is at work on the app, or the watchdog's pause file is there."""
        if os.path.exists(os.path.join(self.mac.data, "watchdog/pause")):
            return True
        try:
            age = self.mac.now() - os.stat(os.path.join(self.mac.data, "switch-requests/.executor.lock")).st_mtime
            if age < STALE_SWITCH:
                return True
        except OSError:
            pass
        return self.mac.installer_waiting()

    def new_build(self, installed):
        if self.st["cdhash"]:
            self.log("new build %s; counting from zero" % self.name(installed))
        # Installed after the last pass, so a crash of it launched after that too.
        self.start_over(self.st["last_pass"])
        self.st["cdhash"] = installed

    def start_over(self, since):
        self.st.update(crashes=[], step=0, open=False, reset_at=since)

    def collect_crashes(self):
        """Adds the installed build's start crashes that are not counted yet."""
        mac, known = self.mac, set(self.st["crashes"])
        try:
            names = os.listdir(mac.reports)
        except OSError:
            return
        exe = (mac.app + "/Contents/MacOS/osaurus").lower()
        build = None
        for name in sorted(n for n in names if n.lower().startswith("osaurus") and n.endswith(".ips")):
            path = os.path.join(mac.reports, name)
            try:
                if os.stat(path).st_mtime < self.st["reset_at"]:
                    continue
                with open(path, errors="replace") as fh:
                    head, body = json.loads(fh.readline()), json.loads(fh.read())
                launch, end = (datetime.datetime.strptime(body[k], "%Y-%m-%d %H:%M:%S.%f %z").timestamp()
                               for k in ("procLaunch", "captureTime"))
                if body["procPath"].lower() != exe or end - launch >= START_SECONDS:
                    continue
                if launch <= self.st["reset_at"] or launch in known:
                    continue
                build = build or mac.uuid(mac.app)
                if head["slice_uuid"].replace("-", "").lower() != build:
                    continue
            except (OSError, ValueError, KeyError, TypeError, AttributeError):
                continue  # gone, still being written, or another kind of report
            known.add(launch)
            self.log("start crash %d of %s: %s" % (len(known), self.name(self.st["cdhash"]), name))
        # After a step the guard opened the app itself, so it also makes the second try.
        if len(known) == 1 and not self.st["crashes"] and self.st["step"] in (REVERTED, SET_ASIDE):
            self.st["open"] = True
        self.st["crashes"] = sorted(known)

    def note_run(self, running, installed):
        run_id, age = running
        run = self.st["run"]
        if run.get("id") != run_id:
            run = self.st["run"] = {"id": run_id, "cdhash": installed, "counted": 0, "ok": False}
        if self.st["aside"]:
            self.end_aside(self.mac.now() - age - 1)  # opened by hand halfway: what is moved is moved
        if age < START_SECONDS or not self.mac.healthy():
            return
        build = self.build(run["cdhash"])
        build["seconds"] += max(0, age - run["counted"])
        run["counted"] = age
        if not run["ok"]:
            run["ok"] = True
            build["starts"] += 1
            if self.st["step"] or self.st["crashes"]:
                self.log("%s started and stays up; counting from zero" % self.name(run["cdhash"]))
        if not build["good"] and build["seconds"] >= GOOD_SECONDS and build["starts"] >= GOOD_STARTS:
            build["good"] = True
            self.log("%s is good" % self.name(run["cdhash"]))
        self.start_over(self.mac.now())

    # The steps

    def act(self, installed, now):
        if self.st["step"] < REVERTED:
            self.st["step"] = REVERTED
            kept, why_not = self.last_good(installed)
            if not why_not:
                why_not = self.go_back(installed, kept, now)
                if not why_not:
                    return
            self.log("not going back: %s" % why_not)
        if self.st["step"] < SET_ASIDE and self.waiting_work():
            self.st["aside"] = free_path(os.path.join(self.mac.data, "recovery", self.stamp()))
            self.save()
            return self.set_aside(now)
        self.st.update(step=STOPPED, open=False)
        self.tell("Osaurus still crashes at start and the start guard has nothing left to try. It needs a new build "
                  "or a look at the crash report.")

    def last_good(self, installed):
        """(the kept bundle to go back to, None) or (None, why not)."""
        builds = self.st["builds"]
        if self.build(installed)["good"]:
            return None, "the installed build is good itself"
        kept = {}
        for folder in sorted(os.listdir(self.mac.updates)) if os.path.isdir(self.mac.updates) else []:
            app = os.path.join(self.mac.updates, folder, "Osaurus.app")
            if folder != "staged" and os.path.isdir(app):
                cdhash = self.mac.cdhash(app)
                if cdhash != installed and builds.get(cdhash, {}).get("good"):
                    kept[cdhash] = app
        if not kept:
            return None, "no good build is kept"
        good = max(kept, key=lambda c: builds[c]["seen"])
        # Every build that ran after the good one may have changed the data, not only the last.
        for cdhash in [installed] + [c for c in builds if c != good and builds[c]["seen"] > builds[good]["seen"]]:
            if not self.revert_safe(cdhash):
                return None, "%s is not known to be safe to go back from" % self.name(cdhash)
        if not self.mac.properly_signed(kept[good]):
            return None, "the kept build %s failed its signature check" % self.name(good)
        return kept[good], None

    def go_back(self, bad, kept, now):
        """Puts the kept build in place. Returns why not, or None when done or put off."""
        mac = self.mac
        self.st["swap"] = {"bad": bad, "good": mac.cdhash(kept), "from": os.path.dirname(kept),
                           "to": free_path(os.path.join(mac.updates, "bad-" + self.stamp())), "at": now}
        self.save()
        if mac.running():
            return self.put_off("Osaurus was opened by hand")
        try:
            mac.swap(kept, mac.app)
        except OSError as error:
            self.st["swap"] = {}
            self.tell("Osaurus %s crashes at start, and macOS did not allow putting the last good build back."
                      % self.name(bad))
            return "macOS did not allow the swap (%s)" % error
        # Opened at that very moment, the bad build would run on from the good one's place.
        mac.sleep(2)
        if mac.runs_from(kept):
            try:
                mac.swap(kept, mac.app)
                return self.put_off("Osaurus was opened by hand during the swap; the build was put back")
            except OSError as error:
                self.log("could not put the build back under the open app: %s" % error)
        self.finish_swap(self.st["swap"]["good"])
        self.save()
        return None

    def put_off(self, why):
        self.log(why)
        self.st.update(swap={}, step=0)
        self.save()

    def finish_swap(self, installed):
        """After the swap: the bad build gets its own folder, and the app is to be opened."""
        swap = self.st["swap"]
        if not swap:
            return
        self.st["swap"] = {}
        if installed != swap["good"]:
            if installed == swap["bad"]:
                self.st["step"] = 0  # cut off before it happened: try again
            return
        if self.mac.cdhash(os.path.join(swap["from"], "Osaurus.app")) == swap["bad"]:
            os.rename(swap["from"], swap["to"])
        self.st.update(cdhash=installed, step=REVERTED, crashes=[], reset_at=swap["at"], open=True)
        self.tell("Osaurus %s crashed twice at start. The last good build %s is back and is being opened. "
                  "The bad one is in %s." % (self.name(swap["bad"]), self.name(installed), swap["to"]))

    def waiting_work(self):
        """The files that hold work waiting between chats, each plain or encrypted (.osec)."""
        folder = os.path.join(self.mac.data, "chat-history")
        found = [name + end for name in WAITING_WORK for end in ("", ".osec")]
        if os.path.isdir(os.path.join(folder, "messages")):
            found += [os.path.join("messages", name) for name in sorted(os.listdir(os.path.join(folder, "messages")))
                      if name.endswith((".json", ".json.osec", ".files", ".files.osec"))]
        return [name for name in found if os.path.isfile(os.path.join(folder, name))]

    def set_aside(self, now):
        aside = self.st["aside"]
        for name in self.waiting_work():
            if self.mac.running():
                break
            target = os.path.join(aside, name)
            os.makedirs(os.path.dirname(target), mode=0o700, exist_ok=True)
            os.rename(os.path.join(self.mac.data, "chat-history", name), free_path(target))
        self.end_aside(now)
        self.save()

    def end_aside(self, since):
        aside, self.st["aside"] = self.st["aside"], ""
        moved = [name for _, _, names in os.walk(aside) for name in names]
        if moved:  # else the app was opened before the first move, and the step is still to come
            self.st.update(step=SET_ASIDE, crashes=[], reset_at=since, open=True)
            self.tell("Osaurus kept crashing at start. Messages and results waiting between chats were set aside in %s "
                      "(%d files), and it is being opened. Chats and settings are untouched." % (aside, len(moved)))

    # Notifications

    def tell(self, text):
        self.log(text)
        self.st["tell"].append({"text": text, "at": self.mac.now()})

    def deliver(self):
        if not self.st["tell"]:
            return
        self.save()
        left = []
        for item in self.st["tell"]:
            if self.mac.notify(item["text"]):
                self.log("notified")
            elif self.mac.now() - item["at"] < 86400:
                left.append(item)
        if left and len(left) == len(self.st["tell"]) and not self.st.get("tell_failed"):
            self.log("notifying failed; trying again on each pass for a day")
        self.st["tell_failed"] = bool(left)
        self.st["tell"] = left
        self.save()


def main():
    parser = argparse.ArgumentParser(description="Gets Osaurus running again when it crashes at start.")
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("pass")
    commands.add_parser("status")
    commands.add_parser("mark-good").add_argument("build", nargs="?", help="an app or a CDHash")
    release = commands.add_parser("release")
    release.add_argument("app")
    release.add_argument("--commit", required=True)
    release.add_argument("--revert-safe", required=True, choices=["true", "false"])
    args = parser.parse_args()

    mac = Mac()
    guard = Guard(mac)
    if args.command == "status":
        guard.load(keep_damaged=False)
        print(json.dumps(guard.st, indent=2, sort_keys=True))
        print("releases: " + json.dumps(guard.releases(), indent=2, sort_keys=True))
        return 0
    if args.command == "pass":
        if guard.lock():
            try:
                guard.run()
            except Exception as error:
                guard.log("this pass failed: %s: %s" % (type(error).__name__, error))
                raise
        return 0

    guard.lock(wait=True)
    given = args.app if args.command == "release" else args.build or mac.app
    by_hash = args.command == "mark-good" and len(given) == 40 and not set(given.lower()) - set("0123456789abcdef")
    cdhash = given.lower() if by_hash else mac.cdhash(given)
    if not cdhash:
        sys.exit("no signed app at %s" % given)
    if args.command == "release":
        releases = guard.releases()
        releases[cdhash] = {"commit": args.commit, "revert_safe": args.revert_safe == "true"}
        write_json(guard.releases_file, releases)
        print("%s %s revert_safe=%s" % (cdhash, args.commit, args.revert_safe))
    else:
        guard.load()
        guard.build(cdhash)["good"] = True
        guard.save()
        guard.log("%s was marked good by hand" % guard.name(cdhash))
        print("%s is marked good" % cdhash)
    return 0


if __name__ == "__main__":
    sys.exit(main())
