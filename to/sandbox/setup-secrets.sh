#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0

# setup-secrets.sh SANDBOX_NAME - configure sbx secrets for a sandbox from
# environment variables, before sbx create runs (to/sandbox/README.md "TO=sandbox").
#
# Called by run.sh when TO=sandbox, before the sbx create command. Detects
# credentials in the environment (.env.local) and configures the corresponding
# sbx secrets so the sandbox proxy can inject them.
#
# Supported secrets:
#   - bedrock: Amazon Bedrock API key from AWS_BEARER_TOKEN_BEDROCK. sbx runs a
#     secret's --command on the host when the secret is stored and at each
#     refresh, so the key goes into a provider script that prints it:
#     ~/.local/share/sbx-bedrock/token-SANDBOX_NAME.sh, mode 0500, in that
#     directory, mode 0700. The script is written under umask 077 to a temporary
#     file in the directory and moved into place, so a second run (a rotated key)
#     replaces it whole and sbx never runs a half-written one; ./stop.sh removes
#     it (cleanup-secrets.sh). That is a long-term key at rest on this host, so a
#     WARNING names the variable (never its value) and the kit's short-term key:
#     bedrock-token.sh as the secret's command, with AWS_BEARER_TOKEN_BEDROCK
#     unset or proxy-managed (to/sandbox/README.md "Model credential").
#
# Usage:
#   to/sandbox/setup-secrets.sh SANDBOX_NAME
#
# Environment variables:
#   AWS_BEARER_TOKEN_BEDROCK - if set and not "proxy-managed", creates a
#     bedrock secret that provides this key
#   SBX - the sbx command (default: sbx)
#   VERBOSE - if "true", prints what it does (never the key)
#   DRY_RUN - if not "false", prints what it would do and writes nothing
#
# Exit codes:
#   0 - success (secrets configured or none needed)
#   1 - configuration error (a write failed, sbx secret set failed); this run
#       leaves no provider script behind
#   2 - usage error (no sandbox name, or one that is not a plain name: letters,
#       digits, '.', '_' and '-', starting with a letter or a digit)

# Before anything else: no xtrace, which would print the key (bash -x, or xtrace
# in an exported SHELLOPTS)
set +x
set -u

if [ $# -ne 1 ] || [ -z "$1" ]; then
	echo "usage: setup-secrets.sh SANDBOX_NAME" >&2
	exit 2
fi
# the name is part of a file name in the 0700 directory: a plain name, never a path
case "$1" in
	[!A-Za-z0-9]*|*[!A-Za-z0-9_.-]*)
		echo "setup-secrets.sh: the sandbox name must be letters, digits, '.', '_' and '-', starting with a letter or a digit: $1" >&2
		echo "usage: setup-secrets.sh SANDBOX_NAME" >&2
		exit 2
		;;
esac

SANDBOX_NAME=$1
SBX=${SBX:-sbx}
VERBOSE=${VERBOSE:-false}
DRY_RUN=${DRY_RUN:-false}

fail()
{
	echo "setup-secrets.sh: ERROR - $1" >&2
	exit 1
}

# The temporary file of a provider script being written: removed on every exit
# before it is moved into place, a failed write, an interrupt or a signal included
TMP=""
trap '[ -z "${TMP}" ] || rm -f "${TMP}"' EXIT
trap 'exit 1' HUP INT TERM

# warn_long_term <is stored | would be stored> - the variable is named, never its value
warn_long_term()
{
	echo "setup-secrets.sh: WARNING - AWS_BEARER_TOKEN_BEDROCK from the environment: a long-term Amazon Bedrock API key $1 in ${BEDROCK_TOKEN_SCRIPT} until ./stop.sh removes it, and the sandbox's bedrock secret serves that key unchanged at every refresh. For a short-term key instead (12 hours at most, made on this host at each refresh), leave AWS_BEARER_TOKEN_BEDROCK unset or set it to proxy-managed, and set the secret with to/sandbox/bedrock-token.sh as its command (to/sandbox/README.md \"Model credential\")" >&2
}

