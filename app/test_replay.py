#!/usr/bin/env python3
"""Runs packets through the app's own --replay mode and checks the rows in weighins.csv and the notices.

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


def seed(folder, rows, people):
    if people is not None:
        Path(folder, "profiles.json").write_text(json.dumps({"match_kg": 6, "profiles": people}))
    if rows:
        with Path(folder, "weighins.csv").open("w", newline="") as f:
            out = csv.DictWriter(f, FIELDS, restval="other", lineterminator="\n")
            out.writeheader()
            out.writerows(rows)


def replay(folder, packets):
    file = Path(folder, "packets.txt")
    file.write_text("\n".join(packets) + "\n")
    run = subprocess.run([BINARY, "--replay", file], env={**os.environ, "SCALELOG_DIR": str(folder)},
                         check=True, capture_output=True, timeout=30, encoding="utf-8")
    return run.stdout.splitlines()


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


def add_case(name, case):
    setattr(Replay, "test " + name, lambda self: self.check(*case))


for case_name, case_data in CASES.items():
    add_case(case_name, case_data)

if __name__ == "__main__":
    if len(sys.argv) > 1 and not sys.argv[1].startswith("-"):
        BINARY = Path(sys.argv.pop(1)).resolve()
    unittest.main()
