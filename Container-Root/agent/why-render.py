#!/usr/bin/env python3
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0
"""Render the home page's "Why this matters" section from /knowledge/evidence/why.json.

Usage: why-render.py [--json FILE] [--results FILE]
  --json     the examples (default /knowledge/evidence/why.json)
  --results  the battery results the numbers come from (default results.json beside --json)

why.json (schema aws-do-agent-why/1): headline, delivery (one sentence on how a rule reaches the agent), and 1-5
examples, each with failure, rule, record_id, battery, control {success, n}, treatment {success, n}, lift, ci95
[low, high]. Every number of an example must equal the battery results file's entry for that record in that
battery (results.json, schema aws-do-agent-why-results/1): the page shows only measured numbers. Optionally
evidence_lead and 0-5 evidence_examples, each with record_id, area, failure, rule and evidence: rules backed by
incidents but not by a measured lift, rendered beside the measured ones and labelled so. An evidence example carries
no number: one with a battery, counts, a lift or an interval, or with a number such as "9 of 9", "+40 points" or
"80%" in its text, is refused. On any problem (a missing file, a missing field, a number that differs from the
results or appears where nothing was measured) it prints one line per problem on stderr, nothing on stdout, and
exits 1, so the home page renders without the section rather than with a wrong one.
"""
import html
import json
import os
import re
import sys

FIELDS = ("failure", "rule", "record_id", "battery", "control", "treatment", "lift", "ci95")
EV_FIELDS = ("record_id", "area", "failure", "rule", "evidence")
MEASURED = re.compile(r"\b\d+\s+of\s+\d+\b|[+-]?\b\d+\s*points?\b|\d+(?:\.\d+)?\s*%")


def load(argv):
    args, i, opts = list(argv), 0, {"--json": "/knowledge/evidence/why.json", "--results": None}
    while i < len(args):
        if args[i] in opts and i + 1 < len(args):
            opts[args[i]] = args[i + 1]
            i += 2
        else:
            raise SystemExit(__doc__.split("\n\n")[1])
    opts["--results"] = opts["--results"] or os.path.join(os.path.dirname(opts["--json"]), "results.json")
    return opts


def problems_of(why, res):
    out = []
    if why.get("schema") != "aws-do-agent-why/1":
        out.append("why.json: schema is not aws-do-agent-why/1")
    if res.get("schema") != "aws-do-agent-why-results/1":
        out.append("results.json: schema is not aws-do-agent-why-results/1")
    for k in ("headline", "delivery"):
        if not str(why.get(k) or "").strip():
            out.append(f"why.json: missing {k}")
    ex = why.get("examples")
    if not isinstance(ex, list) or not 1 <= len(ex) <= 5:
        out.append("why.json: examples must be a list of 1 to 5")
        return out
    for n, e in enumerate(ex, 1):
        miss = [f for f in FIELDS if f not in e or e[f] in (None, "")]
        if miss:
            out.append(f"why.json: example {n}: missing {', '.join(miss)}")
            continue
        r = ((res.get("batteries") or {}).get(e["battery"]) or {}).get("per_record", {}).get(e["record_id"])
        if not r:
            out.append(f"why.json: example {n}: {e['record_id']} has no result in battery {e['battery']}")
            continue
        want = {"control": r["ctl"], "treatment": r["trt"], "lift": r["lift"], "ci95": r["ci95"]}
        got = {"control": {"success": e["control"].get("success"), "n": e["control"].get("n")},
               "treatment": {"success": e["treatment"].get("success"), "n": e["treatment"].get("n")},
               "lift": e["lift"], "ci95": list(e["ci95"])}
        for k in want:
            if (list(want[k]) if k == "ci95" else want[k]) != got[k]:
                out.append(f"why.json: example {n}: {k} {got[k]} differs from results.json {want[k]}")
    ev = why.get("evidence_examples", [])
    if not isinstance(ev, list) or len(ev) > 5:
        out.append("why.json: evidence_examples must be a list of at most 5")
        return out
    if ev and not str(why.get("evidence_lead") or "").strip():
        out.append("why.json: missing evidence_lead")
    for n, e in enumerate(ev, 1):
        miss = [f for f in EV_FIELDS if not str(e.get(f) or "").strip()]
        if miss:
            out.append(f"why.json: evidence example {n}: missing {', '.join(miss)}")
            continue
        extra = [k for k in ("battery", "control", "treatment", "lift", "ci95") if k in e]
        if extra:
            out.append(f"why.json: evidence example {n}: carries {', '.join(extra)}; a measured example belongs in examples")
        for f in ("failure", "rule", "evidence"):
            m = MEASURED.search(e[f])
            if m:
                out.append(f"why.json: evidence example {n}: {f} shows a measured-looking number '{m.group(0)}'")
    return out


def pts(x):
    return f"{round(100 * x):+d}"


def render(why):
    h = html.escape
    items = []
    for e in why["examples"]:
        c, t = e["control"], e["treatment"]
        items.append(
            f'<li class="why-ex hs-card" data-record="{h(e["record_id"])}" data-battery="{h(e["battery"])}">'
            f'<p class="why-failure"><span class="k">What agents did</span> {h(e["failure"])}</p>'
            f'<p class="why-rule"><span class="k">The rule</span> {h(e["rule"])}</p>'
            f'<p class="hs-stat why-num{"" if e["ci95"][0] > 0 else " ns"}"><span class="v">{pts(e["lift"])} points</span> '
            f'<span class="d">with the rule {t["success"]} of {t["n"]} runs right, without it {c["success"]} of {c["n"]}; '
            f'95% interval {pts(e["ci95"][0])} to {pts(e["ci95"][1])} points (battery {h(e["battery"])})'
            f'{"" if e["ci95"][0] > 0 else "; not significant at this sample size"}</span></p></li>')
    ev = [f'<li class="why-ev hs-card" data-record="{h(e["record_id"])}">'
          f'<p class="why-area"><span class="k">{h(e["area"])}</span></p>'
          f'<p class="why-failure"><span class="k">What agents hit</span> {h(e["failure"])}</p>'
          f'<p class="why-rule"><span class="k">The rule</span> {h(e["rule"])}</p>'
          f'<p class="why-basis"><span class="k">Evidence, not a measured lift</span> {h(e["evidence"])}</p></li>'
          for e in why.get("evidence_examples", [])]
    evidence = ('<h3 class="why-ev-h">Also in the bank: evidence-backed, not measured</h3>'
                f'<p class="why-ev-lead">{h(why["evidence_lead"])}</p>'
                f'<ul class="why-examples why-evidence">{"".join(ev)}</ul>') if ev else ""
    return ('<section class="why" id="why-this-matters" aria-labelledby="why-h">'
            '<h2 id="why-h">Why this matters</h2>'
            f'<p class="why-lead">{h(why["headline"])}</p>'
            f'<p class="why-delivery">{h(why["delivery"])} The rules are on the '
            '<a class="why-ml" data-host="loglearner" data-path="/learnings" href="/" target="_blank" rel="opener">Learned rules</a> page.</p>'
            f'<ul class="why-examples">{"".join(items)}</ul>{evidence}</section>')


def main(argv):
    o = load(argv)
    try:
        why, res = json.load(open(o["--json"])), json.load(open(o["--results"]))
    except (OSError, ValueError) as e:
        print(f"why-render: {e}", file=sys.stderr)
        return 1
    probs = problems_of(why, res)
    for p in probs:
        print(f"why-render: {p}", file=sys.stderr)
    if probs:
        return 1
    sys.stdout.write(render(why) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
