#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0

# Unit test of the autonomy loop's restart and mode defaults (docs/manual/autonomy.md "Autonomy loop"): the goal watcher
# (/agent/goal-watch.sh) restarts only a loop that stopped itself, and only while the loop's autostart gate is on.
# Offline: no claude, no Slack. Each check FAILS on what it guards:
#   1. syntax: goal-watch.sh, loop.sh, loop-once.sh, loop-start.sh, loop-stop.sh and slack-gates.sh (bash -n), the
#      watcher's test (/agent/test-lib/goal-watch-test.py) parses
#   2. the goal watcher, through /agent/test-lib/goal-watch-test.py (its cases, VERDICT PASS): a STOP the loop wrote
#      ("loop no-open-goal <utc>", a serial fire's "fire <n> all goals done") and no STOP restart the loop when a goal is
#      open; an operator Pause, an EMPTY STOP and a STOP with other text never do; the line the serial prompt of loop.sh
#      and loop-once.sh tells the fire to write is one the watcher restarts on; the autostart gate off (a stub, and the
#      real slack-gates.sh at AUTONOMY_LOOP=false) starts nothing; a stopped loop is logged once, not at every check; and
#      its PLANTED CONTROLS: a copy of the watcher that takes an empty STOP for the loop's own, and one that does not read
#      the gate, restart the loop where those cases say it stays stopped
# Test-local: TEST_AUTONOMY_DEFAULTS_DIR (default /tmp/autonomy-defaults-smoke); never /wd.

AGENT_DIR=${AGENT_DIR:-/agent}
D=${TEST_AUTONOMY_DEFAULTS_DIR:-/tmp/autonomy-defaults-smoke}
fail() { echo "Test-autonomy-defaults FAILED: $*"; exit 1; }
rm -rf "${D:?}" && mkdir -p "${D}" || fail "cannot create ${D}"

# 1. syntax
for S in goal-watch.sh loop.sh loop-once.sh loop-start.sh loop-stop.sh slack-gates.sh; do
	bash -n "${AGENT_DIR}/${S}" || fail "1: ${S}"
done
python3 -I -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' "${AGENT_DIR}/test-lib/goal-watch-test.py" \
	|| fail "1: test-lib/goal-watch-test.py does not parse"
echo "ok 1 - syntax"

# 2. the goal watcher's cases and planted controls
python3 -I "${AGENT_DIR}/test-lib/goal-watch-test.py" --agent-dir "${AGENT_DIR}" > "${D}/goal-watch.log" 2>&1
RC=$?
VERDICT=$(grep '^VERDICT' "${D}/goal-watch.log" | tail -1)
[ "${RC}" == "0" ] && [ "${VERDICT%% *}" == "VERDICT" ] && [ "$(echo "${VERDICT}" | cut -d' ' -f2)" == "PASS" ] \
	|| fail "2: test-lib/goal-watch-test.py: rc=${RC} ${VERDICT:-no VERDICT line}: $(grep '^FAIL' "${D}/goal-watch.log" | head -5 | tr '\n' '|')"
echo "ok 2 - the goal watcher restarts only a loop that stopped itself, only while the autostart gate is on, and logs a stopped loop once; the serial prompt's STOP line is one it restarts on; planted controls: a watcher that takes an empty STOP for the loop's own, and one that does not read the gate, restart the loop (${VERDICT})"

rm -rf "${D:?}"
echo "Test-autonomy-defaults succeeded"
