#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0

# Unit test of this repository's SQL hardening of the vendored LogLearner dashboard (opt/loglearner/VENDORED.md): the
# indexer (dashboard/indexer.py) and the store view (dashboard/app.py) quote each table name they read from a store's
# sqlite file as an SQL identifier, embedded quotes doubled, and every other statement of the two files is static, its
# filters bound parameters. A table name is data from the file: it must neither break nor change the statement. Each
# check FAILS on what it guards:
#   1. syntax
#   2. the indexer counts each table of two planted stores by its own rows: plain (3 rows),
#      plain" UNION SELECT 1000 -- (1 row) and a"b (2 rows); planted control: a copy of the two files that quotes the
#      name without doubling its quotes (the statement the release's own files build) counts the second table wrong and
#      loses a"b
#   3. the store view shows each of those tables under its own name, with its own rows and count, and no sqlite error;
#      planted control: the same copy shows an sqlite error instead of the tables
#   4. static: every statement of app.py and indexer.py is a constant, or an f-string whose only value is the quoted
#      table name, and each quoted table name doubles the embedded quotes; planted control: a filter, a table name and an
#      undoubled quote put into a statement are each flagged
# Test-local: /tmp/loglearner-sql-smoke (TEST_LOGLEARNER_SQL_DIR); never /wd.

LOGLEARNER_DIR=${LOGLEARNER_DIR:-/opt/loglearner}
APP="${LOGLEARNER_DIR}/dashboard/app.py"
INDEXER="${LOGLEARNER_DIR}/dashboard/indexer.py"
D=${TEST_LOGLEARNER_SQL_DIR:-/tmp/loglearner-sql-smoke}
fail() { echo "Test-loglearner-sql FAILED: $*"; exit 1; }
[ -f "${APP}" ] && [ -f "${INDEXER}" ] || { echo "Test-loglearner-sql skipped: no LogLearner dashboard at ${LOGLEARNER_DIR}/dashboard"; exit 0; }
mkdir -p "${D}/home" || fail "cannot create ${D}"

# 1. syntax
for F in "${APP}" "${INDEXER}"; do
	python3 -I -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' "${F}" || fail "1: ${F}"
done
echo "ok 1 - syntax"

# the checker: plant <dir> | index <dashboard dir> <index db> | view <dashboard dir> <index db>; one line out, rc 1 on a
# failed check (its line starts with CHECK-FAILED)
cat > "${D}/check.py" << 'PY'
import html, importlib.util, json, os, re, sqlite3, sys

TABLES = [("plain", ["p1", "p2", "p3"]), ('plain" UNION SELECT 1000 --', ["own"]), ('a"b', ["q1", "q2"])]
STORES = {"learned_instincts/instincts.sqlite": "flywheel/knowledge_base/learned_instincts/instincts.sqlite",
          "evaluation/candidates.sqlite": "flywheel/evaluation/candidates.sqlite"}
WANT = ["%s:%d" % (t, len(v)) for t, v in TABLES]


def ident(t):
    return '"%s"' % t.replace('"', '""')


def load(dash, name):
    spec = importlib.util.spec_from_file_location(name, os.path.join(dash, name + ".py"))
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


def failed(msg):
    print("CHECK-FAILED: " + msg)
    sys.exit(1)


mode = sys.argv[1]
if mode == "plant":
    for rel in STORES.values():
        f = os.path.join(sys.argv[2], rel)
        os.makedirs(os.path.dirname(f), exist_ok=True)
        if os.path.exists(f):
            os.remove(f)
        sq = sqlite3.connect(f)
        for t, vals in TABLES:
            sq.execute("CREATE TABLE %s (v TEXT)" % ident(t))
            sq.executemany("INSERT INTO %s VALUES (?)" % ident(t), [(v,) for v in vals])
        sq.commit()
        sq.close()
    sys.exit(0)

