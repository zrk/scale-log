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


BODY_TIME = "2024-03-05 08:09:10"
NEXT_BODY_SETTLED = "0224e807030509090a00006440"  # an hour later, 82.42 kg
NEXT_BODY_TIME = "2024-03-05 09:09:10"


def home(*packets):
    return ["HOME-SCALE " + p for p in packets]


def new(*packets):
    return ["NEW-SCALE " + p for p in packets]


def third(*packets):
    return ["THIRD-SCALE " + p for p in packets]


IS_MINE, NOT_MINE = ["mine NEW-SCALE"], ["other NEW-SCALE"]
MINE = {"mine": ["HOME-SCALE"], "other": []}
BOTH_MINE = {"mine": ["HOME-SCALE", "NEW-SCALE"], "other": []}
ONE_IGNORED = {"mine": ["HOME-SCALE"], "other": ["NEW-SCALE"]}


def saved(weight):
    return f"notice\t{weight} kg\tWeigh-in saved"


def unsaved(weight):
    return f"notice\tNot saved: {weight} kg\tThis came from an unknown scale. Click here if it is yours."


def question(weight):
    return f"question\tNot saved: {weight} kg from an unknown scale. Is it yours?"


# name: (scales.json before, None for no file, runs of the app, expected rows, notices, scales.json after)
SCALES = {
    "first scale with a saved weigh-in becomes mine":
        (None, [home(SETTLED, OFF)], [row(SETTLED)], [saved("70.00")], MINE),
    "first scale that sends only unsettled or ignored packets is not remembered":
        (None, [home(*LEFT_EARLY, LIGHT, POUNDS)], [], [], None),
    "scale that only passed by does not stop the next one from becoming mine":
        (None, [new(*LEFT_EARLY) + home(SETTLED)], [row(SETTLED)], [saved("70.00")], MINE),
    "packet without an id is saved but no scale is remembered":
        (None, [[SETTLED]], [row(SETTLED)], [saved("70.00")], None),
    "second scale does not reach the csv":
        (None, [home(SETTLED, OFF) + new(OTHER)], [row(SETTLED)], [saved("70.00"), unsaved("80.00")], MINE),
    "my scale is known after a restart":
        (MINE, [new(OTHER) + home(SETTLED)], [row(SETTLED)], [unsaved("80.00"), saved("70.00")], MINE),
    "broken scales.json counts as nothing remembered":
        ("{", [home(SETTLED)], [row(SETTLED)], [saved("70.00")], MINE),
    "unknown scale with the very same packet does not hide the weigh-in of my scale":
        (MINE, [home(BODY_SETTLED) + new(BODY_IMPEDANCE) + home(BODY_IMPEDANCE)],
         [row(BODY_IMPEDANCE, time=BODY_TIME, impedance="500")], [unsaved("70.00"), saved("70.00")], MINE),
    "alternating repeats of two scales give one row and one notice":
        (MINE, [(home(SETTLED) + new(OTHER) + home(OFF) + new(MOVING)) * 3],
         [row(SETTLED)], [saved("70.00"), unsaved("80.00")], MINE),
    "each weigh-in of an unknown scale gives one notice":
        (MINE, [new(SETTLED, OFF, SETTLED, OFF, OTHER, OFF)], [], [unsaved("70.00"), unsaved("80.00")], MINE),
    "the answer mine saves the waiting weigh-ins and the repeats add nothing":
        (MINE, [new(OTHER, HEAVIER) + IS_MINE + new(OTHER, HEAVIER, OTHER)],
         [row(OTHER, "80.00"), row(HEAVIER, "72.80")],
         [unsaved("80.00"), unsaved("72.80"), saved("80.00"), saved("72.80")], BOTH_MINE),
    "after the answer mine the next weigh-in is saved at once, also after a restart":
        (MINE, [new(OTHER) + IS_MINE + new(HEAVIER), new(SETTLED)],
         [row(OTHER, "80.00"), row(HEAVIER, "72.80"), row(SETTLED)],
         [unsaved("80.00"), saved("80.00"), saved("72.80"), saved("70.00")], BOTH_MINE),
    "the answer not mine silences the scale, also after a restart":
        (MINE, [new(OTHER) + NOT_MINE + new(HEAVIER), new(SETTLED)], [], [unsaved("80.00")], ONE_IGNORED),
    "a second answer not mine keeps the first ignored scale":
        (MINE, [new(OTHER) + NOT_MINE + [f"THIRD-SCALE {SETTLED}", "other THIRD-SCALE"]], [],
         [unsaved("80.00"), unsaved("70.00")], {**MINE, "other": ["NEW-SCALE", "THIRD-SCALE"]}),
    "XMTZC05HM as an unknown scale is saved with its impedance and its own time once accepted":
        (MINE, [new(BODY_SETTLED, BODY_IMPEDANCE, BODY_OFF) + IS_MINE + new(BODY_IMPEDANCE, BODY_OFF)],
         [row(BODY_IMPEDANCE, time=BODY_TIME, impedance="500")], [unsaved("70.00"), saved("70.00")], BOTH_MINE),
    "weigh-in that is still waiting for its impedance survives the answer mine":
        (MINE, [new(BODY_IMPEDANCE, NEXT_BODY_SETTLED) + IS_MINE],
         [row(BODY_IMPEDANCE, time=BODY_TIME, impedance="500"), row(NEXT_BODY_SETTLED, "82.42", NEXT_BODY_TIME)],
         [unsaved("70.00"), saved("70.00"), saved("82.42")], BOTH_MINE),
}

