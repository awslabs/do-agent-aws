#!/usr/bin/env python3
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0
"""Every evidence quote of every catalog case is present, verbatim, in the document its locator names.

Usage: verify_quotes.py <backtests.json> [--roots name=dir ...] [id ...]
Fetches GitHub locators with gh (a PR body, a review comment #discussion_r<id>, an issue comment #issuecomment-<id>, a
review #pullrequestreview-<id>, an issue, a file at a commit blob/<ref>/<path>, a commit), and reads pack:/repo: paths
from their roots (--roots pack=<alex-workstreams dir> repo=<this checkout>; a :<line> suffix is dropped; a quote from a
JSON record is matched against the decoded record text too). Whitespace is collapsed on both sides; nothing else is
normalised. Prints one line per evidence item and exits 1 when any quote is missing or a locator cannot be fetched.
Writes <backtests.json>.quotes-verified.json beside the catalog: per item the locator, ok, and a sha256 prefix of the
fetched text, the record of the check. Needs gh signed in for the private repositories some cases cite."""
import base64, hashlib, json, os, re, subprocess, sys

args = sys.argv[1:]
cat_path = args.pop(0)
roots = {}
only = set()
while args:
    a = args.pop(0)
    if a == "--roots":
        while args and "=" in args[0]:
            k, v = args.pop(0).split("=", 1); roots[k] = v
    else:
        only.add(a)
cat = json.load(open(cat_path))
cache = {}


def gh(path):
    if path in cache:
        return cache[path]
    r = subprocess.run(["gh", "api", path], capture_output=True, text=True, timeout=120)
    if r.returncode != 0:
        raise RuntimeError("gh api %s: %s" % (path, r.stderr.strip()[:200]))
    cache[path] = r.stdout
    return r.stdout


def fetch(loc):
    if loc.startswith("https://github.com/"):
        m = re.match(r"https://github.com/([^/]+)/([^/]+)/pull/(\d+)(?:#(\w+)[-_]r?(\d+))?$", loc)
        if m:
            o, r, n, kind, cid = m.groups()
            if not kind:
                return json.loads(gh("repos/%s/%s/pulls/%s" % (o, r, n)))["body"]
            if kind == "discussion":
                return json.loads(gh("repos/%s/%s/pulls/comments/%s" % (o, r, cid)))["body"]
            if kind == "issuecomment":
                return json.loads(gh("repos/%s/%s/issues/comments/%s" % (o, r, cid)))["body"]
            if kind == "pullrequestreview":
                return json.loads(gh("repos/%s/%s/pulls/%s/reviews/%s" % (o, r, n, cid)))["body"]
        m = re.match(r"https://github.com/([^/]+)/([^/]+)/issues/(\d+)(?:#issuecomment-(\d+))?$", loc)
        if m:
            o, r, n, cid = m.groups()
            if cid:
                return json.loads(gh("repos/%s/%s/issues/comments/%s" % (o, r, cid)))["body"]
            return json.loads(gh("repos/%s/%s/issues/%s" % (o, r, n)))["body"]
        m = re.match(r"https://github.com/([^/]+)/([^/]+)/blob/([^/]+)/([^#]+)(?:#L\d+(?:-L\d+)?)?$", loc)
        if m:
            o, r, ref, path = m.groups()
            j = json.loads(gh("repos/%s/%s/contents/%s?ref=%s" % (o, r, path, ref)))
            return base64.b64decode(j["content"]).decode("utf-8", "replace")
        m = re.match(r"https://github.com/([^/]+)/([^/]+)/commit/([0-9a-f]+)$", loc)
        if m:
            o, r, sha = m.groups()
            j = json.loads(gh("repos/%s/%s/commits/%s" % (o, r, sha)))
            return j["commit"]["message"] + "\n" + "\n".join(f.get("patch", "") for f in j.get("files", []))
        raise RuntimeError("unsupported GitHub locator shape")
    if ":" in loc and loc.split(":", 1)[0] in roots:
        name, path = loc.split(":", 1)
        path = re.sub(r"(#.*|:\d+(-\d+)?)$", "", path)
        text = open(os.path.join(roots[name], path), encoding="utf-8", errors="replace").read()
        if path.endswith((".jsonl", ".json")):
            # a quote from a JSON record is written as the record reads, not with the file's \" escapes: append the
            # decoded string values so either form matches
            decoded = []
            for line in text.splitlines():
                try:
                    obj = json.loads(line)
                except Exception:
                    continue
                stack = [obj]
                while stack:
                    o = stack.pop()
                    if isinstance(o, str):
                        decoded.append(o)
                    elif isinstance(o, dict):
                        stack.extend(o.values())
                    elif isinstance(o, list):
                        stack.extend(o)
            text += "\n" + "\n".join(decoded)
        return text
    raise RuntimeError("no root for locator")


def norm(s):
    return re.sub(r"\s+", " ", s).strip()


rc, results = 0, []
for bt in cat:
    if only and bt["id"] not in only:
        continue
    for e in bt["evidence"]:
        loc, quote = e.split(" :: ", 1)
        loc = loc.strip()
        try:
            text = fetch(loc)
            ok = norm(quote) in norm(text)
            digest = hashlib.sha256(text.encode()).hexdigest()[:16]
            err = ""
        except Exception as ex:
            ok, digest, err = False, "", str(ex)[:160]
        results.append({"id": bt["id"], "locator": loc, "ok": ok, "sha256_16": digest, "error": err})
        print("%s %s %s%s" % ("ok     " if ok else "MISSING", bt["id"], loc[:110], (" (%s)" % err) if err else ""))
        rc |= 0 if ok else 1
out_path = cat_path + ".quotes-verified.json"
if only and os.path.isfile(out_path):   # an id filter re-checks some cases and keeps the other cases' rows
    kept = [r for r in json.load(open(out_path)) if r["id"] not in only]
    results = sorted(kept + results, key=lambda r: (int(r["id"].split("-")[1]), r["locator"]))
json.dump(results, open(out_path, "w"), indent=1)
print("%d evidence items checked, %d verbatim, %d missing" % (len(results), sum(r["ok"] for r in results), sum(not r["ok"] for r in results)))
sys.exit(rc)
