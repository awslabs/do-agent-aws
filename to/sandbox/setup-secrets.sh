#!/bin/bash

# setup-secrets.sh SANDBOX_NAME - configure sbx secrets for a sandbox from
# environment variables, before sbx create runs (to/sandbox/README.md "TO=sandbox").
#
# Called by run.sh when TO=sandbox, before the sbx create command. Detects
# credentials in the environment (.env.local) and configures the corresponding
# sbx secrets so the sandbox proxy can inject them.
#
# Supported secrets:
#   - bedrock: Amazon Bedrock API key from AWS_BEARER_TOKEN_BEDROCK
#
# Usage:
#   to/sandbox/setup-secrets.sh SANDBOX_NAME
#
# Environment variables:
#   AWS_BEARER_TOKEN_BEDROCK - if set and not "proxy-managed", creates a
#     bedrock secret that provides this token
#   SBX - the sbx command (default: sbx)
#   VERBOSE - if "true", prints what it does
#   DRY_RUN - if "true", prints commands without running them
#
# Exit codes:
#   0 - success (secrets configured or none needed)
#   1 - configuration error (missing sandbox name, sbx command failed)
#   2 - usage error

set -u

if [ $# -ne 1 ] || [ -z "$1" ]; then
	echo "usage: setup-secrets.sh SANDBOX_NAME" >&2
	exit 2
fi

SANDBOX_NAME=$1
SBX=${SBX:-sbx}
VERBOSE=${VERBOSE:-false}
DRY_RUN=${DRY_RUN:-false}

# Track created token scripts for cleanup on error
TOKEN_SCRIPTS=()

cleanup_on_error() {
	for script in "${TOKEN_SCRIPTS[@]}"; do
		rm -f "${script}"
	done
}

trap cleanup_on_error ERR

# Configure bedrock secret from AWS_BEARER_TOKEN_BEDROCK
if [ -n "${AWS_BEARER_TOKEN_BEDROCK:-}" ] && [ "${AWS_BEARER_TOKEN_BEDROCK}" != "proxy-managed" ]; then
	# Create a secure temporary script that outputs the bearer token
	# Install it in a persistent location so sbx can call it on refresh
	TOKEN_DIR="${HOME}/.local/share/sbx-bedrock"
	mkdir -p "${TOKEN_DIR}"
	chmod 700 "${TOKEN_DIR}"

	# Use sandbox name in the script filename so multiple sandboxes can coexist
	BEDROCK_TOKEN_SCRIPT="${TOKEN_DIR}/token-${SANDBOX_NAME}.sh"

	cat > "${BEDROCK_TOKEN_SCRIPT}" << 'EOF'
#!/bin/bash
# Auto-generated bearer token provider
# Created by to/sandbox/setup-secrets.sh
set -u
EOF

	# Append the token (properly escaped)
	printf 'echo %q\n' "${AWS_BEARER_TOKEN_BEDROCK}" >> "${BEDROCK_TOKEN_SCRIPT}"
	chmod 500 "${BEDROCK_TOKEN_SCRIPT}"
	TOKEN_SCRIPTS+=("${BEDROCK_TOKEN_SCRIPT}")

	if [ "${VERBOSE}" == "true" ]; then
		echo "setup-secrets.sh: configuring sbx secret 'bedrock' for sandbox ${SANDBOX_NAME}"
		echo "setup-secrets.sh: token script: ${BEDROCK_TOKEN_SCRIPT}"
	fi

	if [ "${DRY_RUN}" == "false" ]; then
		"${SBX}" secret set bedrock --sandbox "${SANDBOX_NAME}" \
			--command "${BEDROCK_TOKEN_SCRIPT}" --refresh 55m
		SECRET_RC=$?
		if [ "${SECRET_RC}" != "0" ]; then
			echo "setup-secrets.sh: ERROR - failed to set sbx secret for bedrock credential (exit ${SECRET_RC})" >&2
			cleanup_on_error
			exit 1
		elif [ "${VERBOSE}" == "true" ]; then
			echo "setup-secrets.sh: sbx secret 'bedrock' configured successfully"
		fi
	else
		echo "setup-secrets.sh: DRY_RUN - would run: ${SBX} secret set bedrock --sandbox ${SANDBOX_NAME} --command ${BEDROCK_TOKEN_SCRIPT} --refresh 55m"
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
