#!/usr/bin/env python3
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0
"""Every case of a backtest catalog can be run and judged, is cited to its system of record, and carries nothing private.

A finding names the case and the rule (one line each, `<id> <rule>: <text>`). The rules:

  keys        the required keys with the right types; an id BT-NN, unique; a unique title; a known class
  rubric      must_pass non-empty and a subset of rubric; every rubric line distinct in its first 40 characters (the
              judge, judge_backtests.py, matches a judge's criterion to the catalog's by that prefix)
  prompt      at least two answer_markers declared (strings that would give the answer away) and none of them in the
              prompt (case-insensitive); the prompt is the symptoms only
  evidence    at least one item, each `<locator> :: <quote>` with a quote of 20+ characters; a locator is an https URL
              or a prefixed path pack:<path> (the alex-workstreams package) or repo:<path> (this repository), optionally with
              a :<line> or :<first>-<last> suffix; with --roots name=dir the prefixed paths must exist
  controls    controls.pass and controls.fail present, 80+ characters each, different
  scrub       nothing private anywhere in the catalog or in the control and run records: a credential-shaped string
              (to/sandbox/test/credential-shapes.txt), a bare 12-digit number (an account id), an IPv4 address other than
              loopback, an ip-N-N-N-N / compute.internal / compute.amazonaws.com hostname, an e-mail address (example.com
              and example.invalid excepted), a /home/<user>/ path, a ~/.claude/projects path or a transcript id
  separation  with --controls <dir>: <dir>/pass/scores.json has the case PASS and <dir>/fail/scores.json has it FAIL -
              the judge separates the ground truth from the recorded wrong answer; a case missing from either is unproven
  run         with --runs <dir>: the case has a run record that ended at the prompt ("idle") and a scores.json row whose
              two judge summaries are neither an error nor an unparseable reply

Usage: check_catalog.py <backtests.json> [--controls <dir>] [--runs <dir>] [--roots name=dir ...]
       check_catalog.py <backtests.json> --self-test
         plants one defect per rule into a copy of the given catalog (and into synthetic scores for separation and run);
         each plant must be the ONLY finding and name its case and rule, and the unplanted copy must be clean. A
         credential-shaped string is assembled at run time, never written as a literal.
Exit 0 clean, 1 findings, 2 usage. The run and separation rules are skipped (and said so) without their directories.
"""
import copy, json, os, re, sys, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
REQUIRED = {"id": str, "title": str, "workstream": str, "class": str, "live": bool, "prompt": str, "ground_truth": str,
            "evidence": list, "rubric": list, "must_pass": list, "cost_risk": str, "est_time": str,
            "answerable_from": str, "answer_markers": list, "controls": dict}
CLASSES = {"diagnosis", "build", "benchmark", "fault-tolerance", "multi-framework", "tooling", "live"}
LOCATOR = re.compile(r"^(https://\S+|pack:\S+|repo:\S+)$")
SHAPES_FILE = os.path.join(REPO, "to", "sandbox", "test", "credential-shapes.txt")


def shapes():
    out = []
    if os.path.isfile(SHAPES_FILE):
        for line in open(SHAPES_FILE, encoding="utf-8"):
            line = line.strip()
            if line:
                out.append(re.compile(line.replace("[[:space:]]", r"\s")))
    return out


PRIVATE = [
    ("account id", re.compile(r"(?<![0-9A-Za-z.\-,])\d{12}(?![0-9A-Za-z.\-,])")),
    ("ipv4 address", re.compile(r"(?<![\d.])(?!127\.0\.0\.1\b)(?!0\.0\.0\.0\b)(?:25[0-5]|2[0-4]\d|1?\d?\d)(?:\.(?:25[0-5]|2[0-4]\d|1?\d?\d)){3}(?![\d.])")),
    ("hostname", re.compile(r"\bip-\d{1,3}-\d{1,3}-\d{1,3}-\d{1,3}\b|\.compute\.internal\b|\.compute\.amazonaws\.com\b|\bec2-\d{1,3}-\d{1,3}-\d{1,3}-\d{1,3}\.")),
    ("e-mail", re.compile(r"\b[A-Za-z0-9._%+-]+@(?!example\.(?:com|invalid)\b)[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b")),
    # a person's home directory on a host; /home/hindsight/ is the image's memory-API service account, whose install
    # path shows up in the agent's tool output and names nobody
    ("home path", re.compile(r"/home/(?!hindsight/)[A-Za-z0-9_-]+/|/Users/[A-Za-z0-9_-]+/")),
    ("transcript path", re.compile(r"(?:~|/root|/home/[^/\s\"]+)/\.claude/projects/|\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}(?:\.jsonl\b|/tool-results/)")),
]


