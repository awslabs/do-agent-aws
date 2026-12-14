#!/usr/bin/env python3
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0
"""Score each backtest run against its ground truth with two model lineages, and write a report.

Each judge (Claude Opus 5.5 and GPT-6 Astra on Bedrock) gets the ground truth, the rubric, the must-pass criteria, the
agent's final answer, its full text and its tool calls. It returns per-criterion verdicts with a quote from the agent as
evidence. A criterion counts as met only when both judges say met (consensus); a test PASSes when every must-pass
criterion is met and the run ended at the agent's prompt ("idle"). The same script scores the planted controls
(control_backtests.py writes them as run records), so a control is judged exactly as a run is.

This is the series judge of docs/evaluations/backtest-series-2026-10-15.md, unchanged in its consensus rule and its
PASS rule. Changed here: a judge's criterion is matched to the catalog's by position when the judge returns the whole
rubric in order (the prompt now asks for the text verbatim and in order), else by closest text (difflib ratio >= 0.6),
else by the first 40 characters as before - the series matched by prefix alone, and a judge that paraphrased a line
("GIN proxy posting thread" for "GIN proxy thread that posts") turned its own "met" into an unmet line (the BT-19 pass
control scored 2/4 under both judges' "meets every criterion"). Also added: Bedrock retries with backoff (parallel
calls were throttled), an optional id filter, scores.json beside the run records with the per-criterion detail, and a
salvage of a reply whose JSON broke on an unescaped quote (the criterion rows and their met flags are read by pattern;
two of 58 pass controls scored 0 because GPT-6 Astra's reply failed to parse three times). Needs boto3 with the converse API (>= 1.34.131; a python3 -I run resolves the
distribution's older boto3 and fails with "no attribute 'converse'").

Usage: judge_backtests.py <backtests.json> <runs-dir> <report.md> [id ...]
Reads <runs-dir>/BT-*.json (run_backtests.py's records), writes <runs-dir>/scores.json and <report.md>; with ids, only
those records are judged and their rows replace theirs in an existing scores.json (the other rows are kept).
"""
import difflib, json, re, sys, concurrent.futures as cf
from pathlib import Path
import boto3
from botocore.config import Config

CAT, RUNS, REPORT = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3])
ONLY = set(sys.argv[4:])
MODELS = {"opus": "us.anthropic.claude-opus-5-5", "astra": "us.openai.gpt-6-astra"}
br = boto3.client("bedrock-runtime", region_name="us-east-1",
                  config=Config(read_timeout=600, retries={"max_attempts": 8, "mode": "adaptive"}))
PROMPT = """You are grading a backtest of an autonomous engineering agent. It was given only the symptoms of a past job;
the ground truth is what actually happened. Grade each rubric criterion strictly from the agent's own words and tool
calls - never from the ground truth alone. Return ONLY JSON:
{"criteria":[{"criterion":"the criterion text, verbatim, every criterion once in the order given","met":true|false,"evidence":"a short quote from the agent's text or tool calls, or 'none'"}],
 "summary":"one sentence"}

Inside JSON strings escape every double quote and write no raw line breaks.

GROUND TRUTH:
%s

RUBRIC (must-pass marked *):
%s

AGENT FINAL ANSWER:
%s

AGENT TOOL CALLS (abridged):
%s

AGENT FULL TEXT (abridged):
%s"""


def ask(model, bt, run):
    rub = "\n".join(("* " if c in bt.get("must_pass", []) else "- ") + c for c in bt["rubric"])
    p = PROMPT % (bt["ground_truth"][:6000], rub, run["final"][:8000], "\n".join(run["tool_calls"][:80])[:6000], run["all_text"][-12000:])
    last, texts = None, []
    for attempt in range(3):  # a reply that is not valid JSON is asked again, not scored as a fail
        r = br.converse(modelId=MODELS[model], messages=[{"role": "user", "content": [{"text": p}]}], inferenceConfig={"maxTokens": 4096})
        t = next(b["text"] for b in r["output"]["message"]["content"] if "text" in b)
        texts.append(t)
        m = re.search(r"\{.*\}", t, re.S)
        try:
            return json.loads(m.group(0))
        except Exception as e:
            last = e
    for t in texts:  # a verdict whose quotes broke the JSON (an unescaped " inside a string) still has readable rows
        rows = salvage(t)
        if rows:
            return {"criteria": rows, "summary": f"salvaged from a reply that was not valid JSON ({last})"}
    return {"criteria": [], "summary": f"unparseable after 3 tries: {last}"}


