#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0

# ./tunnel-status.sh - report the SSM port-forwarding tunnel ./tunnel-start.sh opened (docs/manual/install.md "Reaching the
# UIs with an SSM tunnel"): the process, the local port and whether the home page answers through it. Exit 0 when the
# tunnel is up and its local port listens, 1 otherwise. Any argument but -h or --help is refused with the usage line, exit 2.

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
PID_FILE=wd/tunnel/ssm-tunnel.pid
LOG_FILE=wd/tunnel/ssm-tunnel.log

port_open()
{
	(exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null
}

is_tunnel_pid()
{
	[ -n "$1" ] && kill -0 "$1" 2>/dev/null || return 1
	local CMDLINE
	CMDLINE=$(ps -p "$1" -o command= 2>/dev/null)
	# where ps cannot say what the pid is, the pid file alone is trusted
	[ -z "${CMDLINE}" ] || [[ "${CMDLINE}" == *start-session* ]]
}

echo "instance: ${SSM_INSTANCE_ID:-(SSM_INSTANCE_ID is not set)}"
echo "ports:    localhost:${LOCAL_PORT} -> instance:${REMOTE_PORT}"

PID=""
[ -f "${PID_FILE}" ] && PID=$(cat "${PID_FILE}")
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