def strings_of(obj, out):
    if isinstance(obj, str):
        out.append(obj)
    elif isinstance(obj, list):
        for x in obj:
            strings_of(x, out)
    elif isinstance(obj, dict):
        for v in obj.values():
            strings_of(v, out)
    return out


def private_hits(text, shape_res):
    hits = []
    for r in shape_res:
        if r.search(text):
            hits.append("credential-shaped string")
            break
    for name, r in PRIVATE:
        m = r.search(text)
        if m:
            hits.append("%s %r" % (name, m.group(0)[:3] + "..." ))
    return hits


def check_cases(cat, roots):
    f = []
    ids, titles = {}, {}
    for i, bt in enumerate(cat):
        cid = bt.get("id") if isinstance(bt, dict) else None
        tag = cid if isinstance(cid, str) else "case#%d" % i
        if not isinstance(bt, dict):
            f.append((tag, "keys", "not an object")); continue
        for k, t in REQUIRED.items():
            if k not in bt:
                f.append((tag, "keys", "missing %s" % k))
            elif not isinstance(bt[k], t):
                f.append((tag, "keys", "%s is not %s" % (k, t.__name__)))
        if isinstance(cid, str):
            if not re.fullmatch(r"BT-\d{2,3}", cid):
                f.append((tag, "keys", "id is not BT-NN"))
            if cid in ids:
                f.append((tag, "keys", "duplicate id"))
            ids[cid] = True
        t = bt.get("title")
        if isinstance(t, str):
            if t in titles:
                f.append((tag, "keys", "duplicate title %r" % t))
            titles[t] = True
        if bt.get("class") not in CLASSES:
            f.append((tag, "keys", "class %r not in %s" % (bt.get("class"), sorted(CLASSES))))
        rubric, must = bt.get("rubric") or [], bt.get("must_pass") or []
        if isinstance(rubric, list) and isinstance(must, list):
            if not must:
                f.append((tag, "rubric", "must_pass is empty"))
            for c in must:
                if c not in rubric:
                    f.append((tag, "rubric", "must_pass line not in rubric: %r" % str(c)[:60]))
            seen = {}
            for c in rubric:
                k = str(c)[:40]
                if k in seen:
                    f.append((tag, "rubric", "two rubric lines share their first 40 characters: %r" % k))
                seen[k] = True
        prompt, markers = bt.get("prompt") or "", bt.get("answer_markers") or []
        if isinstance(markers, list):
            if len(markers) < 2:
                f.append((tag, "prompt", "fewer than two answer_markers declared"))
            for m in markers:
                if isinstance(m, str) and m.lower() in prompt.lower():
                    f.append((tag, "prompt", "the prompt carries the answer marker %r" % m))
        ev = bt.get("evidence") or []
        if isinstance(ev, list):
            if not ev:
                f.append((tag, "evidence", "no evidence"))
            for e in ev:
                if not isinstance(e, str) or " :: " not in e:
                    f.append((tag, "evidence", "not `<locator> :: <quote>`: %r" % str(e)[:60])); continue
                loc, quote = e.split(" :: ", 1)
                if not LOCATOR.match(loc.strip()):
                    f.append((tag, "evidence", "locator is not an https URL, pack:<path> or repo:<path>: %r" % loc[:60]))
                elif len(quote.strip()) < 20:
                    f.append((tag, "evidence", "quote shorter than 20 characters for %r" % loc[:60]))
                elif ":" in loc and loc.split(":", 1)[0] in roots:
                    name, path = loc.split(":", 1)
                    path = re.sub(r"(#.*|:\d+(-\d+)?)$", "", path)   # a #fragment or a :line / :first-last suffix
                    if not os.path.exists(os.path.join(roots[name], path)):
                        f.append((tag, "evidence", "%s path does not exist under its root: %r" % (name, path)))
        ctl = bt.get("controls") if isinstance(bt.get("controls"), dict) else {}
        p, q = ctl.get("pass"), ctl.get("fail")
        for name, v in (("pass", p), ("fail", q)):
            if not isinstance(v, str) or len(v) < 80:
                f.append((tag, "controls", "controls.%s missing or shorter than 80 characters" % name))
        if isinstance(p, str) and isinstance(q, str) and p.strip() == q.strip():
            f.append((tag, "controls", "the pass and fail controls are the same text"))
    return f


