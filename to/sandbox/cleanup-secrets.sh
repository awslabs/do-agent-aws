#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0

# cleanup-secrets.sh SANDBOX_NAME - remove what setup-secrets.sh created for a
# sandbox (to/sandbox/README.md "TO=sandbox").
#
# Called by stop.sh when TO=sandbox, after sbx rm removes the sandbox and its
# secrets. Removes exactly the files of setup-secrets.sh in
# ~/.local/share/sbx-bedrock/ that hold the sandbox's key: its token provider
# script token-SANDBOX_NAME.sh, and a temporary file of that script
# (.token-SANDBOX_NAME.sh.XXXXXX) that a killed setup-secrets.sh left beside it.
# Nothing else: the directory stays, and so do the other sandboxes' scripts and
# what to/sandbox/README.md installs there by hand (bedrock-token.sh, its venv).
#
# Usage:
#   to/sandbox/cleanup-secrets.sh SANDBOX_NAME
#
# Environment variables:
#   VERBOSE - if "true", prints what it does
#   DRY_RUN - if not "false", prints what it would remove and removes nothing
#
# Exit codes:
#   0 - success (also when there is nothing to clean)
#   1 - a file could not be removed
#   2 - usage error (no sandbox name, or one that is not a plain name: letters,
#       digits, '.', '_' and '-', starting with a letter or a digit)

set -u

if [ $# -ne 1 ] || [ -z "$1" ]; then
	echo "usage: cleanup-secrets.sh SANDBOX_NAME" >&2
	exit 2
fi
# the name is part of a file name in the directory, as in setup-secrets.sh: a plain name, never a path
case "$1" in
	[!A-Za-z0-9]*|*[!A-Za-z0-9_.-]*)
		echo "cleanup-secrets.sh: the sandbox name must be letters, digits, '.', '_' and '-', starting with a letter or a digit: $1" >&2
		echo "usage: cleanup-secrets.sh SANDBOX_NAME" >&2
		exit 2
		;;
esac

SANDBOX_NAME=$1
VERBOSE=${VERBOSE:-false}
DRY_RUN=${DRY_RUN:-false}

# Clean up bedrock token script, and a temporary file of it (mktemp's six characters after the name)
TOKEN_DIR="${HOME:?cleanup-secrets.sh: HOME is not set}/.local/share/sbx-bedrock"
BEDROCK_TOKEN_SCRIPT="${TOKEN_DIR}/token-${SANDBOX_NAME}.sh"

RC=0
FOUND=false
for FILE in "${BEDROCK_TOKEN_SCRIPT}" "${TOKEN_DIR}/.token-${SANDBOX_NAME}.sh."??????; do
	{ [ -f "${FILE}" ] || [ -L "${FILE}" ]; } || continue
	FOUND=true
	if [ "${VERBOSE}" == "true" ]; then
		echo "cleanup-secrets.sh: removing ${FILE} (sandbox ${SANDBOX_NAME})"
	fi
	if [ "${DRY_RUN}" == "false" ]; then
		if rm -f "${FILE}" && [ ! -e "${FILE}" ] && [ ! -L "${FILE}" ]; then
			if [ "${VERBOSE}" == "true" ]; then
				echo "cleanup-secrets.sh: removed ${FILE}"
			fi
		else
			echo "cleanup-secrets.sh: ERROR - could not remove ${FILE}, which holds the sandbox's Amazon Bedrock API key: remove it by hand" >&2
			RC=1
		fi
	else
		echo "cleanup-secrets.sh: DRY_RUN - would remove: ${FILE}"
	fi
done
if [ "${FOUND}" == "false" ] && [ "${VERBOSE}" == "true" ]; then
	echo "cleanup-secrets.sh: no token script to clean for sandbox ${SANDBOX_NAME}"
fi

# Future: add cleanup for other secret types here

exit ${RC}
