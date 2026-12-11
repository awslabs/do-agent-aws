#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0

# ./tunnel-stop.sh - close the SSM port-forwarding tunnel ./tunnel-start.sh opened (docs/manual/install.md "Reaching the UIs
# with an SSM tunnel"): stops the aws ssm start-session process recorded in wd/tunnel/ssm-tunnel.pid and its Session Manager
# plugin. Nothing running is not an error (exit 0). Any argument but -h or --help is refused with the usage line, exit 2.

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

PID_FILE=wd/tunnel/ssm-tunnel.pid

# is_tunnel_pid <pid> - the pid is alive and is an aws ssm start-session process, not a pid the system gave to something else
is_tunnel_pid()
{
	[ -n "$1" ] && kill -0 "$1" 2>/dev/null || return 1
	local CMDLINE
	CMDLINE=$(ps -p "$1" -o command= 2>/dev/null)
	# where ps cannot say what the pid is, the pid file alone is trusted
	[ -z "${CMDLINE}" ] || [[ "${CMDLINE}" == *start-session* ]]
}

if [ ! -f "${PID_FILE}" ]; then
	echo "tunnel-stop.sh: no tunnel is recorded as running"
	exit 0
fi
PID=$(cat "${PID_FILE}")
if ! is_tunnel_pid "${PID}"; then
	rm -f "${PID_FILE}"
	echo "tunnel-stop.sh: the recorded tunnel (pid ${PID}) is not running; removed its stale pid file"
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
