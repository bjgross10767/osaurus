"""Tests of the start guard on a fake Mac: /usr/bin/python3 -m unittest discover -s scripts/start-guard"""
import json
import os
import re
import shutil
import tempfile
import time
import unittest

import start_guard
from start_guard import Guard, Mac

BAD, GOOD, NEXT = "bad0" * 10, "900d" * 10, "7777" * 10
PLIST = os.path.join(os.path.dirname(os.path.abspath(__file__)), "com.bjg.osaurus-start-guard.plist")


class Cut(BaseException):
    """The guard is killed at this point."""


class FakeMac(Mac):
    """Real folders and real swaps under a temporary home; a build is a folder with its CDHash in a file."""

    def __init__(self, root):
        super().__init__(home=root, app=os.path.join(root, "Applications/Osaurus.app"))
        self.clock = 1_798_000_000.0
        self.process = None  # (pid, start)
        self.health = self.notify_ok = self.signed = True
        self.installer = False
        self.opened, self.told, self.pid, self.hooks = 0, [], 100, {}

    def hook(self, name):
        if name in self.hooks:
            self.hooks.pop(name)()

    def now(self):
        return self.clock

    def sleep(self, seconds):
        self.hook("sleep")

    def running(self):
        return ("%d" % self.process[0], self.clock - self.process[1]) if self.process else None

    def runs_from(self, app):
        return bool(self.process) and self.process[2] == self.cdhash(app)

    def healthy(self):
        return bool(self.process) and self.health

    def installer_waiting(self):
        return self.installer

    def cdhash(self, app):
        try:
            with open(os.path.join(app, "cdhash")) as fh:
                return fh.read()
        except OSError:
            return ""

    def uuid(self, app):
        return self.cdhash(app)[:32]

    def properly_signed(self, app):
        return self.signed

    def swap(self, a, b):
        self.hook("before swap")
        super().swap(a, b)
        self.hook("after swap")

    def launch(self):
        self.pid += 1
        self.clock += 0.1
        self.process = (self.pid, self.clock, self.cdhash(self.app))

    def open_app(self):
        self.hook("open")
        self.opened += 1
        self.launch()
        return True

    def notify(self, text):
        if self.notify_ok:
            self.told.append(text)
        return self.notify_ok


