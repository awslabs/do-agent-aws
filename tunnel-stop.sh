#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0

# ./tunnel-stop.sh - close the SSM port-forwarding tunnel ./tunnel-start.sh opened (docs/manual/install.md "Reaching the UIs
# with an SSM tunnel"): stops the aws ssm start-session process recorded in this checkout's ssm-tunnel-<n>.pid in
# ${XDG_STATE_HOME:-~/.local/state}/do-agent-aws/tunnel/ (never in wd/, which the agent container can write) and its Session
# Manager plugin - only when ps shows that the pid is that process: a pid that is not, or a pid file that is a symbolic
# link, is never signalled. Nothing running is not an error (exit 0). Any argument but -h or --help is refused with the
# usage line, exit 2.

usage()
{
	echo "Usage: $0 - close the SSM tunnel ./tunnel-start.sh opened; -h prints this"
}
while [ $# -gt 0 ]; do
	case "$1" in
		-h|--help) usage; exit 0 ;;
		*) echo "tunnel-stop.sh: unknown argument '$1' - tunnel-stop.sh takes no argument" >&2; usage >&2; exit 2 ;;
	esac
done

source .env

if [ "${DEBUG}" == "true" ]; then
	set -x
fi

# the state folder, as in tunnel-start.sh
case "${XDG_STATE_HOME}" in /*) STATE_HOME=${XDG_STATE_HOME} ;; *) STATE_HOME=${HOME:+${HOME}/.local/state} ;; esac
STATE_DIR=${STATE_HOME}/do-agent-aws/tunnel
STATE_KEY=$(pwd -P | cksum | cut -d ' ' -f 1)
PID_FILE=${STATE_DIR}/ssm-tunnel-${STATE_KEY}.pid

fail()
{
	echo "tunnel-stop.sh: ERROR - $*" >&2
	exit 1
}

# is_tunnel_pid <pid> - the pid is a process id (digits only: never -1, 0 or a list), it is alive, and its command line is
# the tunnel's: aws ssm start-session (or the Session Manager plugin it runs) with the AWS-StartPortForwardingSession
# document. The command line comes from ps, or from /proc where ps has no -o (Git Bash, MSYS2, Cygwin); one that cannot be
# read is not the tunnel - the pid file alone is never trusted
is_tunnel_pid()
{
	[[ "$1" =~ ^[1-9][0-9]*$ ]] && kill -0 "$1" 2>/dev/null || return 1
	local CMDLINE
	CMDLINE=$(ps -ww -p "$1" -o command= 2>/dev/null)
	if [ -z "${CMDLINE}" ] && [ -r "/proc/$1/cmdline" ]; then
		CMDLINE=$(tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null)
	fi
	case "${CMDLINE}" in
		*AWS-StartPortForwardingSession*) ;;
		*) return 1 ;;
	esac
	case "${CMDLINE}" in
		*"aws ssm start-session "*|*"aws.exe ssm start-session "*|*session-manager-plugin*" StartSession "*) return 0 ;;
	esac
	return 1
}

# state_ok - the state folder, when there is one, is a folder of this user's, not a link
state_ok()
{
	case "${STATE_HOME}" in
		/*) ;;
		*) fail "the tunnel's state folder needs an absolute HOME or XDG_STATE_HOME (HOME is '${HOME}')" ;;
	esac
	if [ -L "${STATE_DIR}" ] || { [ -e "${STATE_DIR}" ] && { [ ! -d "${STATE_DIR}" ] || [ ! -O "${STATE_DIR}" ]; }; }; then
		fail "${STATE_DIR} is a symbolic link or not a folder of yours - nothing is stopped; remove it, then run ./tunnel-start.sh again"
	fi
}

# no_link <file> - stop when the pid file is a symbolic link, or anything but a plain file: a link would make the read
# below read another file
no_link()
{
	if [ -L "$1" ] || { [ -e "$1" ] && [ ! -f "$1" ]; }; then
		fail "$1 is a symbolic link or not a plain file - refusing to read through it, nothing is stopped; remove it"
	fi
}

state_ok
no_link "${PID_FILE}"
if [ ! -f "${PID_FILE}" ]; then
	echo "tunnel-stop.sh: no tunnel is recorded as running"
	exit 0
fi
PID=""
read -r PID < "${PID_FILE}"
if ! is_tunnel_pid "${PID}"; then
	rm -f "${PID_FILE}"
	if [[ "${PID}" =~ ^[1-9][0-9]*$ ]] && kill -0 "${PID}" 2>/dev/null; then
		echo "tunnel-stop.sh: pid ${PID} is alive but ps does not show it is the tunnel's aws ssm start-session, so it is not stopped; removed the pid file"
	else
		echo "tunnel-stop.sh: the recorded tunnel (pid ${PID}) is not running; removed its stale pid file"
	fi
	exit 0
fi

if [ "${VERBOSE}" == "true" ]; then
	echo "kill ${PID} and its children"
fi

if [ "${DRY_RUN}" == "false" ]; then
	pkill -P "${PID}" 2>/dev/null
	kill "${PID}" 2>/dev/null
	for _ in $(seq 1 20); do
		is_tunnel_pid "${PID}" || break
		sleep 0.25
	done
	if is_tunnel_pid "${PID}"; then
		kill -9 "${PID}" 2>/dev/null
	fi
	rm -f "${PID_FILE}"
	echo "tunnel-stop.sh: tunnel closed (pid ${PID})"
fi

if [ "${DEBUG}" == "true" ]; then
	set +x
fi