# name: (packets, the question in the small window after each line while there is one)
QUESTIONS = {
    "my scale brings no question":
        (home(SETTLED, OFF), []),
    "the question shows the last weight until the answer mine":
        (new(OTHER, HEAVIER) + IS_MINE + new(HEAVIER), [question("80.00"), question("72.80")]),
    "the question goes away after the answer not mine":
        (new(OTHER) + NOT_MINE + new(HEAVIER), [question("80.00")]),
    "with two unknown scales the last one is asked about first":
        (new(OTHER) + third(HEAVIER) + ["mine THIRD-SCALE"] + NOT_MINE,
         [question("80.00"), question("72.80"), question("80.00")]),
}

# name: (scales.json before, packets, the phases the open page gets)
LIVE = {
    "first scale moves the live screen":
        (None, home(MOVING, SETTLED), ["weighing", "done"]),
    "unknown scale does not move the live screen":
        (MINE, home(MOVING) + new(MOVING, OTHER) + home(SETTLED), ["weighing", "done"]),
    "after the answer mine the live screen is free for the next weigh-in":
        (MINE, new(BODY_IMPEDANCE) + IS_MINE + new(NEXT_BODY_SETTLED), ["done", "measuring", "nomatch"]),
    "repeat of the last packet after the answer mine does not move the live screen":
        (MINE, new(BODY_IMPEDANCE) + IS_MINE + new(BODY_IMPEDANCE), ["done"]),
}


def seed_scales(folder, scales):
    if scales is not None:
        Path(folder, "scales.json").write_text(scales if isinstance(scales, str) else json.dumps(scales))


def remembered(folder):
    file = Path(folder, "scales.json")
    return json.loads(file.read_text()) if file.exists() else None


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

    def check_scales(self, before, runs, expected, notices, after):
        with tempfile.TemporaryDirectory() as folder:
            seed_scales(folder, before)
            got_notices = [line for lines in runs for line in replay(folder, lines)]
            rows = logged(Path(folder, "weighins.csv"))
            scales = remembered(folder)
        self.assertEqual([r["raw"] for r in rows], [e["raw"] for e in expected])
        self.assertEqual(got_notices, notices)
        self.assertEqual(scales, after)
        for got, want in zip(rows, expected):
            self.check_row(got, want)

    def check_questions(self, packets, questions):
        with tempfile.TemporaryDirectory() as folder:
            seed_scales(folder, MINE)
            self.assertEqual(replay(folder, packets, "question"), questions)

    def check_live(self, scales, packets, phases):
        with tempfile.TemporaryDirectory() as folder:
            seed(folder, [], [ME])
            seed_scales(folder, scales)
            events = [page_call(line) for line in replay(folder, packets, "event")]
        self.assertEqual([e["phase"] for e in events], phases)

    def test_unwritable_file_keeps_the_scale_unknown_and_the_question(self):
        with tempfile.TemporaryDirectory() as folder:
            seed(folder, [YESTERDAY], None)
            Path(folder, "weighins.csv").chmod(0o444)
            replay(folder, home(SETTLED))
            first = remembered(folder)
            seed_scales(folder, MINE)
            questions = replay(folder, new(OTHER) + IS_MINE, "question")
            scales = remembered(folder)
        self.assertIsNone(first)
        self.assertEqual(set(questions), {question("80.00")})
        self.assertEqual(len(questions), 3)  # after each line and at the end
        self.assertEqual(scales, MINE)

    def test_two_late_weighins_of_the_first_scale_are_both_saved(self):
        with tempfile.TemporaryDirectory() as folder:
            notices = replay(folder, home(BODY_SETTLED, NEXT_BODY_SETTLED))
            rows = logged(Path(folder, "weighins.csv"))
            scales = remembered(folder)
        self.assertEqual(sorted(r["scale_time"] for r in rows), [BODY_TIME, NEXT_BODY_TIME])
        self.assertEqual(sorted(notices), [saved("70.00"), saved("82.42")])
        self.assertEqual(scales, MINE)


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
add_cases(Replay, Replay.check_scales, SCALES)
add_cases(Replay, Replay.check_questions, QUESTIONS)
add_cases(Replay, Replay.check_live, LIVE)
add_cases(Page, Page.check, PAGES)
add_cases(Page, Page.check_edit, EDITS)

if __name__ == "__main__":
    if len(sys.argv) > 1 and not sys.argv[1].startswith("-"):
        BINARY = Path(sys.argv.pop(1)).resolve()
    unittest.main()