class StartGuardTests(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.root)
        self.mac = FakeMac(self.root)
        for folder in (self.mac.reports, self.mac.updates, self.mac.own, self.path("watchdog"),
                       self.path("chat-history/messages/set-aside")):
            os.makedirs(folder)
        self.app(self.mac.app, BAD)
        for name in ("chat-relay.json", "host-continuations.json.osec", "messages/A.json", "history.sqlite",
                     "chat-relay.json.bak-1", "messages/set-aside/1-A.json.aside"):
            self.write(self.path("chat-history", name), name)

    # Helpers

    def path(self, *parts):
        return os.path.join(self.mac.data, *parts)

    def write(self, path, text):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as fh:
            fh.write(text)

    def app(self, path, cdhash):
        self.write(os.path.join(path, "cdhash"), cdhash)

    def keep_good(self, folder="previous-1", cdhash=GOOD, safe=True):
        self.app(os.path.join(self.mac.updates, folder, "Osaurus.app"), cdhash)
        guard = Guard(self.mac)
        guard.load()
        guard.build(cdhash)["good"] = True
        guard.save()
        if safe:
            start_guard.write_json(guard.releases_file, {BAD: {"commit": "c538c5da8", "revert_safe": True}})

    def go(self, seconds=0):
        self.mac.clock += seconds
        guard = Guard(self.mac)
        self.assertTrue(guard.lock())
        try:
            guard.run()
        finally:
            guard.lock_file.close()
        self.assertTrue(self.mac.cdhash(self.mac.app), "there is always an app")
        return guard.st

    def crash(self, after=1.0, exe=None, build=None):
        """The open app (or one opened now) crashes `after` seconds after its launch."""
        if not self.mac.process:
            self.mac.launch()
        pid, start, running = self.mac.process
        self.mac.clock = max(self.mac.clock, start + after)
        self.mac.process = None

        def when(t):
            return time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(t)) + (".%04d " % (t % 1 * 10000)) + \
                time.strftime("%z", time.localtime(t))
        report = os.path.join(self.mac.reports, "osaurus-%d.ips" % pid)
        self.write(report, json.dumps({"slice_uuid": (build or running)[:32]}) + "\n" + json.dumps(
            {"procPath": exe or self.mac.app + "/Contents/MacOS/osaurus", "procLaunch": when(start),
             "captureTime": when(start + after)}))
        os.utime(report, (self.mac.clock, self.mac.clock))

    def crash_twice(self):
        self.crash()
        self.go(5)
        self.crash()
        return self.go(5)

    def installed(self):
        return self.mac.cdhash(self.mac.app)

    def recovered(self):
        found = []
        for folder, _, names in os.walk(self.path("recovery")):
            found += [os.path.relpath(os.path.join(folder, n), self.path("recovery")).split("/", 1)[1] for n in names]
        return sorted(found)

    WORK = ["chat-relay.json", "host-continuations.json.osec", "messages/A.json"]

    # The steps

    def test_the_seven_crashes_of_december_31(self):
        # (launch, seconds until the crash) of the real reports, 15:58:22 to 16:24:46.
        first = self.mac.clock
        self.mac.clock -= 60
        self.go()
        opened = []
        for at, lasted in ((0, 6.8), (13.8, 8.8), (1497.4, .8), (1505.2, .7), (1542.7, .7), (1549.6, .7), (1583.6, .7)):
            self.mac.clock = max(self.mac.clock, first + at)
            self.mac.launch()
            self.crash(lasted)
            self.go(1)
            opened.append(self.mac.opened)
            if self.mac.opened:
                break
        self.assertEqual(opened, [0, 1], "acts after the second crash, 25 minutes before the third")
        self.assertEqual(self.recovered(), self.WORK, "nothing good to go back to, so the files are set aside")
        self.assertEqual(self.go(61)["step"], 0, "up and healthy")

    def test_all_steps_as_expected_today(self):
        self.keep_good()
        self.go()
        self.crash()
        self.go()
        self.assertEqual((self.installed(), self.mac.opened), (BAD, 0), "one crash is not enough")
        self.crash()
        self.go()
        self.assertEqual((self.installed(), self.mac.opened), (GOOD, 1))
        kept = [f for f in os.listdir(self.mac.updates) if f.startswith("bad-")]
        self.assertEqual(self.mac.cdhash(os.path.join(self.mac.updates, kept[0], "Osaurus.app")), BAD)
        self.assertFalse(os.path.exists(os.path.join(self.mac.updates, "previous-1")))
        self.assertIn("c538c5da8", self.mac.told[0])
        self.assertEqual(self.recovered(), [])
        self.crash()
        self.go()
        self.assertEqual(self.mac.opened, 2, "after a step the guard makes the second try itself")
        self.crash()
        self.go()
        self.assertEqual((self.mac.opened, self.recovered()), (3, self.WORK))
        for left in ("history.sqlite", "chat-relay.json.bak-1", "messages/set-aside/1-A.json.aside"):
            self.assertTrue(os.path.exists(self.path("chat-history", left)), left)
        state = self.go(61)
        self.assertEqual((state["step"], state["crashes"], len(self.mac.told)), (0, [], 2))

    def test_stops_after_the_last_step_and_tells_once(self):
        self.go()
        self.crash_twice()
        state = self.crash_twice()
        self.assertEqual((state["step"], self.mac.opened, len(self.mac.told)), (3, 2, 2))
        for _ in range(3):
            self.crash()
            self.go(60)
        self.assertEqual((self.mac.opened, len(self.mac.told)), (2, 2))
        self.app(self.mac.app, NEXT)
        self.write(self.path("chat-history/chat-relay.json"), "new")
        self.go(60)
        self.crash_twice()
        self.assertEqual(self.mac.opened, 3, "a new build starts again")

    def test_healthy_run_resets_the_count(self):
        self.go()
        self.crash()
        self.go()
        self.mac.launch()
        self.mac.health = False
        self.assertEqual(len(self.go(90)["crashes"]), 1, "up but not answering is not healthy")
        self.mac.health = True
        self.assertEqual(self.go(60)["crashes"], [])
        self.mac.process = None
        self.crash()
        self.go()
        self.assertEqual(self.mac.opened, 0)

    # When not to go back

    def test_not_known_to_be_safe_goes_straight_to_the_files(self):
        self.keep_good(safe=False)
        self.go()
        self.crash_twice()
        self.assertEqual((self.installed(), self.recovered()), (BAD, self.WORK))

    def test_an_unsafe_build_in_between_blocks_going_back(self):
        self.keep_good()
        self.app(self.mac.app, NEXT)
        self.go()
        self.app(self.mac.app, BAD)
        self.go(60)
        self.crash_twice()
        self.assertEqual((self.installed(), self.recovered()), (BAD, self.WORK))

    def test_a_good_build_is_not_replaced(self):
        self.keep_good()
        self.keep_good("previous-2", NEXT)
        self.app(self.mac.app, GOOD)
        self.go()
        self.crash_twice()
        self.assertEqual((self.installed(), self.recovered()), (GOOD, self.WORK))

    def test_bad_signature_or_refused_swap(self):
        def refuse():
            raise PermissionError(1, "Operation not permitted")
        for change in ({"signed": False}, {"hooks": {"before swap": refuse}}):
            with self.subTest(change):
                self.setUp()
                self.keep_good()
                vars(self.mac).update(change)
                self.go()
                self.crash_twice()
                self.assertEqual((self.installed(), self.recovered(), self.mac.opened), (BAD, self.WORK, 1))
                self.assertTrue(os.path.isdir(os.path.join(self.mac.updates, "previous-1/Osaurus.app")))

    def test_no_files_to_set_aside_stops(self):
        shutil.rmtree(self.path("chat-history"))
        self.go()
        self.assertEqual(self.crash_twice()["step"], 3)
        self.assertEqual((self.mac.opened, len(self.mac.told)), (0, 1))

    # What does not count

    def test_helper_late_other_build_and_old_crashes_are_ignored(self):
        self.crash()  # reported long before the guard ran for the first time
        self.crash()
        self.mac.clock += 3600
        self.go()
        for what in ({"exe": self.mac.app + "/Contents/Helpers/osaurus"}, {"after": 61}, {"build": GOOD}):
            self.crash(**what)
            self.crash(**what)
            self.assertEqual(self.go(5)["crashes"], [], what)
        self.write(os.path.join(self.mac.reports, "osaurus-half.ips"), '{"slice_uuid": "x"}\n{"procP')
        self.go(5)
        self.assertEqual(self.mac.opened, 0)

    # Others at work

    def test_pause_switch_and_installer(self):
        self.keep_good()
        pause, switch = self.path("watchdog/pause"), self.path("switch-requests/.executor.lock")
        self.go()
        self.write(pause, "")
        self.crash_twice()
        self.assertEqual((self.installed(), self.mac.opened), (BAD, 0))
        os.remove(pause)
        self.write(switch, "")
        os.utime(switch, (self.mac.clock, self.mac.clock))
        self.go()
        self.assertEqual(self.mac.opened, 0)
        self.mac.installer = True
        self.go(700)
        self.assertEqual(self.mac.opened, 0, "the installer goes first")
        self.mac.installer = False
        self.app(self.mac.app, NEXT)
        state = self.go(5)
        self.assertEqual((state["crashes"], self.mac.opened, self.installed()), ([], 0, NEXT))

    def test_acts_once_the_pause_ends_or_the_lock_is_stale(self):
        self.go()
        switch = self.path("switch-requests/.executor.lock")
        self.write(switch, "")
        os.utime(switch, (self.mac.clock, self.mac.clock))
        self.crash_twice()
        self.assertEqual(self.mac.opened, 0)
        self.go(700)
        self.assertEqual(self.mac.opened, 1)

    def test_opened_by_hand(self):
        self.keep_good()
        self.go()
        self.crash()
        self.go()
        self.crash()
        self.mac.launch()
        self.go()
        self.assertEqual((self.installed(), self.mac.opened), (BAD, 0), "never touches an open app")
        self.mac.process = None
        # Opened during the swap: the bad build was started and is put back under itself.
        self.mac.hooks["before swap"] = self.mac.launch
        self.go()
        self.assertEqual((self.installed(), self.mac.opened), (BAD, 0))
        self.assertTrue(os.path.isdir(os.path.join(self.mac.updates, "previous-1")))
        self.crash()
        self.go()
        self.assertEqual((self.installed(), self.mac.opened), (GOOD, 1))

    def test_opened_by_hand_right_after_the_swap(self):
        self.keep_good()
        self.go()
        self.mac.hooks["sleep"] = self.mac.launch  # the good build
        self.crash_twice()
        self.assertEqual((self.installed(), len(self.mac.told)), (GOOD, 1))

    # Cut off

    def cut_off(self, hook):
        def cut():
            raise Cut()
        self.mac.hooks[hook] = cut
        self.crash()
        self.go(5)
        self.crash()
        with self.assertRaises(Cut):
            self.go(5)
        self.assertTrue(self.installed())

    def test_cut_off_around_the_swap(self):
        for hook in ("before swap", "after swap", "sleep", "open"):
            with self.subTest(hook):
                self.setUp()
                self.keep_good()
                self.go()
                self.cut_off(hook)
                state = self.go(5)
                self.assertEqual((self.installed(), self.mac.opened, state["step"], self.recovered()), (GOOD, 1, 1, []))
                self.assertEqual(len([f for f in os.listdir(self.mac.updates) if f.startswith("bad-")]), 1)
                self.assertEqual(len(self.mac.told), 1)

    def cut_off_moving(self, after):
        real, moves = os.rename, []

        def rename(a, b):
            if len(moves) == after:
                raise Cut()
            moves.append(a)
            real(a, b)
        self.go()
        self.crash()
        self.go(5)
        self.crash()
        start_guard.os.rename = rename
        try:
            with self.assertRaises(Cut):
                self.go(5)
        finally:
            start_guard.os.rename = real

    def test_cut_off_while_moving_files(self):
        for after in (0, 1, 2):
            with self.subTest(after):
                self.setUp()
                self.cut_off_moving(after)
                self.go(5)
                self.assertEqual((self.recovered(), self.mac.opened, len(self.mac.told)), (self.WORK, 1, 1))
                self.assertEqual(len(os.listdir(self.path("recovery"))), 1)

    def test_opened_by_hand_after_being_cut_off_while_moving(self):
        self.cut_off_moving(1)
        self.mac.launch()
        self.write(self.path("chat-history/chat-relay.json"), "written by the open app")
        state = self.go(5)
        self.assertEqual((state["aside"], state["step"], self.recovered()), ("", 2, ["chat-relay.json"]))
        self.assertEqual(self.go(60)["step"], 0)
        self.assertTrue(os.path.exists(self.path("chat-history/chat-relay.json")))

    # State

    def test_damaged_state_file(self):
        self.go()
        for text in ("{", "[]", '{"crashes": 3}', ""):
            self.write(os.path.join(self.mac.own, "state.json"), text)
            self.assertEqual(self.go(1)["cdhash"], BAD, text)
        self.assertEqual(len([f for f in os.listdir(self.mac.own) if "damaged" in f]), 4)
        self.crash_twice()
        self.assertEqual(self.mac.opened, 1)

    def test_good_after_an_hour_and_two_healthy_starts(self):
        self.go()
        self.mac.launch()
        for _ in range(70):
            state = self.go(60)
        self.assertEqual((state["builds"][BAD]["starts"], state["builds"][BAD]["good"]), (1, False))
        self.mac.process = None
        self.mac.launch()
        self.assertFalse(self.go(59)["builds"][BAD]["good"])
        state = self.go(60)
        self.assertTrue(state["builds"][BAD]["good"])
        self.assertEqual(state["builds"][BAD]["seconds"], 70 * 60 + 119)

    def test_undelivered_notification_is_sent_later(self):
        self.go()
        self.mac.notify_ok = False
        self.crash_twice()
        self.mac.notify_ok = True
        self.go(60)
        self.go(60)
        self.assertEqual(len(self.mac.told), 1)

    def test_passes_do_not_overlap(self):
        first, second = Guard(self.mac), Guard(self.mac)
        self.assertTrue(first.lock())
        self.assertFalse(second.lock())
        first.lock_file.close()
        second.lock_file.close()

    def test_launchd_starts_bash_and_bash_does_not_exec(self):
        with open(PLIST) as fh:
            self.assertRegex(fh.read(), r"<array>\s*<string>/bin/bash</string>")
        with open(os.path.join(os.path.dirname(PLIST), "start-guard.sh")) as fh:
            self.assertIsNone(re.search(r"^\s*exec\b", fh.read(), re.M))


if __name__ == "__main__":
    unittest.main()