dash, index_db = sys.argv[2], sys.argv[3]
if mode == "index":
    indexer = load(dash, "indexer")
    if os.path.exists(index_db):
        os.remove(index_db)
    db = sqlite3.connect(index_db)
    db.executescript(indexer.SCHEMA)
    indexer.index_store(db)
    indexer.index_store_extras(db)
    db.commit()
    rows = {r[0]: (r[1], json.loads(r[2])) for r in db.execute("SELECT store, records, sample_keys FROM store_inventory")}
    for store in STORES:
        records, keys = rows.get(store, (None, None))
        if keys != WANT or records != sum(len(v) for _, v in TABLES):
            failed("%s counted %s (%s rows), want %s (6 rows)" % (store, keys, records, WANT))
    print("the indexer counts each table of the 2 stores by its own rows: %s" % ", ".join(WANT))
elif mode == "view":
    app = load(dash, "app")
    db = sqlite3.connect(index_db)
    db.row_factory = sqlite3.Row
    stores = db.execute("SELECT * FROM store_inventory ORDER BY kind, records DESC").fetchall()
    for store in STORES:
        page = app.knowledge_store_detail(db, {"store": [store]}, stores)
        err = re.search(r"sqlite error: ([^<]*)", page)
        if err:
            failed("the %s view shows the sqlite error %s" % (store, html.unescape(err.group(1))))
        sections = {}
        for sect in page.split("<h2>")[1:]:
            head, _, rest = sect.partition("</h2>")
            sections[html.unescape(head)] = [html.unescape(c) for c in re.findall(r"<td>(.*?)</td>", rest.split("<h2>")[0])]
        for t, vals in TABLES:
            head = "%s \u2014 %d rows (first 8)" % (t, len(vals))   # the heading app.py writes, its em dash escaped
            if sections.get(head) != vals:
                failed("the %s view shows %r under %r, want %r (its sections: %s)"
                       % (store, sections.get(head), head, vals, list(sections)))
    print("the store view shows each table of the 2 stores under its own name with its own %d rows" % sum(len(v) for _, v in TABLES))
PY
chk()
{
	# chk <index|view> <dashboard dir> <label>: the checker's line; non-zero when a check failed. -B: no bytecode is written
	# next to the files under test (or, through the copy's links, next to the real tree)
	env HOME="${D}/home" LOGLEARNER_KNOWLEDGE_DIR="${D}/flywheel/knowledge_base" LOGLEARNER_DB="${D}/$3-index.db" \
		python3 -I -B "${D}/check.py" "$1" "$2" "${D}/$3-index.db" > "${D}/$3-$1.out" 2>&1
	local rc=$?
	tail -1 "${D}/$3-$1.out"
	return ${rc}
}

# 2. the indexer, on two planted stores
python3 -I "${D}/check.py" plant "${D}" || fail "2: could not plant the stores in ${D}/flywheel"
OUT=$(chk index "${LOGLEARNER_DIR}/dashboard" hardened) || fail "2: ${OUT}"
# the planted control: a copy of the two files whose quoting does not double the embedded quotes, with the rest of the tree linked
rm -rf "${D:?}/mutant" && mkdir -p "${D}/mutant/dashboard" || fail "2: cannot create ${D}/mutant"
for E in "${LOGLEARNER_DIR}"/*; do
	[ "${E##*/}" = dashboard ] || ln -s "${E}" "${D}/mutant/${E##*/}" || fail "2: cannot link ${E}"
done
python3 -I - "${LOGLEARNER_DIR}/dashboard" "${D}/mutant/dashboard" << 'PY' || fail "2: could not plant the control"
import os, sys
src, dst = sys.argv[1:]
old = """'"%s"' % t.replace('"', '""')"""
for name, n in (("indexer.py", 2), ("app.py", 1)):
    s = open(os.path.join(src, name)).read()
    assert s.count(old) == n, "%s quotes %d table names, not %d: the release changed, re-check this test" % (name, s.count(old), n)
    open(os.path.join(dst, name), "w").write(s.replace(old, """'"%s"' % t"""))
PY
MUT=$(chk index "${D}/mutant/dashboard" mutant)
case "${MUT}" in CHECK-FAILED:*) ;; *) fail "2: PLANTED CONTROL: the copy without the doubled quotes passed or broke: ${MUT}" ;; esac
echo "ok 2 - ${OUT}; planted control: the copy without the doubled quotes fails (${MUT#CHECK-FAILED: })"

