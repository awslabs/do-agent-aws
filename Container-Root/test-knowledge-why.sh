#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0

# Unit test of the home page's "Why this matters" section (/agent/why-render.py, called by /agent/home-render.sh) and
# its data (/knowledge/evidence/why.json, the measured examples; results.json, the battery results their numbers come
# from). Fully OFFLINE: test-local copies under /tmp/knowledge-why-smoke; the image's files are only read.
#
# Properties proven (each check FAILS if the property is removed):
#   1. the renderer and this test parse; both JSON files parse and carry their schema names
#   2. the section renders from the JSON: home-render.sh writes it once below every tile group, one example per
#      why.json entry in order (data-record, data-battery), each with its failure and its rule, plus the link to
#      Learned rules, whose text is the title of the tile that opens the same page; PLANTED CONTROL: a link that names
#      another title fails
#   3. PLANTED CONTROL, a missing field: an example without its rule makes why-render.py exit 1 naming the field, and
#      home-render.sh renders the page WITHOUT the section and says why in one line
#   4. the numbers match the results file: every number in each rendered example (its failure, rule and result) is one the battery results hold for
#      that record (successes, runs, lift and interval in points, the battery id); PLANTED CONTROL: one changed
#      success count makes why-render.py exit 1 ("differs from results.json") and the section is left out
#   5. no internal names: the shipped seed scanner's text scan (/seed/scan.py: denylisted names by digest,
#      identifiers, hostnames, addresses, secrets) finds nothing in why.json, results.json or the rendered section;
#      PLANTED CONTROL: an EC2 host name added to an example is found
#   6. evidence-backed examples show no number: they render after the measured ones, in why.json's order, under a
#      heading that says they are evidence-backed and not measured, and no rendered evidence card holds a number such
#      as '9 of 9', '+40 points' or '80%'; PLANTED CONTROLS: an evidence example without its evidence, one that carries
#      a lift, and one with '9 of 9' in its text each make why-render.py exit 1 naming the problem

D=/tmp/knowledge-why-smoke
rm -rf "${D:?}"
mkdir -p "${D}"
BASE_DIR="$(cd "$(dirname "$0")" && pwd)"
AGENT_DIR="${BASE_DIR%/}/agent"
EV=${WHY_EVIDENCE_DIR:-${BASE_DIR%/}/knowledge/evidence}
SEED_DIR=${SEED_DIR:-${BASE_DIR%/}/seed}
export UI_DIR=${D}/ui UI_LISTEN_HOST=127.0.0.1 UI_LOGLEARNER=true UI_PLANE=false
fail() { echo "Test-knowledge-why FAILED: $1"; exit 1; }

# --- 1. syntax and schemas ---
bash -n "${AGENT_DIR}/home-render.sh" || fail "bash -n home-render.sh"
python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' "${AGENT_DIR}/why-render.py" || fail "why-render.py does not parse"
python3 - "${EV}/why.json" "${EV}/results.json" << 'PY' || fail "why.json or results.json is not valid or lacks its schema"
import json, sys
w, r = json.load(open(sys.argv[1])), json.load(open(sys.argv[2]))
assert w["schema"] == "aws-do-agent-why/1" and r["schema"] == "aws-do-agent-why-results/1"
PY
echo "ok 1 - syntax and schemas"

# --- 2. renders from the JSON ---
WHY_JSON=${EV}/why.json bash "${AGENT_DIR}/home-render.sh" > "${D}/render.log" 2>&1 || fail "home-render.sh: $(tail -3 "${D}/render.log")"
# the rendered page (home-render.sh writes it to <UI_DIR>/home/site)
HOME_OUT=${UI_DIR}/home
PAGE=${HOME_OUT}/site/index.html
python3 - "${PAGE}" "${EV}/why.json" << 'PY' > "${D}/check2.log" 2>&1 || fail "the section does not match why.json: $(tail -2 "${D}/check2.log")"
import html, json, re, sys
page, why = open(sys.argv[1]).read(), json.load(open(sys.argv[2]))
assert page.count('id="why-this-matters"') == 1, "section count"
assert page.index('id="why-this-matters"') > page.rindex('<ul class="tiles">'), "the section is not below every tile group"
got = re.findall(r'<li class="why-ex[^"]*" data-record="([^"]+)" data-battery="([^"]+)"', page)
want = [(e["record_id"], e["battery"]) for e in why["examples"]]
assert got == want, f"examples {got} != {want}"
for e in why["examples"]:
    assert html.escape(e["failure"]) in page and html.escape(e["rule"]) in page, e["record_id"]
ev = re.findall(r'<li class="why-ev[^"]*" data-record="([^"]+)">', page)
assert ev == [e["record_id"] for e in why.get("evidence_examples", [])], f"evidence examples {ev}"
for e in why.get("evidence_examples", []):
    assert all(html.escape(e[k]) in page for k in ("area", "failure", "rule", "evidence")), e["record_id"]