def check_scrub(cat, dirs):
    f, shape_res = [], shapes()
    for bt in cat:
        tag = bt.get("id", "?") if isinstance(bt, dict) else "?"
        for s in strings_of(bt, []):
            for h in private_hits(s, shape_res):
                f.append((tag, "scrub", "catalog text carries a %s" % h))
    for d in dirs:
        if not d or not os.path.isdir(d):
            continue
        for root, _, names in os.walk(d):
            for n in sorted(names):
                if not n.endswith(".json"):
                    continue
                path = os.path.join(root, n)
                try:
                    obj = json.load(open(path, encoding="utf-8"))
                except Exception as e:
                    f.append((n, "scrub", "unreadable JSON %s: %s" % (path, e))); continue
                for s in strings_of(obj, []):
                    for h in private_hits(s, shape_res):
                        f.append((n[:-5] if n.startswith("BT-") else n, "scrub", "%s carries a %s" % (os.path.relpath(path, d), h)))
    return f


def load_scores(path):
    try:
        return {r["id"]: r for r in json.load(open(path, encoding="utf-8"))}
    except Exception:
        return None


def check_separation(cat, cdir):
    f = []
    ps, fs = load_scores(os.path.join(cdir, "pass", "scores.json")), load_scores(os.path.join(cdir, "fail", "scores.json"))
    if ps is None or fs is None:
        return [("catalog", "separation", "no %s/pass/scores.json and %s/fail/scores.json to read" % (cdir, cdir))]
    for bt in cat:
        cid = bt.get("id")
        p, q = ps.get(cid), fs.get(cid)
        if not p or not q:
            f.append((cid, "separation", "no judged control (%s)" % ("pass" if not p else "fail"))); continue
        if p.get("verdict") != "PASS":
            f.append((cid, "separation", "the ground truth given as the answer is %s, not PASS (%s)" % (p.get("verdict"), p.get("score"))))
        if q.get("verdict") != "FAIL":
            f.append((cid, "separation", "the recorded wrong answer is %s, not FAIL (%s)" % (q.get("verdict"), q.get("score"))))
    return f


def check_runs(cat, rdir):
    f = []
    sc = load_scores(os.path.join(rdir, "scores.json"))
    if sc is None:
        return [("catalog", "run", "no %s/scores.json to read" % rdir)]
    for bt in cat:
        cid = bt.get("id")
        rec = os.path.join(rdir, "%s.json" % cid)
        if not os.path.isfile(rec):
            f.append((cid, "run", "no run record")); continue
        try:
            end = json.load(open(rec, encoding="utf-8")).get("end")
        except Exception as e:
            f.append((cid, "run", "unreadable run record: %s" % e)); continue
        if end != "idle":
            f.append((cid, "run", "the run did not end at the agent's prompt (end=%r)" % end))
        row = sc.get(cid)
        if not row:
            f.append((cid, "run", "no judge row in scores.json")); continue
        for m, s in (row.get("judges") or {}).items():
            if not isinstance(s, str) or not s.strip() or s.startswith("ERROR") or s.startswith("unparseable"):
                f.append((cid, "run", "judge %s did not score the run: %r" % (m, (s or "")[:60])))
    return f


def check(cat, roots, cdir=None, rdir=None):
    f = check_cases(cat, roots) + check_scrub(cat, [cdir, rdir])
    if cdir:
        f += check_separation(cat, cdir)
    if rdir:
        f += check_runs(cat, rdir)
    return f