# 3. the store view
OUT=$(chk view "${LOGLEARNER_DIR}/dashboard" hardened) || fail "3: ${OUT}"
MUT=$(chk view "${D}/mutant/dashboard" mutant)
case "${MUT}" in CHECK-FAILED:*) ;; *) fail "3: PLANTED CONTROL: the copy without the doubled quotes passed or broke: ${MUT}" ;; esac
echo "ok 3 - ${OUT}, and no sqlite error; planted control: the copy without the doubled quotes fails (${MUT#CHECK-FAILED: })"

# 4. static
cat > "${D}/static.py" << 'PY'
import ast, sys
WANT_QT = ast.unparse(ast.parse("""'"%s"' % t.replace('"', '""')""", mode="eval").body)
bad, report = [], []
for path in sys.argv[1:]:
    tree = ast.parse(open(path).read())
    consts = {t.id for n in tree.body if isinstance(n, ast.Assign) and isinstance(n.value, ast.Constant)
              and isinstance(n.value.value, str) for t in n.targets if isinstance(t, ast.Name)}
    n_sql = n_qt = 0
    for n in ast.walk(tree):
        if isinstance(n, ast.Call) and isinstance(n.func, ast.Attribute) and n.args \
                and n.func.attr in ("execute", "executemany", "executescript"):
            n_sql += 1
            a = n.args[0]
            if isinstance(a, ast.Constant) or (isinstance(a, ast.Name) and a.id in consts):
                continue
            if isinstance(a, ast.JoinedStr) and {ast.unparse(v.value) for v in a.values if isinstance(v, ast.FormattedValue)} == {"qt"}:
                continue
            bad.append((path, n.lineno, "puts %s into a statement" % ast.unparse(a)[:100]))
        elif isinstance(n, ast.Assign) and any(isinstance(t, ast.Name) and t.id == "qt" for t in n.targets):
            n_qt += 1
            if ast.unparse(n.value) != WANT_QT:
                bad.append((path, n.lineno, "quotes a table name without doubling its quotes: qt = %s" % ast.unparse(n.value)))
    report.append("%s: %d statements, %d quoting a table name" % (path.rsplit("/", 1)[-1], n_sql, n_qt))
print("; ".join("%s:%d %s" % b for b in sorted(bad)) if bad else ", ".join(report))
sys.exit(1 if bad else 0)
PY
cat > "${D}/planted-static.py" << 'PY'
def planted(c, t, where, args):
    c.execute(f"SELECT * FROM sessions WHERE {where}", args)
    c.execute(f'SELECT COUNT(*) FROM "{t}"')
    qt = '"%s"' % t
    c.execute(f"SELECT COUNT(*) FROM {qt}")
PY
STATIC=$(python3 -I "${D}/static.py" "${APP}" "${INDEXER}") || fail "4: ${STATIC}"
PLANTED=$(python3 -I "${D}/static.py" "${D}/planted-static.py") && fail "4: PLANTED CONTROL: the planted statements passed: ${PLANTED}"
[ "$(echo "${PLANTED}" | grep -o 'planted-static.py:[0-9]*' | tr '\n' ' ')" = "planted-static.py:2 planted-static.py:3 planted-static.py:4 " ] \
	|| fail "4: PLANTED CONTROL: want lines 2, 3 and 4 of the planted file flagged, got: ${PLANTED}"
echo "ok 4 - static: ${STATIC}, each a constant or quoting the table name with its quotes doubled; planted control: a filter, a table name and an undoubled quote put into a statement are flagged"

rm -rf "${D:?}"
echo "Test-loglearner-sql succeeded"
