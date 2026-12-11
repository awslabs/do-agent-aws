#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0

# ./tunnel-start.sh - open an AWS Systems Manager (SSM) port-forwarding session from THIS machine to the EC2 instance
# that runs the harness (docs/manual/install.md "Reaching the UIs with an SSM tunnel"), so the home page answers on
# http://localhost:<local port> with no SSH rule in the security group and whatever your IP is. Settings (.env.local):
#   SSM_INSTANCE_ID           the instance, i-... (required)
#   SSM_REGION                the instance's region, passed as --region (set it: in another region the session fails
#                             with TargetNotConnected)
# The port is PORT_EXTERNAL_HOME (8000), the home page, on the instance and here (loopback only).
# The session runs in the background; its pid and log are under wd/tunnel/. Needs the AWS CLI, the Session Manager plugin,
# AWS credentials that may call ssm:StartSession on the instance, and the SSM agent running on it.
# Any argument but -h or --help is refused with the usage line, exit 2, before anything runs.

usage()
{
	echo "Usage: $0 - open the SSM port-forwarding tunnel to SSM_INSTANCE_ID (settings: SSM_INSTANCE_ID, SSM_REGION in .env.local; the port is PORT_EXTERNAL_HOME); ./tunnel-status.sh reports it and ./tunnel-stop.sh closes it; -h prints this"
}
while [ $# -gt 0 ]; do
	case "$1" in
		-h|--help) usage; exit 0 ;;
		*) echo "tunnel-start.sh: unknown argument '$1' - tunnel-start.sh takes no argument" >&2; usage >&2; exit 2 ;;
	esac
done

source .env

if [ "${DEBUG}" == "true" ]; then
	set -x
fi

REMOTE_PORT=${PORT_EXTERNAL_HOME}
LOCAL_PORT=${PORT_EXTERNAL_HOME}
STATE_DIR=wd/tunnel
PID_FILE=${STATE_DIR}/ssm-tunnel.pid
LOG_FILE=${STATE_DIR}/ssm-tunnel.log

fail()
{
	echo "tunnel-start.sh: ERROR - $*" >&2
	exit 1
}

# port_open <port> - something listens on 127.0.0.1:<port> (bash's own /dev/tcp, no nc or lsof needed)
port_open()
{
	(exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null
}

# is_tunnel_pid <pid> - the pid is alive and is an aws ssm start-session process, not a pid the system gave to something else
is_tunnel_pid()
{
	[ -n "$1" ] && kill -0 "$1" 2>/dev/null || return 1
	local CMDLINE
	CMDLINE=$(ps -p "$1" -o command= 2>/dev/null)
	# where ps cannot say what the pid is, the pid file alone is trusted
	[ -z "${CMDLINE}" ] || [[ "${CMDLINE}" == *start-session* ]]
}

[ -n "${SSM_INSTANCE_ID}" ] || fail "SSM_INSTANCE_ID is empty - set it to the harness host's instance id in .env.local, e.g. export SSM_INSTANCE_ID=i-0123456789abcdef0"
[[ "${SSM_INSTANCE_ID}" =~ ^(i|mi)-[0-9a-f]{8,17}$ ]] || fail "SSM_INSTANCE_ID '${SSM_INSTANCE_ID}' is not an instance id (i-0123456789abcdef0)"
for P in "${REMOTE_PORT}" "${LOCAL_PORT}"; do
	[[ "${P}" =~ ^[0-9]+$ ]] && [ "${P}" -ge 1 ] && [ "${P}" -le 65535 ] || fail "'${P}' is not a port (1-65535) - check PORT_EXTERNAL_HOME"
done
if [ -n "${SSM_REGION}" ]; then
	[[ "${SSM_REGION}" =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+$ ]] || fail "SSM_REGION '${SSM_REGION}' is not a region name (us-east-1)"
fi
command -v aws >/dev/null 2>&1 || fail "the AWS CLI is not installed (https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html)"
command -v session-manager-plugin >/dev/null 2>&1 || fail "the Session Manager plugin is not installed - ./tunnel-install.sh installs it (or see https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html)"

mkdir -p "${STATE_DIR}"

if [ -f "${PID_FILE}" ] && is_tunnel_pid "$(cat "${PID_FILE}")"; then
	echo "tunnel-start.sh: the tunnel is already running (pid $(cat "${PID_FILE}")): http://localhost:${LOCAL_PORT} - ./tunnel-stop.sh closes it"
	exit 0
fi
rm -f "${PID_FILE}"

port_open "${LOCAL_PORT}" && fail "port ${LOCAL_PORT} on this machine is already in use - free it, or change PORT_EXTERNAL_HOME in .env.local (it must match the port the instance publishes)"

CMD=(aws ssm start-session --target "${SSM_INSTANCE_ID}"
	--document-name AWS-StartPortForwardingSession
	--parameters "{\"portNumber\":[\"${REMOTE_PORT}\"],\"localPortNumber\":[\"${LOCAL_PORT}\"]}")
[ -n "${SSM_REGION}" ] && CMD+=(--region "${SSM_REGION}")

if [ "${VERBOSE}" == "true" ]; then
	echo "${CMD[*]}"
fi

if [ "${DRY_RUN}" == "false" ]; then
	nohup "${CMD[@]}" > "${LOG_FILE}" 2>&1 < /dev/null &
	PID=$!
	echo "${PID}" > "${PID_FILE}"
	# the session takes a few seconds to open: wait until the local port listens, the process dies, or 30 s pass
	for _ in $(seq 1 60); do
		if ! kill -0 "${PID}" 2>/dev/null; then
			rm -f "${PID_FILE}"
			echo "tunnel-start.sh: ERROR - the session ended before it opened; ${LOG_FILE}:" >&2
			tail -n 20 "${LOG_FILE}" >&2
			exit 1
		fi
		if port_open "${LOCAL_PORT}"; then
			echo "tunnel-start.sh: tunnel open (pid ${PID}): http://localhost:${LOCAL_PORT} -> ${SSM_INSTANCE_ID}:${REMOTE_PORT}"
			exit 0
		fi
		sleep 0.5
	done
	pkill -P "${PID}" 2>/dev/null
	kill "${PID}" 2>/dev/null
	rm -f "${PID_FILE}"
	echo "tunnel-start.sh: ERROR - the tunnel did not open within 30 s; ${LOG_FILE}:" >&2
	tail -n 20 "${LOG_FILE}" >&2
	exit 1
fi

if [ "${DEBUG}" == "true" ]; then
	set +x
fi
