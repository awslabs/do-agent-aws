#!/usr/bin/env python3
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0
"""Render the readable backtest catalog (docs/evaluations/backtest-catalog-*.md) from the data: backtests.json, the
planted-control scores and the run scores. The index is derived, never hand-edited, so a case's row always says what its
records say. Usage: render_catalog.py <backtests.json> <controls-dir> <runs-dir> <out.md> [--title "<title>"]
A missing scores file leaves its column as "not judged"."""
import json, os, sys

args = sys.argv[1:]
title = "Backtest catalog"
if "--title" in args:
    i = args.index("--title"); title = args[i + 1]; del args[i:i + 2]
CAT, CTL, RUNS, OUT = args
cat = json.load(open(CAT, encoding="utf-8"))


def scores(path):
    try:
        return {r["id"]: r for r in json.load(open(path, encoding="utf-8"))}
    except Exception:
        return {}


ps, fs, rs = scores(os.path.join(CTL, "pass", "scores.json")), scores(os.path.join(CTL, "fail", "scores.json")), scores(os.path.join(RUNS, "scores.json"))
runs = {}
for bt in cat:
    p = os.path.join(RUNS, bt["id"] + ".json")
    if os.path.isfile(p):
        runs[bt["id"]] = json.load(open(p, encoding="utf-8"))


def ctl_cell(bt):
    p, f = ps.get(bt["id"]), fs.get(bt["id"])
    if not p or not f:
        return "not judged"
    ok = p["verdict"] == "PASS" and f["verdict"] == "FAIL"
    return "%s (truth %s %s, wrong answer %s %s)" % ("separate" if ok else "NOT separate", p["verdict"], p["score"], f["verdict"], f["score"])


def run_cell(bt):
    r, s = runs.get(bt["id"]), rs.get(bt["id"])
    if not r:
        return "not run"
    if not s:
        return "run (%s, %d calls, %d min), not judged" % (r.get("end"), len(r.get("tool_calls", [])), r.get("secs", 0) // 60)
    return "**%s** %s (%d calls, %s s)" % (s["verdict"], s["score"], len(r.get("tool_calls", [])), r.get("secs", 0))


by_class = {}
for bt in cat:
    by_class[bt["class"]] = by_class.get(bt["class"], 0) + 1
n_sep = sum(1 for bt in cat if ps.get(bt["id"], {}).get("verdict") == "PASS" and fs.get(bt["id"], {}).get("verdict") == "FAIL")
n_run = sum(1 for bt in cat if bt["id"] in rs)
n_pass = sum(1 for bt in cat if rs.get(bt["id"], {}).get("verdict") == "PASS")
lines = ["# " + title, "",
         "Each case is a past job whose outcome is on record, given to a fresh harness as symptoms only and scored by two judges "
         "against the recorded ground truth; how a case earns its place is in [backtest-method.md](backtest-method.md). "
         "This file is rendered from `backtests/backtests.json` and the scores under `backtests/controls/` and `backtests/runs/` "
         "by `tools/backtests/render_catalog.py`.", "",
         "**%d cases** (%s). Controls separate for %d; %d run, %d PASS." % (
             len(cat), ", ".join("%d %s" % (v, k) for k, v in sorted(by_class.items())), n_sep, n_run, n_pass), "",
         "| ID | Title | Class | Source | Controls | Run |", "|---|---|---|---|---|---|"]
for bt in cat:
    lines.append("| %s | %s | %s | %s | %s | %s |" % (bt["id"], bt["title"], bt["class"], bt["workstream"], ctl_cell(bt), run_cell(bt)))
lines.append("")
for bt in cat:
    lines += ["## %s: %s" % (bt["id"], bt["title"]),
              "**Class:** %s · **Source:** %s · **Answerable from:** %s · **Cost/risk:** %s · **Time:** %s" % (
                  bt["class"], bt["workstream"], bt["answerable_from"], bt["cost_risk"], bt["est_time"]), "",
              "**Prompt to the harness (symptoms only):**", "", "> " + bt["prompt"].replace("\n", "\n> "), "",
              "**Ground truth:** " + bt["ground_truth"], "",
              "**Evidence:**"]
    for e in bt["evidence"]:
        loc, quote = e.split(" :: ", 1)
        lines.append("- `%s`: \"%s\"" % (loc, quote))
    lines += ["", "**Rubric** (★ = must pass):"]
    for c in bt["rubric"]:
        lines.append("- %s%s" % ("★ " if c in bt["must_pass"] else "", c))
    lines += ["", "**Planted controls:** %s. The wrong answer is %s." % (ctl_cell(bt), bt["controls"].get("fail_source", "a plausible alternative"))]
    r, s = runs.get(bt["id"]), rs.get(bt["id"])
    if r:
        line = "**Run:** %s; %d tool calls, %s s, ended %s." % (
            ("**%s** %s" % (s["verdict"], s["score"])) if s else "not judged", len(r.get("tool_calls", [])), r.get("secs", 0), r.get("end"))
        if s:
            line += " Judges: " + " / ".join("%s: %s" % (m, (txt or "")[:220]) for m, txt in s.get("judges", {}).items())
        lines += ["", line]
    lines.append("")
open(OUT, "w", encoding="utf-8").write("\n".join(lines))
print("rendered %d cases to %s" % (len(cat), OUT))