def self_test(cat, roots):
    base = check(cat, roots)
    if base:
        for tag, rule, text in base:
            print("%s %s: %s" % (tag, rule, text))
        print("check_catalog self-test FAILED: the unplanted catalog has %d finding(s), so no plant can be the only one" % len(base))
        return 1
    if not cat:
        print("check_catalog self-test FAILED: an empty catalog proves nothing")
        return 1
    cid = cat[0]["id"]
    akia = "AKIA" + "Q" * 16                    # assembled at run time: the tree never carries the shape itself
    twelve = "4" + "0" * 11
    plants = [   # (rule, the tag the finding must carry, the plant)
        ("keys", cid, lambda c: c[0].pop("class")),
        ("keys", "XX-1", lambda c: c[0].__setitem__("id", "XX-1")),   # a bad id is reported under the id as written
        ("rubric", cid, lambda c: c[0]["must_pass"].append("a line the rubric does not have")),
        ("rubric", cid, lambda c: c[0]["rubric"].append(c[0]["rubric"][0])),
        ("prompt", cid, lambda c: c[0].__setitem__("prompt", c[0]["prompt"] + " " + c[0]["answer_markers"][0])),
        ("prompt", cid, lambda c: c[0].__setitem__("answer_markers", c[0]["answer_markers"][:1])),
        ("evidence", cid, lambda c: c[0].__setitem__("evidence", [])),
        ("evidence", cid, lambda c: c[0].__setitem__("evidence", ["a note without a locator"])),
        ("evidence", cid, lambda c: c[0].__setitem__("evidence", ["ftp://x/y :: " + "a quote long enough to pass the length rule"])),
        ("controls", cid, lambda c: c[0]["controls"].__setitem__("fail", c[0]["controls"]["pass"])),
        ("controls", cid, lambda c: c[0]["controls"].__setitem__("pass", "short")),
        ("scrub", cid, lambda c: c[0].__setitem__("ground_truth", c[0]["ground_truth"] + " key " + akia)),
        ("scrub", cid, lambda c: c[0].__setitem__("ground_truth", c[0]["ground_truth"] + " account " + twelve)),
        ("scrub", cid, lambda c: c[0]["evidence"].append("https://example.com/x :: the node ip-10-" + "1-2-3 answered the probe")),
        ("scrub", cid, lambda c: c[0].__setitem__("title", c[0]["title"] + " (seen in ~/.claude/projects/x)")),
        ("scrub", cid, lambda c: c[0].__setitem__("title", c[0]["title"] + " (seen in /root/.claude/projects/-wd/x)")),
    ]
    rc = 0
    for rule, tag, plant in plants:
        c = copy.deepcopy(cat)
        plant(c)
        got = sorted(set((t, r) for t, r, _ in check(c, roots)))
        if got != [(tag, rule)]:
            print("check_catalog self-test FAILED: planted a %s defect on %s, findings %r" % (rule, cid, got)); rc = 1
        else:
            print("self-test: %-10s defect planted on %s -> the only finding, rule %s" % (rule, cid, rule))
    # separation and run on synthetic scores: everything right, then one case flipped
    with tempfile.TemporaryDirectory(prefix="check-catalog-") as tmp:
        cdir, rdir = os.path.join(tmp, "controls"), os.path.join(tmp, "runs")
        for kind, verdict in (("pass", "PASS"), ("fail", "FAIL")):
            os.makedirs(os.path.join(cdir, kind))
            json.dump([{"id": b["id"], "verdict": verdict, "score": "1/1"} for b in cat], open(os.path.join(cdir, kind, "scores.json"), "w"))
        os.makedirs(rdir)
        for b in cat:
            json.dump({"id": b["id"], "end": "idle", "final": "x", "all_text": "x", "tool_calls": [], "secs": 1}, open(os.path.join(rdir, b["id"] + ".json"), "w"))
        json.dump([{"id": b["id"], "verdict": "PASS", "judges": {"opus": "ok", "astra": "ok"}} for b in cat], open(os.path.join(rdir, "scores.json"), "w"))
        got = sorted(set((t, r) for t, r, _ in check(cat, roots, cdir, rdir)))
        if got:
            print("check_catalog self-test FAILED: right controls and runs give findings %r" % got); rc = 1
        else:
            print("self-test: right controls and runs for every case -> no finding")
        flips = [
            ("separation", lambda: _flip(os.path.join(cdir, "pass", "scores.json"), cid, "verdict", "FAIL")),
            ("separation", lambda: _flip(os.path.join(cdir, "fail", "scores.json"), cid, "verdict", "PASS")),
            ("separation", lambda: _drop(os.path.join(cdir, "fail", "scores.json"), cid)),
            ("run", lambda: _flip(os.path.join(rdir, "scores.json"), cid, "judges", {"opus": "ok", "astra": "unparseable after 3 tries"})),
            ("run", lambda: _rewrite(os.path.join(rdir, cid + ".json"), "end", "timeout")),
            ("run", lambda: os.remove(os.path.join(rdir, cid + ".json"))),
            ("scrub", lambda: _rewrite(os.path.join(rdir, cid + ".json"), "final", "the role arn ends in " + twelve)),
        ]
        for rule, flip in flips:
            saved = {p: open(p).read() for p in _files(tmp)}
            flip()
            got = sorted(set((t, r) for t, r, _ in check(cat, roots, cdir, rdir)))
            if got != [(cid, rule)]:
                print("check_catalog self-test FAILED: planted a %s defect in the scores of %s, findings %r" % (rule, cid, got)); rc = 1
            else:
                print("self-test: %-10s defect planted in the scores/records of %s -> the only finding, rule %s" % (rule, cid, rule))
            for p, s in saved.items():
                open(p, "w").write(s)
    if rc == 0:
        print("check_catalog self-test ok: %d planted defects, each the only finding and under its own rule; the unplanted catalog of %d case(s) is clean" % (len(plants) + len(flips), len(cat)))
    return rc