# Configure bedrock secret from AWS_BEARER_TOKEN_BEDROCK
if [ -n "${AWS_BEARER_TOKEN_BEDROCK:-}" ] && [ "${AWS_BEARER_TOKEN_BEDROCK}" != "proxy-managed" ]; then
	# Install the provider in a persistent location so sbx can call it on refresh,
	# the sandbox name in its file name so multiple sandboxes can coexist
	TOKEN_DIR="${HOME:?setup-secrets.sh: HOME is not set}/.local/share/sbx-bedrock"
	BEDROCK_TOKEN_SCRIPT="${TOKEN_DIR}/token-${SANDBOX_NAME}.sh"

	if [ "${DRY_RUN}" != "false" ]; then
		# DRY_RUN: nothing written, nothing run
		echo "setup-secrets.sh: DRY_RUN - would write ${BEDROCK_TOKEN_SCRIPT} (mode 0500, in a 0700 directory) and run: ${SBX} secret set bedrock --sandbox ${SANDBOX_NAME} --command ${BEDROCK_TOKEN_SCRIPT} --refresh 55m"
		warn_long_term "would be stored"
	else
		if [ "${VERBOSE}" == "true" ]; then
			echo "setup-secrets.sh: configuring sbx secret 'bedrock' for sandbox ${SANDBOX_NAME}"
		fi
		umask 077
		mkdir -p "${TOKEN_DIR}" || fail "could not create ${TOKEN_DIR}"
		chmod 700 "${TOKEN_DIR}" || fail "could not make ${TOKEN_DIR} mode 0700"
		{ [ -d "${TOKEN_DIR}" ] && [ -O "${TOKEN_DIR}" ]; } || fail "${TOKEN_DIR} is not a directory owned by $(id -un)"
		# mv onto a directory, or onto a link to one, would move the file into it
		if [ -L "${BEDROCK_TOKEN_SCRIPT}" ] || { [ -e "${BEDROCK_TOKEN_SCRIPT}" ] && [ ! -f "${BEDROCK_TOKEN_SCRIPT}" ]; }; then
			fail "${BEDROCK_TOKEN_SCRIPT} exists and is not a regular file: remove it, then run again"
		fi
		TMP=$(mktemp "${TOKEN_DIR}/.token-${SANDBOX_NAME}.sh.XXXXXX") || fail "could not create a temporary file in ${TOKEN_DIR}"
		# the key in the script's one command, quoted for the shell that runs it (printf %q)
		{
			echo '#!/bin/bash' \
				&& echo "# Generated by to/sandbox/setup-secrets.sh for the sandbox ${SANDBOX_NAME}: prints the key that was in" \
				&& echo "# AWS_BEARER_TOKEN_BEDROCK, the value of its sbx secret bedrock. ./stop.sh removes this file (cleanup-secrets.sh)." \
				&& printf 'printf %s %q\n' "'%s\n'" "${AWS_BEARER_TOKEN_BEDROCK}"
		} > "${TMP}" || fail "could not write the provider script ${TMP}"
		chmod 500 "${TMP}" || fail "could not make ${TMP} mode 0500"
		mv -f "${TMP}" "${BEDROCK_TOKEN_SCRIPT}" || fail "could not move ${TMP} to ${BEDROCK_TOKEN_SCRIPT}"
		TMP=""
		# sbx gets the script's path, never the key, and not in its environment either
		unset AWS_BEARER_TOKEN_BEDROCK
		warn_long_term "is stored"

		if [ "${VERBOSE}" == "true" ]; then
			echo "setup-secrets.sh: token script: ${BEDROCK_TOKEN_SCRIPT}"
		fi

		"${SBX}" secret set bedrock --sandbox "${SANDBOX_NAME}" \
			--command "${BEDROCK_TOKEN_SCRIPT}" --refresh 55m
		SECRET_RC=$?
		if [ "${SECRET_RC}" != "0" ]; then
			rm -f "${BEDROCK_TOKEN_SCRIPT}"
			echo "setup-secrets.sh: ERROR - failed to set sbx secret for bedrock credential (exit ${SECRET_RC}); ${BEDROCK_TOKEN_SCRIPT} removed" >&2
			exit 1
		elif [ "${VERBOSE}" == "true" ]; then
			echo "setup-secrets.sh: sbx secret 'bedrock' configured successfully"
		fi
	fi
elif [ "${VERBOSE}" == "true" ]; then
	if [ -z "${AWS_BEARER_TOKEN_BEDROCK:-}" ]; then
		echo "setup-secrets.sh: no AWS_BEARER_TOKEN_BEDROCK in environment, skipping bedrock secret"
	elif [ "${AWS_BEARER_TOKEN_BEDROCK}" == "proxy-managed" ]; then
		echo "setup-secrets.sh: AWS_BEARER_TOKEN_BEDROCK=proxy-managed, assuming sbx secret already configured"
	fi
fi

# Future: add support for other secrets here (e.g., other cloud providers)

exit 0
