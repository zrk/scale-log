#!/usr/bin/env python3
"""Runs packets through the app's own --replay mode and checks the rows in weighins.csv, the notices and what
the open dashboard gets. Runs messages from the page through --apply and checks the data in dashboard.html.

  python3 app/test_replay.py [path to the ScaleLog binary]
"""
import csv
import json
import os
import subprocess
import sys
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path

BINARY = Path(__file__).resolve().parent / "build/Scale Log.app/Contents/MacOS/ScaleLog"
FIELDS = ["scale_time", "logged_at", "person", "weight", "impedance", "raw"]
FORMAT = "%Y-%m-%d %H:%M:%S"
NOW = object()  # the Mac's UTC time while the test runs


def ago(minutes):
    return (datetime.now(timezone.utc) - timedelta(minutes=minutes)).strftime(FORMAT)


# Mi Smart Scale 2 (XMTZC04HM), 70.00 kg
MOVING = "02b036b2070101031117"
SETTLED = "22b036b2070101031118"
OFF = "a2b036b2070101031122"
OFF_LATER = "a2b036b2070101031422"  # stepped off three minutes after settling
ODD = "22b136b2070101031118"  # raw 14001, 70.005 kg
ODD_OFF = "a2b136b2070101031122"
OTHER = "22803eb2070101031218"  # 80.00 kg, a minute later
HEAVIER = "22e038b2070101031218"  # 72.80 kg, a minute later
LEFT_EARLY = ["02b036b207010102250a", "82c409b207010102250d"]
POUNDS = "23b036b2070101031118"
JIN = "32b036b2070101031118"
LIGHT = "22e803b2070101031118"  # 5.00 kg

# Mi Body Composition Scale 2 (XMTZC05HM), 70.00 kg on 2024-03-05
BODY_SETTLED = "0224e807030508090a0000b036"
BODY_IMPEDANCE = "0226e807030508090af401b036"
BODY_OFF = "02a6e8070305080914f401b036"
SOCKS_OFF = "02a4e80703050809140000b036"


ME = {"name": "me", "height": 170, "birth": "1990-01", "male": True, "last_weight": 70}


def row(raw, weight="70.00", time=NOW, impedance="", person="other"):
    return {"scale_time": time, "person": person, "weight": weight, "impedance": impedance, "raw": raw}


AGED_19 = row(SETTLED, time=ago(19))
AGED_61 = row(SETTLED, time=ago(61))
YESTERDAY = row(SETTLED, time=ago(24 * 60))

# name: (rows already in weighins.csv, runs of the app, expected rows[, people in profiles.json, None for no file])
CASES = {
    "settled weigh-in gives one row with the settled packet":
        ([], [[MOVING, SETTLED, OFF, OFF]], [row(SETTLED)]),
    "weight that never settled gives no row":
        ([], [LEFT_EARLY], []),
    "stepped-off packet alone gives one row":
        ([], [[MOVING, OFF, OFF]], [row(OFF)]),
    "settled packet alone gives one row":
        ([], [[SETTLED]], [row(SETTLED)]),
    "stepping off minutes after settling gives no second row":
        ([], [[SETTLED, OFF_LATER]], [row(SETTLED)]),
    "last packet repeated 19 minutes later after a restart gives no second row":
        ([AGED_19], [[OFF, OFF]], [AGED_19]),
    "row of 61 minutes ago does not hide the same weight":
        ([AGED_61], [[OFF_LATER]], [AGED_61, row(OFF_LATER)]),
    "same weight and scale clock after a battery change gives a second row":
        ([YESTERDAY], [[SETTLED, OFF]], [YESTERDAY, row(SETTLED)]),
    "weight with an odd raw value gives one row across a restart":
        ([], [[ODD, ODD_OFF], [ODD_OFF]], [row(ODD, "70.00")]),
    "scale_time is the Mac's UTC time though the packet says 1970":
        ([], [[SETTLED]], [row(SETTLED, time=NOW)]),
    "two different weights one after the other give two rows":
        ([], [[SETTLED, OFF, OTHER]], [row(SETTLED), row(OTHER, "80.00")]),
    "XMTZC05HM with impedance gives one row with the packet's time":
        ([], [[BODY_SETTLED, BODY_IMPEDANCE, BODY_OFF], [BODY_OFF]],
         [row(BODY_IMPEDANCE, time="2024-03-05 08:09:10", impedance="500")]),
    "XMTZC05HM in socks gives one row with an empty impedance":
        ([], [[BODY_SETTLED, SOCKS_OFF], [SOCKS_OFF]], [row(BODY_SETTLED, time="2024-03-05 08:09:10")]),
    "pounds, jin and 5 kg give no row":
        ([], [[POUNDS, JIN, LIGHT]], []),
    "settled weigh-in is written at once, before the next one from an XMTZC05HM":
        ([], [[SETTLED, BODY_IMPEDANCE]],
         [row(SETTLED), row(BODY_IMPEDANCE, time="2024-03-05 08:09:10", impedance="500")]),
    "with people set up the row and the notice name the person, or other when nobody matches":
        ([], [[SETTLED, OFF, OTHER]], [row(SETTLED, person="me"), row(OTHER, "80.00")], [ME]),
    "profiles.json without people gives a notice without a name":
        ([], [[SETTLED, OFF]], [row(SETTLED)], []),
}

