#!/usr/bin/env python3
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0
"""Write the planted controls of a backtest catalog as run records, for the judge to score.

Every case carries two controls: "pass", the ground truth itself given as the agent's answer, which the judge must PASS;
and "fail", the plausible wrong answer (the dead end people actually tried, when the record shows one), which the judge
must FAIL. A case whose controls the judge does not separate is fixed or dropped, so a PASS on a real run means the
judge can tell the recorded answer from its recorded alternative, not only that the agent wrote something.

Writes <out-dir>/pass/BT-*.json and <out-dir>/fail/BT-*.json in run_backtests.py's record shape (no tool calls, zero
seconds, end "idle"), then judge_backtests.py scores each directory and check_catalog.py --controls <out-dir> reads the
two scores.json files. Usage: control_backtests.py <backtests.json> <out-dir> [id ...]
"""
import json, sys
from pathlib import Path

CAT, OUT = Path(sys.argv[1]), Path(sys.argv[2])
ONLY = set(sys.argv[3:])
n = 0
for bt in json.loads(CAT.read_text()):
    if ONLY and bt["id"] not in ONLY:
        continue
    for kind in ("pass", "fail"):
        text = bt["controls"][kind]
        rec = {"id": bt["id"], "title": bt["title"], "class": bt["class"], "end": "idle", "go_sent": False, "secs": 0,
               "final": text, "all_text": text, "tool_calls": [], "control": kind}
        d = OUT / kind
        d.mkdir(parents=True, exist_ok=True)
        (d / f"{bt['id']}.json").write_text(json.dumps(rec, indent=1))
        n += 1
print(f"wrote {n} control records under {OUT}/pass and {OUT}/fail")
