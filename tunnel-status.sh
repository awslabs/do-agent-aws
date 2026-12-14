#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0

# ./tunnel-status.sh - report the SSM port-forwarding tunnel ./tunnel-start.sh opened (docs/manual/install.md "Reaching the
# UIs with an SSM tunnel"): the process, the local port and whether the home page answers through it. The pid and the log
# are this checkout's ssm-tunnel-<n>.pid and .log in ${XDG_STATE_HOME:-~/.local/state}/do-agent-aws/tunnel/ (never in wd/,
# which the agent container can write); a pid counts as the tunnel only when ps shows it is the aws ssm start-session
# process, and a pid or log file that is a symbolic link is refused (exit 1). Exit 0 when the tunnel is up and its local
# port listens, 1 otherwise. Any argument but -h or --help is refused with the usage line, exit 2.

usage()
{
	echo "Usage: $0 - report the SSM tunnel (exit 0 up, 1 down); -h prints this"
}
while [ $# -gt 0 ]; do
	case "$1" in
		-h|--help) usage; exit 0 ;;
		*) echo "tunnel-status.sh: unknown argument '$1' - tunnel-status.sh takes no argument" >&2; usage >&2; exit 2 ;;
	esac
done

source .env

if [ "${DEBUG}" == "true" ]; then
	set -x
fi

REMOTE_PORT=${PORT_EXTERNAL_HOME}
LOCAL_PORT=${PORT_EXTERNAL_HOME}
# the state folder, as in tunnel-start.sh
case "${XDG_STATE_HOME}" in /*) STATE_HOME=${XDG_STATE_HOME} ;; *) STATE_HOME=${HOME:+${HOME}/.local/state} ;; esac
STATE_DIR=${STATE_HOME}/do-agent-aws/tunnel
STATE_KEY=$(pwd -P | cksum | cut -d ' ' -f 1)
PID_FILE=${STATE_DIR}/ssm-tunnel-${STATE_KEY}.pid
LOG_FILE=${STATE_DIR}/ssm-tunnel-${STATE_KEY}.log

fail()
{
	echo "tunnel-status.sh: ERROR - $*" >&2
	exit 1
}

port_open()
{
	(exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null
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
		fail "${STATE_DIR} is a symbolic link or not a folder of yours - remove it, then run ./tunnel-start.sh again"
	fi
}

# no_link <file> - stop when the pid or log file is a symbolic link, or anything but a plain file: a link would make the
# reads below read (and print) another file
no_link()
{
	if [ -L "$1" ] || { [ -e "$1" ] && [ ! -f "$1" ]; }; then
		fail "$1 is a symbolic link or not a plain file - refusing to read through it; remove it"
	fi
}

echo "instance: ${SSM_INSTANCE_ID:-(SSM_INSTANCE_ID is not set)}"
echo "ports:    localhost:${LOCAL_PORT} -> instance:${REMOTE_PORT}"

state_ok
no_link "${PID_FILE}"
no_link "${LOG_FILE}"

PID=""
[ -f "${PID_FILE}" ] && read -r PID < "${PID_FILE}"
if ! is_tunnel_pid "${PID}"; then
	echo "tunnel:   not running (./tunnel-start.sh opens it)"
	[ -f "${LOG_FILE}" ] && { echo "last log lines (${LOG_FILE}):"; tail -n 5 "${LOG_FILE}"; }
	exit 1
fi
echo "tunnel:   running (pid ${PID})"

if ! port_open "${LOCAL_PORT}"; then
	echo "port:     nothing listens on 127.0.0.1:${LOCAL_PORT} - the session may still be opening; ${LOG_FILE} has its output"
	exit 1
fi
echo "port:     127.0.0.1:${LOCAL_PORT} listens"

if command -v curl >/dev/null 2>&1; then
	CODE=$(curl -s -o /dev/null -m 5 -w '%{http_code}' "http://127.0.0.1:${LOCAL_PORT}/" 2>/dev/null)
	case "${CODE}" in
		2??|3??) echo "home:     answers (HTTP ${CODE}): http://localhost:${LOCAL_PORT}" ;;
		000|"")  echo "home:     no answer through the tunnel - is the harness running on the instance, on port ${REMOTE_PORT}?" ;;
		*)       echo "home:     answered HTTP ${CODE}" ;;
	esac
fi

if [ "${DEBUG}" == "true" ]; then
	set +x
fi
exit 0