REMOVED = {**AGED_19, "person": "P9"}  # logged for somebody who isn't in profiles.json any more
DELETED = {**AGED_61, "person": "deleted"}

# name: (rows in weighins.csv, people in profiles.json, rows on the page, names on the page)
PAGES = {
    "without profiles.json the page gets every weigh-in except the deleted ones":
        ([YESTERDAY, DELETED, REMOVED], None, [YESTERDAY, REMOVED], ["other"]),
    "with an empty list of people the page gets every weigh-in except the deleted ones":
        ([YESTERDAY, DELETED, REMOVED], [], [YESTERDAY, REMOVED], ["other"]),
    "with people saved the page leaves out weigh-ins that matched nobody":
        ([YESTERDAY, DELETED, {**AGED_19, "person": "me"}], [ME], [{**AGED_19, "person": "me"}], ["me"]),
    "without weigh-ins the page gets no rows":
        ([], None, [], ["other"]),
}

# name: (packets, people in profiles.json, the phase and the row or the weight in each event)
EVENTS = {
    "without people the open page gets the weigh-in itself":
        ([SETTLED], None, [("done", {"p": "other", "weight": 70, "impedance": None})]),
    "without people the open page gets the impedance too":
        ([BODY_IMPEDANCE], None, [("done", {"p": "other", "weight": 70, "impedance": 500})]),
    "with people the open page gets the weigh-in of the person":
        ([SETTLED], [ME], [("done", {"p": "me", "weight": 70, "impedance": None})]),
    "with people the open page hears that nobody matched":
        ([OTHER], [ME], [("nomatch", {"weight": 80})]),
    "without people the open page gets a second weigh-in made without stepping off":
        ([SETTLED, OTHER], None, [("done", {"p": "other", "weight": 70}), ("done", {"p": "other", "weight": 80})]),
    "with people a result on the open page stays until the person steps off":
        ([SETTLED, HEAVIER], [ME], [("done", {"p": "me", "weight": 70})]),
}

# name: (message from the page, people in profiles.json, whether the open page loads again)
EDITS = {
    "removing the last person loads the open page again":
        ({"action": "deletePerson", "name": "me"}, [ME], True),
    "removing one of two people leaves the open page as it is":
        ({"action": "deletePerson", "name": "me"}, [ME, {**ME, "name": "P9"}], False),
    "a note without people leaves the open page as it is":
        ({"action": "setNote", "key": "2024-03-05T08:09:10|other", "note": {"text": "late dinner"}}, None, False),
}


def seed(folder, rows, people):
    if people is not None:
        Path(folder, "profiles.json").write_text(json.dumps({"match_kg": 6, "profiles": people}))
    if rows:
        with Path(folder, "weighins.csv").open("w", newline="") as f:
            out = csv.DictWriter(f, FIELDS, restval="other", lineterminator="\n")
            out.writeheader()
            out.writerows(rows)


def run(folder, *arguments):
    done = subprocess.run([BINARY, *arguments], env={**os.environ, "SCALELOG_DIR": str(folder)},
                          check=True, capture_output=True, timeout=30, encoding="utf-8")
    return done.stdout.splitlines()


def replay(folder, packets, kind="notice"):
    file = Path(folder, "packets.txt")
    file.write_text("\n".join(packets) + "\n")
    return [line for line in run(folder, "--replay", file) if line.startswith(kind + "\t")]


def build_page(folder, message):
    """Applies a message from the page and returns the data in the dashboard built after it."""
    run(folder, "--apply", json.dumps(message))
    html = Path(folder, "dashboard.html").read_text(encoding="utf-8")
    start = {name: html.index(f" {name}=") + len(name) + 2 for name in ("DATA", "PEOPLE", "NOTES")}
    return {name: json.JSONDecoder().raw_decode(html, at)[0] for name, at in start.items()}


def page_call(line):
    """The event in the JavaScript that the app runs on the open dashboard."""
    return json.loads(line.partition("scaleLive(")[2].removesuffix(")"))


def page_time(row):
    return row["scale_time"].replace(" ", "T")