if ev:
    assert page.index('class="why-ev-h"') > page.rindex('<li class="why-ex'), "the evidence list is not after the measured one"
    assert "evidence-backed, not measured" in page, "the evidence heading"
print(f"{len(got)} measured and {len(ev)} evidence-backed examples")
PY
# the link to Learned rules carries the title of the tile that opens the same page, so a renamed tile cannot leave it behind
link_names_tile()
{
	python3 - "$1" << 'PY'
import re, sys
page = open(sys.argv[1]).read()
link = re.findall(r'<a class="why-ml" data-host="loglearner" data-path="/learnings"[^>]*>([^<]+)</a>', page)
tile = re.findall(r'<li class="tile" data-host="loglearner" [^>]*data-path="/learnings"[^>]*><span class="dot"></span><a [^>]*>([^<]+)</a>', page)
assert len(link) == 1 and len(tile) == 1, f"{len(link)} link(s) and {len(tile)} tile(s) open /learnings"
assert link == tile, f"the link says '{link[0]}', the tile is '{tile[0]}'"
print(f"the link names the {tile[0]} tile")
PY
}
link_names_tile "${PAGE}" > "${D}/link.log" 2>&1 || fail "the Why link: $(tail -1 "${D}/link.log")"
# PLANTED CONTROL: a renderer whose link names another title
sed 's#rel="opener">Learned rules</a>#rel="opener">Rules bank</a>#' "${AGENT_DIR}/why-render.py" > "${D}/why-render-renamed.py"
grep -q 'rel="opener">Rules bank</a>' "${D}/why-render-renamed.py" || fail "the planted renderer was not built"
WHY_RENDER=${D}/why-render-renamed.py WHY_JSON=${EV}/why.json bash "${AGENT_DIR}/home-render.sh" > "${D}/render-renamed.log" 2>&1 \
	|| fail "home-render.sh with the planted renderer: $(tail -3 "${D}/render-renamed.log")"
link_names_tile "${PAGE}" > "${D}/link-renamed.log" 2>&1 && fail "PLANTED CONTROL: a link that names another title passed"
grep -q "the link says 'Rules bank'" "${D}/link-renamed.log" || fail "the planted link was not named: $(tail -1 "${D}/link-renamed.log")"
echo "ok 2 - the section renders from why.json below every tile group: $(cat "${D}/check2.log"); $(cat "${D}/link.log"); planted control: a link that names another title fails"

# --- 3. planted control: a missing field ---
python3 - "${EV}/why.json" "${D}/why-norule.json" << 'PY'
import json, sys
w = json.load(open(sys.argv[1])); del w["examples"][0]["rule"]; json.dump(w, open(sys.argv[2], "w"))
PY
cp "${EV}/results.json" "${D}/results.json"
python3 "${AGENT_DIR}/why-render.py" --json "${D}/why-norule.json" > "${D}/norule.out" 2> "${D}/norule.err" && fail "PLANTED CONTROL: an example without its rule rendered"
grep -q "missing rule" "${D}/norule.err" || fail "the missing field was not named: $(cat "${D}/norule.err")"
WHY_JSON=${D}/why-norule.json bash "${AGENT_DIR}/home-render.sh" > "${D}/render-norule.log" 2>&1
grep -q 'id="why-this-matters"' "${PAGE}" && fail "PLANTED CONTROL: the page kept the section for a broken why.json"
grep -q "Why this matters section is left out" "${D}/render-norule.log" || fail "home-render.sh did not say why the section is missing"
echo "ok 3 - planted control: a missing field fails ($(head -1 "${D}/norule.err")) and the page renders without the section"

# --- 4. the numbers match the results file ---
WHY_JSON=${EV}/why.json bash "${AGENT_DIR}/home-render.sh" > /dev/null 2>&1
python3 - "${PAGE}" "${EV}/results.json" << 'PY' > "${D}/check4.log" 2>&1 || fail "a rendered number is not in the results file: $(tail -2 "${D}/check4.log")"
import html, json, re, sys
page, res = open(sys.argv[1]).read(), json.load(open(sys.argv[2]))
n = 0
for rid, bat, body in re.findall(r'<li class="why-ex[^"]*" data-record="([^"]+)" data-battery="([^"]+)">(.*?)</li>', page, re.S):
    r = res["batteries"][bat]["per_record"][rid]
    allowed = {r["ctl"]["success"], r["ctl"]["n"], r["trt"]["success"], r["trt"]["n"], round(100 * r["lift"]),
               round(100 * r["ci95"][0]), round(100 * r["ci95"][1]), 95} | {int(x) for x in re.findall(r"\d+", bat)}
    text = html.unescape(re.sub(r"<[^>]+>", " ", body))   # the whole example as read: failure, rule and numbers
    shown = {int(x) for x in re.findall(r"(?<![A-Za-z0-9_])[+-]?\d+(?![A-Za-z_])", text)}
    bad = shown - allowed - {-x for x in allowed}
    assert not bad, f"{rid}: {sorted(bad)} not in its results"
    n += 1
