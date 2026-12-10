#!/bin/bash

# cleanup-secrets.sh SANDBOX_NAME - remove token scripts created by
# setup-secrets.sh for a sandbox (to/sandbox/README.md "TO=sandbox").
#
# Called by stop.sh when TO=sandbox, after sbx rm removes the sandbox and its
# secrets. Cleans up the token provider scripts that were created in
# ~/.local/share/sbx-bedrock/.
#
# Usage:
#   to/sandbox/cleanup-secrets.sh SANDBOX_NAME
#
# Environment variables:
#   VERBOSE - if "true", prints what it does
#   DRY_RUN - if "true", prints commands without running them
#
# Exit codes:
#   0 - success (always, even if no scripts to clean)
#   2 - usage error

set -u

if [ $# -ne 1 ] || [ -z "$1" ]; then
	echo "usage: cleanup-secrets.sh SANDBOX_NAME" >&2
	exit 2
fi

SANDBOX_NAME=$1
VERBOSE=${VERBOSE:-false}
DRY_RUN=${DRY_RUN:-false}

# Clean up bedrock token script
TOKEN_DIR="${HOME}/.local/share/sbx-bedrock"
BEDROCK_TOKEN_SCRIPT="${TOKEN_DIR}/token-${SANDBOX_NAME}.sh"

if [ -f "${BEDROCK_TOKEN_SCRIPT}" ]; then
	if [ "${VERBOSE}" == "true" ]; then
		echo "cleanup-secrets.sh: removing token script for sandbox ${SANDBOX_NAME}"
	fi
	if [ "${DRY_RUN}" == "false" ]; then
		rm -f "${BEDROCK_TOKEN_SCRIPT}"
		if [ "${VERBOSE}" == "true" ]; then
			echo "cleanup-secrets.sh: removed ${BEDROCK_TOKEN_SCRIPT}"
		fi
	else
		echo "cleanup-secrets.sh: DRY_RUN - would remove: ${BEDROCK_TOKEN_SCRIPT}"
	fi
elif [ "${VERBOSE}" == "true" ]; then
	echo "cleanup-secrets.sh: no token script to clean for sandbox ${SANDBOX_NAME}"
fi

# Future: add cleanup for other secret types here

exit 0
