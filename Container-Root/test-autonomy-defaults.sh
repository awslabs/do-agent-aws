#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0

# Unit test of the autonomy loop's restart and mode defaults (docs/manual/autonomy.md "Autonomy loop"): the goal watcher
# (/agent/goal-watch.sh) restarts only a loop that stopped itself, and only while the loop's autostart gate is on, and
# the loop ships in serial mode. Offline: no claude, no Slack. Each check FAILS on what it guards:
#   1. syntax: goal-watch.sh, loop.sh, loop-once.sh, loop-start.sh, loop-stop.sh and slack-gates.sh (bash -n), the
#      watcher's test (/agent/test-lib/goal-watch-test.py) parses
#   2. the goal watcher, through /agent/test-lib/goal-watch-test.py (its cases, VERDICT PASS): a STOP the loop wrote
#      ("loop no-open-goal <utc>", a serial fire's "fire <n> all goals done") and no STOP restart the loop when a goal is
#      open; an operator Pause, an EMPTY STOP and a STOP with other text never do; the line the serial prompt of loop.sh
#      and loop-once.sh tells the fire to write is one the watcher restarts on; the autostart gate off (a stub, and the
#      real slack-gates.sh at AUTONOMY_LOOP=false) starts nothing; a stopped loop is logged once, not at every check; and
#      its PLANTED CONTROLS: a copy of the watcher that takes an empty STOP for the loop's own, and one that does not read
#      the gate, restart the loop where those cases say it stays stopped
#   3. the shipped mode: the checkout's .env (mounted at /do-agent-aws by test.sh) exports AUTONOMY_LOOP_MODE=serial,
#      loop.sh's own default; PLANTED CONTROL: a copy of that .env with AUTONOMY_LOOP_MODE=supervisor fails the check
# Test-local: TEST_AUTONOMY_DEFAULTS_DIR (default /tmp/autonomy-defaults-smoke); never /wd.

AGENT_DIR=${AGENT_DIR:-/agent}
BASE_DIR="$(cd "$(dirname "$0")" && pwd)"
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

# 3. the shipped mode: serial, as loop.sh defaults
# mode_ok <.env> - the file exports AUTONOMY_LOOP_MODE exactly once, and to loop.sh's own default; prints what it found
mode_ok()
{
	local DEF EXPORTS
	DEF=$(sed -n 's/^AUTONOMY_LOOP_MODE=\${AUTONOMY_LOOP_MODE:-\(.*\)}$/\1/p' "${AGENT_DIR}/loop.sh")
	EXPORTS=$(grep -c '^export AUTONOMY_LOOP_MODE=' "$1")
	echo "loop.sh default '${DEF}', ${EXPORTS} export line(s): $(grep '^export AUTONOMY_LOOP_MODE=' "$1" | tr '\n' ' ')"
	[ "${DEF}" == "serial" ] && [ "${EXPORTS}" == "1" ] && grep -qx "export AUTONOMY_LOOP_MODE=${DEF}" "$1"
}
ENV_FILE=""
for C in /do-agent-aws "${BASE_DIR%/}/.."; do
	[ -f "${C}/.env" ] && [ -f "${C}/Container-Root/agent/loop.sh" ] && ENV_FILE=${C}/.env && break
done
if [ -n "${ENV_FILE}" ]; then
	R=$(mode_ok "${ENV_FILE}") || fail "3: ${ENV_FILE} does not ship AUTONOMY_LOOP_MODE=serial, loop.sh's default: ${R}"
	sed 's/^export AUTONOMY_LOOP_MODE=.*/export AUTONOMY_LOOP_MODE=supervisor/' "${ENV_FILE}" > "${D}/env-supervisor"
	cmp -s "${ENV_FILE}" "${D}/env-supervisor" && fail "3: the planted copy of .env is identical (no AUTONOMY_LOOP_MODE line?)"
	RP=$(mode_ok "${D}/env-supervisor") && fail "3: PLANTED CONTROL: a .env with AUTONOMY_LOOP_MODE=supervisor passed the check: ${RP}"
	echo "ok 3 - ${ENV_FILE} ships AUTONOMY_LOOP_MODE=serial, loop.sh's default (${R}); PLANTED CONTROL: a copy with supervisor fails the check (${RP})"
else
	DEF=$(sed -n 's/^AUTONOMY_LOOP_MODE=\${AUTONOMY_LOOP_MODE:-\(.*\)}$/\1/p' "${AGENT_DIR}/loop.sh")
	[ "${DEF}" == "serial" ] || fail "3: loop.sh's own default for AUTONOMY_LOOP_MODE is '${DEF}', not serial"
	echo "ok 3 - loop.sh's own default is serial; the .env half skipped: no checkout here (test.sh mounts it at /do-agent-aws)"
fi

rm -rf "${D:?}"
echo "Test-autonomy-defaults succeeded"