assert n > 0, "no example checked"
print(f"{n} examples checked")
PY
python3 - "${EV}/why.json" "${D}/why-wrong.json" << 'PY'
import json, sys
w = json.load(open(sys.argv[1])); w["examples"][0]["treatment"]["success"] += 1; json.dump(w, open(sys.argv[2], "w"))
PY
python3 "${AGENT_DIR}/why-render.py" --json "${D}/why-wrong.json" > /dev/null 2> "${D}/wrong.err" && fail "PLANTED CONTROL: a changed number rendered"
grep -q "differs from results.json" "${D}/wrong.err" || fail "the mismatch was not named: $(cat "${D}/wrong.err")"
echo "ok 4 - every rendered number is in the results file ($(cat "${D}/check4.log")); planted control: a changed count fails"

# --- 5. no internal names ---
python3 - "${SEED_DIR}" "${EV}/why.json" "${EV}/results.json" "${PAGE}" << 'PY' > "${D}/check5.log" 2>&1 || fail "the scan found something: $(tail -3 "${D}/check5.log")"
import re, sys
sys.path.insert(0, sys.argv[1]); import scan
findings = []
for p in sys.argv[2:4]:
    scan.scan_text(p, open(p).read(), findings)
sec = re.search(r'<section class="why".*?</section>', open(sys.argv[4]).read(), re.S).group(0)
scan.scan_text("section", re.sub(r"<[^>]+>", " ", sec), findings)
scope = [f for f in findings if ": scope:" not in f]
assert not scope, scope[:5]
print("0 findings")
PY
python3 - "${SEED_DIR}" "${EV}/why.json" << 'PY' > "${D}/check5b.log" 2>&1 && fail "PLANTED CONTROL: an EC2 host name in why.json was not found"
import json, sys
sys.path.insert(0, sys.argv[1]); import scan
w = json.load(open(sys.argv[2]))
host = "ip-" + "-".join(["10", "1", "2", "3"]) + ".ec2" + ".internal"   # assembled at run time: no file holds the shape
w["examples"][0]["failure"] += " on " + host
findings = []
scan.scan_text("why.json", json.dumps(w, indent=1), findings)
sys.exit(1 if findings else 0)
PY
echo "ok 5 - no internal names in why.json, results.json or the section; planted control: a host name is found"

# --- 6. evidence-backed examples show no number ---
python3 - "${PAGE}" "${EV}/why.json" << 'PY' > "${D}/check6.log" 2>&1 || fail "an evidence card shows a number: $(tail -2 "${D}/check6.log")"
import html, json, re, sys
page, why = open(sys.argv[1]).read(), json.load(open(sys.argv[2]))
cards = re.findall(r'<li class="why-ev[^"]*" data-record="[^"]+">(.*?)</li>', page, re.S)
assert len(cards) == len(why.get("evidence_examples", [])) > 0, f"{len(cards)} evidence cards"
num = re.compile(r"\b\d+\s+of\s+\d+\b|[+-]?\b\d+\s*points?\b|\d+(?:\.\d+)?\s*%|why-num|hs-stat")
for c in cards:
    m = num.search(c) or num.search(html.unescape(re.sub(r"<[^>]+>", " ", c)))
    assert not m, f"'{m.group(0)}' in an evidence card"
print(f"{len(cards)} evidence cards, no number")
PY
for CASE in noevidence lift count; do
	python3 - "${EV}/why.json" "${D}/why-${CASE}.json" "${CASE}" << 'PY'
import json, sys
w = json.load(open(sys.argv[1])); e = w["evidence_examples"][0]
if sys.argv[3] == "noevidence":
    del e["evidence"]
elif sys.argv[3] == "lift":
    e["lift"] = 0.5
else:
    e["evidence"] += " The rule was right 9 of 9 times."
json.dump(w, open(sys.argv[2], "w"))
PY
	python3 "${AGENT_DIR}/why-render.py" --json "${D}/why-${CASE}.json" > /dev/null 2> "${D}/${CASE}.err" && fail "PLANTED CONTROL: an evidence example (${CASE}) rendered"
done
grep -q "evidence example 1: missing evidence" "${D}/noevidence.err" || fail "the missing evidence was not named: $(cat "${D}/noevidence.err")"
grep -q "evidence example 1: carries lift" "${D}/lift.err" || fail "the lift was not named: $(cat "${D}/lift.err")"
grep -q "measured-looking number '9 of 9'" "${D}/count.err" || fail "the count was not named: $(cat "${D}/count.err")"
echo "ok 6 - evidence-backed examples show no number ($(cat "${D}/check6.log")); planted controls: a missing evidence, a lift and a count each fail"
echo "Test-knowledge-why succeeded"