def notice(row, people):
    name = f"{row['person']}: " if people else ""
    return f"notice\t{name}{row['weight']} kg\tWeigh-in saved"


def logged(path):
    if not path.exists():
        return []
    with path.open(newline="") as f:
        return list(csv.DictReader(f))


class Replay(unittest.TestCase):
    maxDiff = None

    def check(self, before, runs, expected, people=None):
        with tempfile.TemporaryDirectory() as folder:
            seed(folder, before, people)
            notices = [line for packets in runs for line in replay(folder, packets)]
            rows = logged(Path(folder, "weighins.csv"))
        self.assertEqual([r["raw"] for r in rows], [e["raw"] for e in expected])
        self.assertEqual(notices, [notice(e, people) for e in expected[len(before):]])
        for got, want in zip(rows, expected):
            self.check_row(got, want)

    def check_row(self, got, want):
        if want["scale_time"] is NOW:
            now = datetime.now(timezone.utc).replace(tzinfo=None)
            age = now - datetime.strptime(got["scale_time"], FORMAT)
            self.assertLess(abs(age.total_seconds()), 5, got["scale_time"])
            want = {**want, "scale_time": got["scale_time"]}
        self.assertEqual({k: got[k] for k in want}, want)

    def test_unwritable_file_gives_no_notice_and_no_row(self):
        with tempfile.TemporaryDirectory() as folder:
            seed(folder, [YESTERDAY], None)
            file = Path(folder, "weighins.csv")
            file.chmod(0o444)
            before = file.read_bytes()
            notices = replay(folder, [SETTLED, OFF])
            after = file.read_bytes()
        self.assertEqual(notices, [])
        self.assertEqual(after, before)

    def check_events(self, packets, people, expected):
        with tempfile.TemporaryDirectory() as folder:
            seed(folder, [], people)
            events = [page_call(line) for line in replay(folder, packets, "event")]
            rows = logged(Path(folder, "weighins.csv"))
        self.assertEqual([e["phase"] for e in events], [phase for phase, _ in expected])
        for event, (phase, data), saved in zip(events, expected, rows):
            if phase == "done":  # the page finds a weigh-in again by its time
                data = {**data, "t": page_time(saved), "s": "logger"}
            got = event.get("row", event)
            self.assertEqual({k: got[k] for k in data}, data)


class Page(unittest.TestCase):
    maxDiff = None

    def check(self, rows, people, shown, names):
        with tempfile.TemporaryDirectory() as folder:
            seed(folder, rows, people)
            log = Path(folder, "weighins.csv")
            before = log.exists() and log.read_bytes()
            page = build_page(folder, {})
            after = log.exists() and log.read_bytes()
        self.assertEqual([(d["t"], d["p"]) for d in page["DATA"]], [(page_time(r), r["person"]) for r in shown])
        self.assertEqual(page["PEOPLE"], names)
        self.assertEqual(after, before, "building the page changed weighins.csv")

    def check_edit(self, message, people, loads_again):
        with tempfile.TemporaryDirectory() as folder:
            seed(folder, [YESTERDAY], people)
            output = run(folder, "--apply", json.dumps(message))
            built = Path(folder, "dashboard.html").exists()
        self.assertEqual("page loads again" in output, loads_again)
        self.assertTrue(built, "dashboard.html was not written")

    def test_without_people_a_deleted_weighin_and_a_note_survive_a_rebuild(self):
        note = {"tags": ["after food"], "text": "late dinner", "exclude": True}
        key = page_time(AGED_61) + "|other"
        with tempfile.TemporaryDirectory() as folder:
            seed(folder, [YESTERDAY, AGED_61], None)
            build_page(folder, {"action": "setNote", "key": key, "note": note})
            build_page(folder, {"action": "deleteWeighin", "t": page_time(YESTERDAY), "p": "other"})
            page = build_page(folder, {})
            rows = logged(Path(folder, "weighins.csv"))
        self.assertEqual([r["person"] for r in rows], ["deleted", "other"])
        self.assertEqual([d["t"] for d in page["DATA"]], [page_time(AGED_61)])
        self.assertEqual(page["NOTES"], {key: note})


def add_cases(suite, check, cases):
    for name, case in cases.items():
        setattr(suite, "test " + name, lambda self, case=case: check(self, *case))


add_cases(Replay, Replay.check, CASES)
add_cases(Replay, Replay.check_events, EVENTS)
add_cases(Page, Page.check, PAGES)
add_cases(Page, Page.check_edit, EDITS)

if __name__ == "__main__":
    if len(sys.argv) > 1 and not sys.argv[1].startswith("-"):
        BINARY = Path(sys.argv.pop(1)).resolve()
    unittest.main()