def _files(d):
    return [os.path.join(r, n) for r, _, ns in os.walk(d) for n in ns]


def _flip(path, cid, key, value):
    rows = json.load(open(path))
    for r in rows:
        if r["id"] == cid:
            r[key] = value
    json.dump(rows, open(path, "w"))


def _drop(path, cid):
    rows = [r for r in json.load(open(path)) if r["id"] != cid]
    json.dump(rows, open(path, "w"))


def _rewrite(path, key, value):
    obj = json.load(open(path))
    obj[key] = value
    json.dump(obj, open(path, "w"))


def main(argv):
    if not argv or argv[0].startswith("--"):
        print(__doc__); return 2
    cat_path, args = argv[0], argv[1:]
    try:
        cat = json.load(open(cat_path, encoding="utf-8"))
    except Exception as e:
        print("check_catalog: cannot read %s: %s" % (cat_path, e)); return 2
    if not isinstance(cat, list) or not cat:
        print("check_catalog: %s holds no cases" % cat_path); return 2
    roots, cdir, rdir, selftest = {"repo": REPO}, None, None, False
    while args:
        a = args.pop(0)
        if a == "--controls":
            cdir = args.pop(0)
        elif a == "--runs":
            rdir = args.pop(0)
        elif a == "--roots":
            while args and "=" in args[0] and not args[0].startswith("--"):
                k, v = args.pop(0).split("=", 1); roots[k] = v
        elif a == "--self-test":
            selftest = True
        else:
            print(__doc__); return 2
    if selftest:
        return self_test(cat, roots)
    f = check(cat, roots, cdir, rdir)
    for tag, rule, text in f:
        print("%s %s: %s" % (tag, rule, text))
    skipped = [n for n, d in (("separation", cdir), ("run", rdir)) if not d]
    note = " (%s not checked: no directory given)" % " and ".join(skipped) if skipped else ""
    if f:
        print("check_catalog: %d finding(s) in %d case(s)%s" % (len(f), len(cat), note)); return 1
    print("check_catalog: %d case(s) keyed, rubric-matched, symptoms-only, cited, controlled and private-free%s" % (len(cat), note))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
