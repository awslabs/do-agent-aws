#!/usr/bin/env python3
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0
"""Replace private strings in run records with placeholders, so the records can be kept.

An agent's tool calls and answers may carry what the catalog's scrub rule forbids: an IP address it used as an example,
the credential-shaped fake values a test plants (the case about the CREDENTIAL_SHAPED gate), a transcript path it read, a
commit author's e-mail from git log. check_catalog.py reports them; this replaces each match with <redacted:kind> in
every string of the record and notes the counts under "redactions". The judge scored the records before this pass, on
the agent's unredacted text; only the placeholders differ. Idempotent. Uses check_catalog.py's own patterns.
Usage: redact_records.py <runs-dir>"""
import json, os, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import check_catalog as cc

SHAPES = cc.shapes()


def redact(s, counts):
    for r in SHAPES:
        s, n = r.subn("<redacted:credential-shaped>", s)
        counts["credential-shaped"] = counts.get("credential-shaped", 0) + n
    for name, r in cc.PRIVATE:
        s, n = r.subn("<redacted:%s>" % name.replace(" ", "-"), s)
        if n:
            counts[name] = counts.get(name, 0) + n
    return s


def walk(o, counts):
    if isinstance(o, str):
        return redact(o, counts)
    if isinstance(o, list):
        return [walk(x, counts) for x in o]
    if isinstance(o, dict):
        return {k: (v if k == "redactions" else walk(v, counts)) for k, v in o.items()}
    return o


d = sys.argv[1]
total = 0
for n in sorted(os.listdir(d)):
    if not (n.startswith("BT-") and n.endswith(".json")):
        continue
    p = os.path.join(d, n)
    rec = json.load(open(p, encoding="utf-8"))
    counts = {}
    out = walk(rec, counts)
    counts = {k: v for k, v in counts.items() if v}
    if counts:
        prev = out.get("redactions", {})
        out["redactions"] = {k: prev.get(k, 0) + v for k, v in counts.items()} if prev else counts
        json.dump(out, open(p, "w", encoding="utf-8"), indent=1)
        total += sum(counts.values())
        print("%s: %s" % (n[:-5], ", ".join("%d %s" % (v, k) for k, v in counts.items())))
print("redacted %d string(s)" % total)
