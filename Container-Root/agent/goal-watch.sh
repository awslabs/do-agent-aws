#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0

# Goal watcher - starts the stopped autonomy loop when a new unchecked goal appears.
#
# The loop (/agent/loop.sh) exits when it finds ${AUTONOMY_LOOP_DIR}/STOP, which a fire creates when every goal is
# complete. A goal added afterwards - through chat (goals-add.sh), /agent/board.sh create --goal, or a manual edit of
# the goals file - would otherwise wait until someone runs /agent/loop-start.sh by hand. This watcher checks the goals
# file every GOAL_WATCH_INTERVAL seconds (default 120) and, when the loop is stopped (STOP present, or no loop holds
# loop.lock) with an unchecked goal open, the loop stopped itself and its autostart gate is on, runs
# /agent/loop-start.sh, which removes STOP and starts the loop.
#
# - An unchecked goal is a line "- [ ] ..." (leading spaces allowed) or a heading "## ... [ ] ..."; the instruction
#   text that merely mentions `- [ ]` inside a sentence does not count.
# - The loop's autostart gate decides first, the same decision startup.sh takes (/agent/slack-gates.sh loop, read on
#   every check: AUTONOMY_LOOP=true on, false off, auto or unset on only while Slack is configured). While it is off
#   the watcher starts nothing - the home page says the goal waits until the loop is enabled, and /agent/loop-start.sh
#   still starts it by hand. A gate that cannot be read counts as off.
# - ANY open goal starts a stopped loop whose STOP the loop wrote itself, or whose STOP is absent - so a goal first seen
#   while a fire was running starts the loop once it has stopped. The loop's own STOP is one whose first line is
#   "loop no-open-goal <utc>" (loop.sh on 0 open goals) or "fire <n> all goals done" (what a serial fire's prompt tells
#   it to write when every goal is complete). Every other STOP stays: "operator loop-stop.sh <utc>" (loop-stop.sh, the
#   Pause loop button) is a deliberate pause, and an empty STOP or any other text is a stop someone wrote by hand
#   (touch /wd/loop/STOP); none is undone here - Run next fire or /agent/loop-start.sh resumes the loop. A fire that
#   wrote another line than the one asked for therefore leaves the loop stopped: the safe side.
# - The seen file keeps the log honest (which goals are new, so a stopped loop with open goals is logged once, not at
#   every check); it does not decide whether to start. loop-start.sh exit 3 (no open goal: the file emptied meanwhile)
#   is final for that check; any other failure is retried next check.
# - Single instance: flock on ${AUTONOMY_LOOP_DIR}/goal-watch.lock. Log: ${AUTONOMY_LOOP_DIR}/goal-watch.log.
# - GOAL_WATCH_ONCE=true runs one check and exits (tests, cron).

AUTONOMY_LOOP_DIR=${AUTONOMY_LOOP_DIR:-/wd/loop}
AUTONOMY_LOOP_GOALS=${AUTONOMY_LOOP_GOALS:-/wd/goals/GOALS.md}
GOAL_WATCH_INTERVAL=${GOAL_WATCH_INTERVAL:-120}
GOAL_WATCH_ONCE=${GOAL_WATCH_ONCE:-false}
LOOP_START_BIN=${LOOP_START_BIN:-$(dirname "$0")/loop-start.sh}
# the loop's autostart gate (prints on or off), as startup.sh and the home page read it
SLACK_GATES_BIN=${SLACK_GATES_BIN:-$(dirname "$0")/slack-gates.sh}

STOP_FLAG=${AUTONOMY_LOOP_DIR}/STOP
LOOP_LOCK=${AUTONOMY_LOOP_DIR}/loop.lock
SEEN_FILE=${AUTONOMY_LOOP_DIR}/goal-watch.seen
LOG_FILE=${AUTONOMY_LOOP_DIR}/goal-watch.log
WATCH_LOCK=${AUTONOMY_LOOP_DIR}/goal-watch.lock

mkdir -p "${AUTONOMY_LOOP_DIR}"

log()
{
	echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*" >> "${LOG_FILE}"
}

# One sha256 per open goal line, sorted and unique.
open_goals()
{
	[ -f "${AUTONOMY_LOOP_GOALS}" ] || return 0
	command grep -E -- '^[[:space:]]*- \[ \]|^#+ .*\[ \]' "${AUTONOMY_LOOP_GOALS}" | while IFS= read -r line; do
		printf '%s' "${line}" | sha256sum | cut -d' ' -f1
	done | sort -u
}

loop_stopped()
{
	[ -f "${STOP_FLAG}" ] && return 0
	# No running loop holds the lock: probe it on a private fd and release at once.
	( flock -n 8 ) 8> "${LOOP_LOCK}" 2>/dev/null
}

# Who wrote STOP, from its first line: "own" (the loop itself: "loop no-open-goal <utc>" on 0 open goals, or a serial
# fire's "fire <n> all goals done"), "operator" (loop-stop.sh, Pause loop - a deliberate pause), "empty" (a bare touch,
# by hand), "other" (any other text) or "absent". Only own and absent may be restarted.
stop_writer()
{
	local first
	[ -e "${STOP_FLAG}" ] || { echo absent; return 0; }
	first=$(head -c 200 "${STOP_FLAG}" 2>/dev/null | head -n 1 | tr -d '\r')
	first=${first%"${first##*[![:space:]]}"}
	case "${first}" in
		"loop no-open-goal "*) echo own ;;
		operator*) echo operator ;;
		"") echo empty ;;
		*)
			if [[ "${first}" =~ ^fire\ [0-9]+\ all\ goals\ done$ ]]; then echo own; else echo other; fi
			;;
	esac
}