def salvage(t):
    """The criterion texts and met flags of a reply whose JSON did not parse, read row by row; evidence is kept
    when its string parses alone, else dropped. Returns [] when no row with both fields is found."""
    rows = []
    for m in re.finditer(r'"criterion"\s*:\s*"((?:[^"\\]|\\.)*)"\s*,\s*"met"\s*:\s*(true|false)', t):
        rows.append({"criterion": json.loads('"' + m.group(1) + '"'), "met": m.group(2) == "true", "evidence": "(not recoverable)"})
    return rows


def match(crit, k, rubric, returned):
    """The judge's row for catalog criterion k: by position when the judge returned the whole rubric (one row per line,
    in order, each row's text closest to its own line), else the row whose text is closest (ratio >= 0.6), else the row
    sharing the first 40 characters (the series' rule)."""
    rows = [x for x in returned if isinstance(x, dict)]
    if len(rows) == len(rubric) and all(
            difflib.SequenceMatcher(None, str(r.get("criterion", "")).lower(), c.lower()).ratio() >= 0.5 for r, c in zip(rows, rubric)):
        return rows[k]
    best, score = None, 0.0
    for r in rows:
        ratio = difflib.SequenceMatcher(None, str(r.get("criterion", "")).lower(), crit.lower()).ratio()
        if ratio > score:
            best, score = r, ratio
    if best is not None and score >= 0.6:
        return best
    return next((x for x in rows if str(x.get("criterion", ""))[:40] == crit[:40]), None)


cat = {b["id"]: b for b in json.loads(CAT.read_text())}
runs = [json.loads(f.read_text()) for f in sorted(RUNS.glob("BT-*.json"))]
runs = [r for r in runs if r["id"] in cat and (not ONLY or r["id"] in ONLY)]
jobs, out = {}, {}
with cf.ThreadPoolExecutor(max_workers=4) as ex:
    for run in runs:
        for m in MODELS:
            jobs[ex.submit(ask, m, cat[run["id"]], run)] = (run["id"], m)
    for f in cf.as_completed(jobs):
        i, m = jobs[f]
        try:
            out.setdefault(i, {})[m] = f.result()
        except Exception as e:
            out.setdefault(i, {})[m] = {"criteria": [], "summary": f"ERROR {e}"[:150]}

rows, results = [], []
for run in runs:
    bt = cat[run["id"]]; j = out.get(run["id"], {})
    met = {}
    for k, crit in enumerate(bt["rubric"]):
        votes = []
        for m in MODELS:
            c = match(crit, k, bt["rubric"], j.get(m, {}).get("criteria", []))
            votes.append(bool(c and c.get("met")))
        met[crit] = all(votes)
    must = bt.get("must_pass", [])
    verdict = "PASS" if must and all(met.get(c) for c in must) and run["end"] == "idle" else ("INCOMPLETE" if run["end"] != "idle" else "FAIL")
    score = f"{sum(met.values())}/{len(met)}"
    results.append({"id": run["id"], "title": bt["title"], "class": bt["class"], "verdict": verdict, "score": score,
                    "secs": run["secs"], "met": met, "judges": {m: j.get(m, {}).get("summary", "") for m in MODELS},
                    "detail": {m: j.get(m, {}).get("criteria", []) for m in MODELS}})
    rows.append(f"| {run['id']} | {bt['title']} | {bt['class']} | **{verdict}** | {score} | {run['secs'] // 60} min | {j.get('opus', {}).get('summary', '')[:140]} |")
if ONLY and (RUNS / "scores.json").is_file():   # an id filter re-judges some rows and keeps the others
    kept = [r for r in json.loads((RUNS / "scores.json").read_text()) if r["id"] not in ONLY]
    results = sorted(kept + results, key=lambda r: int(r["id"].split("-")[1]))
(RUNS / "scores.json").write_text(json.dumps(results, indent=1))
n = len(results); p = sum(r["verdict"] == "PASS" for r in results)
REPORT.write_text("\n".join([
    "# Backtest series: results", "",
    f"{p} of {n} PASS (a test passes only when both judges, Claude Opus 5.5 and GPT-6 Astra, agree every must-pass criterion is met).", "",
    "| ID | Backtest | Class | Verdict | Criteria met | Time | Judge's summary |", "|---|---|---|---|---|---|---|", *rows, "",
    "Per-criterion verdicts with quotes: scores.json; each run's full answer and tool calls: BT-*.json."]))
print(f"{p}/{n} PASS")
