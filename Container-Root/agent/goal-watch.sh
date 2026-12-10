#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0

# Goal watcher - starts the stopped autonomy loop when a new unchecked goal appears.
#
# The loop (/agent/loop.sh) exits when it finds ${AUTONOMY_LOOP_DIR}/STOP, which a fire creates when every goal is
# complete. A goal added afterwards - through chat (goals-add.sh), /agent/board.sh create --goal, or a manual edit of
# the goals file - would otherwise wait until someone runs /agent/loop-start.sh by hand. This watcher checks the goals
# file every GOAL_WATCH_INTERVAL seconds (default 120) and, when an unchecked goal appears that it has not seen
# before and the loop is stopped (STOP present, or no loop holds loop.lock), runs /agent/loop-start.sh, which removes
# STOP and starts the loop.
#
# - An unchecked goal is a line "- [ ] ..." (leading spaces allowed) or a heading "## ... [ ] ..."; the instruction
#   text that merely mentions `- [ ]` inside a sentence does not count.
# - ANY open goal starts a stopped loop whose STOP the loop wrote itself ("loop no-open-goal <utc>", loop.sh on 0 open
#   goals; a fire's bare touch or an empty flag count as the loop's own too) or whose STOP is absent - so a goal first
#   seen while a fire was running starts the loop once it has stopped. A STOP written by loop-stop.sh ("operator
#   loop-stop.sh <utc>", the Pause loop button) is a deliberate pause: never undone here, Run next fire resumes it.
# - The seen file keeps the log honest (which goals are new); it no longer decides whether to start. loop-start.sh
#   exit 3 (no open goal: the file emptied meanwhile) is final for that check; any other failure is retried next check.
# - Single instance: flock on ${AUTONOMY_LOOP_DIR}/goal-watch.lock. Log: ${AUTONOMY_LOOP_DIR}/goal-watch.log.
# - GOAL_WATCH_ONCE=true runs one check and exits (tests, cron).

AUTONOMY_LOOP_DIR=${AUTONOMY_LOOP_DIR:-/wd/loop}
AUTONOMY_LOOP_GOALS=${AUTONOMY_LOOP_GOALS:-/wd/goals/GOALS.md}
GOAL_WATCH_INTERVAL=${GOAL_WATCH_INTERVAL:-120}
GOAL_WATCH_ONCE=${GOAL_WATCH_ONCE:-false}
LOOP_START_BIN=${LOOP_START_BIN:-$(dirname "$0")/loop-start.sh}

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

# Who wrote STOP: "operator" (loop-stop.sh, Pause loop - a deliberate pause, left alone), "own" (the loop itself on 0
# open goals, "loop no-open-goal <utc>"; a fire's bare touch; or an empty flag) or "absent".
stop_writer()
{
	[ -e "${STOP_FLAG}" ] || { echo absent; return 0; }
	case "$(head -c 200 "${STOP_FLAG}" 2>/dev/null)" in
		operator*) echo operator ;;
		*) echo own ;;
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
	local n
	n=$(printf '%s\n' "${new}" | sed '/^$/d' | wc -l)
	if [ "${n_open}" -eq 0 ]; then
		printf '%s\n' "${current}" | sed '/^$/d' > "${SEEN_FILE}"
		return 0
	fi
	local n
	n=$(printf '%s\n' "${new}" | wc -l)
	if ! loop_stopped; then
		[ "${n}" -gt 0 ] && log "NEW ${n} goal(s); loop running, nothing to start"
		printf '%s\n' "${current}" | sed '/^$/d' > "${SEEN_FILE}"
		return 0
	fi
	# The loop is stopped with open goals. ANY open goal starts a loop that stopped itself (or whose STOP is absent):
	# a goal first seen while a fire was running must not wait for a second one. An operator Pause is left alone.
	local writer
	writer=$(stop_writer)
	if [ "${writer}" = "operator" ]; then
		[ "${n}" -gt 0 ] && log "NEW ${n} goal(s) while the loop is paused by the operator (${STOP_FLAG}: $(head -c 80 "${STOP_FLAG}" 2>/dev/null | tr -d '\n')); not started - Run next fire or /agent/loop-start.sh resumes it"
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