check()
{
	local current new n_open
	current=$(open_goals)
	n_open=$(printf '%s\n' "${current}" | sed '/^$/d' | wc -l)
	if [ ! -f "${SEEN_FILE}" ]; then
		printf '%s\n' "${current}" | sed '/^$/d' > "${SEEN_FILE}"
		log "SEED ${n_open} open goal(s) recorded"
	fi
	new=$(comm -23 <(printf '%s\n' "${current}" | sed '/^$/d') <(sort -u "${SEEN_FILE}"))
	# the goals not seen at an earlier check (0 when none: the empty lines are not counted, so a stopped loop with open
	# goals is logged once, when they appear, not at every check)
	local n
	n=$(printf '%s\n' "${new}" | sed '/^$/d' | wc -l)
	if [ "${n_open}" -eq 0 ]; then
		printf '%s\n' "${current}" | sed '/^$/d' > "${SEEN_FILE}"
		return 0
	fi
	if ! loop_stopped; then
		[ "${n}" -gt 0 ] && log "NEW ${n} goal(s); loop running, nothing to start"
		printf '%s\n' "${current}" | sed '/^$/d' > "${SEEN_FILE}"
		return 0
	fi
	# The loop is stopped with open goals. ANY open goal starts a loop that stopped itself (or whose STOP is absent):
	# a goal first seen while a fire was running must not wait for a second one. Every other STOP is left alone: an
	# operator Pause, and a STOP written by hand (empty, or any other text).
	local writer
	writer=$(stop_writer)
	if [ "${writer}" = "operator" ]; then
		[ "${n}" -gt 0 ] && log "NEW ${n} goal(s) while the loop is paused by the operator (${STOP_FLAG}: $(head -c 80 "${STOP_FLAG}" 2>/dev/null | tr -d '\n')); not started - Run next fire or /agent/loop-start.sh resumes it"
		printf '%s\n' "${current}" | sed '/^$/d' > "${SEEN_FILE}"
		return 0
	fi
	if [ "${writer}" = "empty" ] || [ "${writer}" = "other" ]; then
		[ "${n}" -gt 0 ] && log "NEW ${n} goal(s) while the loop is stopped by a STOP it did not write (${STOP_FLAG}: $([ "${writer}" = "empty" ] && echo "empty" || head -c 80 "${STOP_FLAG}" 2>/dev/null | tr -d '\n')); not started - Run next fire or /agent/loop-start.sh resumes it"
		printf '%s\n' "${current}" | sed '/^$/d' > "${SEEN_FILE}"
		return 0
	fi
	# A loop that stopped itself, or is not running: started only while its autostart gate is on (startup.sh's decision,
	# /agent/slack-gates.sh loop), so AUTONOMY_LOOP=false, or auto with no Slack configured, keeps it off
	local gate
	# through bash, as startup.sh runs this watcher: a lost execute bit must not read as a gate that is off
	gate=$(bash "${SLACK_GATES_BIN}" loop 2>/dev/null)
	if [ "${gate}" != "on" ]; then
		[ "${n}" -gt 0 ] && log "NEW ${n} goal(s) while the loop is stopped and its autostart gate is ${gate:-unreadable} (${SLACK_GATES_BIN} loop); not started - AUTONOMY_LOOP=true in .env (or auto with Slack configured) turns it on, /agent/loop-start.sh starts the loop by hand"
		printf '%s\n' "${current}" | sed '/^$/d' > "${SEEN_FILE}"
		return 0
	fi
	log "OPEN ${n_open} goal(s) (${n} new) while the loop is stopped (STOP ${writer}): running ${LOOP_START_BIN}"
	local out rc
	out=$("${LOOP_START_BIN}" 2>&1)
	rc=$?
	log "START rc=${rc}: $(printf '%s' "${out}" | tr '\n' ' ')"
	if [ "${rc}" -eq 0 ] && [ ! -f "${STOP_FLAG}" ]; then
		printf '%s\n' "${current}" | sed '/^$/d' > "${SEEN_FILE}"
	elif [ "${rc}" -eq 3 ]; then
		# loop-start.sh's own "no open goal" answer: the goals file emptied since the count above; nothing to retry
		printf '%s\n' "${current}" | sed '/^$/d' > "${SEEN_FILE}"
	else
		log "START not confirmed (rc=${rc}, STOP $([ -f "${STOP_FLAG}" ] && echo present || echo absent)); retry next check"
	fi
}

exec 9> "${WATCH_LOCK}"
if ! flock -n 9; then
	echo "Goal watcher already running (lock ${WATCH_LOCK})"
	exit 0
fi

log "WATCH start goals=${AUTONOMY_LOOP_GOALS} interval=${GOAL_WATCH_INTERVAL}s once=${GOAL_WATCH_ONCE}"
while true; do
	check
	[ "${GOAL_WATCH_ONCE}" = "true" ] && exit 0
	sleep "${GOAL_WATCH_INTERVAL}"
done
