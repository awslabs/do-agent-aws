#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0

# Host-side test of ./login.sh, the registry login for push.sh and pull.sh: login.sh, .env and .fun are copied into
# ./scratch/test-login (gitignored), each check with its own planted .env.local or none, and stubs of aws and docker on
# PATH record every word they get: aws prints a planted token for get-login-password, docker keeps what it reads on
# stdin. No real aws or docker command runs, nothing goes to the network, and nothing of the checkout is read for a
# setting or written. The token must reach docker on stdin only: after every run of every check it is in no stub's
# words and not in login.sh's output.
# Each check FAILS if the property is removed:
#   1. REGISTRY empty (.env's default) and no .env.local at all: exit 1 with one ERROR line naming REGISTRY, no line
#      about a missing .env.local, and neither aws nor docker ran - docker login without a host is Docker Hub, which must
#      never receive an ECR token
#   2. a REGISTRY that does not start with an Amazon ECR registry host (PLANTED: another registry's path, a Docker Hub
#      namespace, the ECR host name inside another host's name and after another host, the FIPS and the dual-stack host
#      names inside another host's name, the ECR host followed by @ and another host, an 11-digit account, a scheme, a
#      port, Amazon ECR Public, a second line): exit 1 with one ERROR line naming it, nothing ran
#   3. an ECR registry host in .env.local, with the trailing / and without, with a repository path (team/), in its FIPS
#      and its two dual-stack forms, in six regions (us-gov-west-1 among them): the two commands are aws ecr
#      get-login-password --region <the host's region> (PLANTED: AWS_REGION and AWS_DEFAULT_REGION name another one) and
#      docker login --username AWS --password-stdin <the host alone, no path, no slash>; docker read the planted token
#      on stdin; exit 0
#   4. ./login.sh public: aws ecr-public get-login-password --region us-east-1 and docker login --username AWS
#      --password-stdin public.ecr.aws, the token on stdin, exit 0, with REGISTRY empty (public needs none)
#   5. ./login.sh <registry>: docker login <registry>, the argument one word (PLANTED: a space and a glob in it), no aws;
#      two arguments, or an option: exit 2 with the usage line and nothing ran; -h prints the usage, exit 0
#   6. a token command that fails (PLANTED: aws exits 255 and prints nothing, while the docker stub exits 0 on its empty
#      stdin): exit 1 with one ERROR line, in the ECR and the public mode - the pipe's failure is login.sh's

BASE_DIR="$(cd "$(dirname "$0")" && pwd)"
D=${BASE_DIR}/scratch/test-login
rm -rf "${D:?}"
mkdir -p "${D}/copy" "${D}/bin"

fail()
{
	echo "Test-login FAILED: $1"
	exit 1
}

cp "${BASE_DIR}/login.sh" "${BASE_DIR}/.env" "${BASE_DIR}/.fun" "${D}/copy/" || fail "could not copy login.sh and the files it reads"
# the planted token: no real credential, and a word that nothing else in the test carries
TOKEN="PLANTEDECRTOKEN-$$-${RANDOM}${RANDOM}"
# every stub appends one line to ${STUB_CALLS}: the program's name and its words, each followed by |, in one write -
# aws and docker run at the same time in login.sh's pipe, and lines written piece by piece would interleave
cat > "${D}/bin/aws" << 'EOF2'
#!/bin/bash
# test-login.sh's aws: records its words; get-login-password (ecr, ecr-public) prints ${STUB_TOKEN}, or with
# ${STUB_AWS_RC} set prints nothing on stdout and exits with it
printf -v W '%s|' "$@"
printf 'aws|%s\n' "${W}" >> "${STUB_CALLS}"
case "$1 $2" in
	"ecr get-login-password"|"ecr-public get-login-password")
		[ "${STUB_AWS_RC:-0}" == "0" ] || { echo "planted: Unable to locate credentials" >&2; exit "${STUB_AWS_RC}"; }
		printf '%s\n' "${STUB_TOKEN}"
		;;
esac
exit 0
EOF2
cat > "${D}/bin/docker" << 'EOF2'
#!/bin/bash
# test-login.sh's docker: records its words, keeps its stdin in ${STUB_STDIN} for --password-stdin, and exits 0 whatever
# it read (an empty password included), so only login.sh's own checks can fail a login
printf -v W '%s|' "$@"
printf 'docker|%s\n' "${W}" >> "${STUB_CALLS}"
case " $* " in *" --password-stdin "*) cat > "${STUB_STDIN}" ;; esac
echo "Login Succeeded"
exit 0
EOF2
chmod +x "${D}/bin/aws" "${D}/bin/docker"

# local_env [<line>...] - the copy's .env.local, the lines given; no_local_env - no .env.local at all
local_env() { printf '%s\n' "$@" > "${D}/copy/.env.local"; }
no_local_env() { rm -f "${D:?}/copy/.env.local"; }
# run [NAME=value...] [-- <arguments>] - ./login.sh in the copy with the stubs on PATH, AWS_REGION and AWS_DEFAULT_REGION
# planted (a region no check expects) and those variables; its output in ${D}/out, the stub calls in ${D}/calls (one a
# line) and docker's stdin in ${D}/stdin; prints login.sh's exit status
run()
{
	local VARS=()
	while [ $# -gt 0 ] && [ "$1" != "--" ]; do VARS+=("$1"); shift; done
	[ "$1" == "--" ] && shift
	rm -f "${D:?}/calls" "${D:?}/stdin"
	( cd "${D}/copy" && env PATH="${D}/bin:${PATH}" STUB_CALLS="${D}/calls" STUB_STDIN="${D}/stdin" STUB_TOKEN="${TOKEN}" \
		AWS_REGION=eu-north-1 AWS_DEFAULT_REGION=eu-north-1 "${VARS[@]}" ./login.sh "$@" ) > "${D}/out" 2>&1
	echo $?
}
out() { tail -3 "${D}/out" | cut -c1-300 | tr '\n' ' '; }
calls() { sort "${D}/calls" 2> /dev/null | tr '\n' ' '; }
# no_token <check> - the token is in no stub's words and not in login.sh's output (the message never prints it)
no_token()
{
	grep -qF -- "${TOKEN}" "${D}/calls" 2> /dev/null && fail "$1: the token is in a command's words: $(sed "s/${TOKEN}/<token>/g" "${D}/calls" | tr '\n' ' ')"
	grep -qF -- "${TOKEN}" "${D}/out" && fail "$1: the token is in login.sh's output"
	return 0
}
# refused <check> <case> <words> - for <case>: exit 1, one ERROR line that carries <words>, nothing ran
refused()
{
	[ "${RC}" == "1" ] || fail "$1: login.sh exited ${RC} for $2 (expected 1): $(out)"
	[ "$(grep -c '^login.sh: ERROR' "${D}/out")" == "1" ] || fail "$1: not exactly one ERROR line for $2: $(out)"
	grep '^login.sh: ERROR' "${D}/out" | grep -qF -- "$3" || fail "$1: the ERROR line for $2 does not name $3: $(out)"
	[ -e "${D}/calls" ] && fail "$1: aws or docker ran for $2: $(calls)"
	no_token "$1"
}

# --- 1. REGISTRY empty, no .env.local ---
no_local_env
RC=$(run)
refused 1 "an empty REGISTRY" "REGISTRY is empty"
grep -q '\.env\.local.*No such file' "${D}/out" && fail "1: a missing .env.local is reported as an error: $(out)"
echo "ok 1 - REGISTRY empty, no .env.local: exit 1, one ERROR line naming REGISTRY, nothing about the missing .env.local, neither aws nor docker ran"

# --- 2. a REGISTRY that is not an Amazon ECR registry host ---
N=0
for V in registry.company.com/demo/ myaccount/ 123456789012.dkr.ecr.us-east-1.amazonaws.com.attacker.example/ \
	attacker.example/123456789012.dkr.ecr.us-east-1.amazonaws.com/ 12345678901.dkr.ecr.us-east-1.amazonaws.com/ \
	123456789012.dkr.ecr-fips.us-east-1.amazonaws.com.attacker.example/ 123456789012.dkr-ecr.us-east-1.on.aws.attacker.example/ \
	123456789012.dkr.ecr.us-east-1.amazonaws.com@attacker.example/ https://123456789012.dkr.ecr.us-east-1.amazonaws.com/ \
	123456789012.dkr.ecr.us-east-1.amazonaws.com:443/ 123456789012.dkr.ecr..amazonaws.com/ public.ecr.aws/ \
	"$(printf '123456789012.dkr.ecr.us-east-1.amazonaws.com\nattacker.example')"; do
	local_env "$(printf 'export REGISTRY=%q' "${V}")"
	RC=$(run)
	refused 2 "REGISTRY=${V%%$'\n'*}" "REGISTRY=${V%%$'\n'*}"
	N=$((N + 1))
done
echo "ok 2 - ${N} values of REGISTRY that are not an Amazon ECR registry host: each exit 1, one ERROR line naming it, nothing ran"

# --- 3. an ECR registry host: the token from the host's region, to docker login on stdin ---
N=0
for V in 123456789012.dkr.ecr.ap-southeast-2.amazonaws.com/:ap-southeast-2 210987654321.dkr.ecr.eu-central-1.amazonaws.com:eu-central-1 \
	123456789012.dkr.ecr.us-gov-west-1.amazonaws.com/:us-gov-west-1 123456789012.dkr.ecr.us-east-1.amazonaws.com/team/:us-east-1 \
	123456789012.dkr.ecr-fips.us-gov-west-1.amazonaws.com/:us-gov-west-1 123456789012.dkr-ecr.eu-west-1.on.aws/team/sub:eu-west-1 \
	210987654321.dkr-ecr-fips.us-east-2.on.aws:us-east-2; do
	R=${V##*:}
	V=${V%:*}
	H=${V%%/*}
	local_env "export REGISTRY=${V}"
	RC=$(run)
	[ "${RC}" == "0" ] || fail "3: login.sh exited ${RC} for REGISTRY=${V} (expected 0): $(out)"
	[ "$(calls)" == "aws|ecr|get-login-password|--region|${R}| docker|login|--username|AWS|--password-stdin|${H}| " ] \
		|| fail "3: REGISTRY=${V} did not run exactly aws ecr get-login-password --region ${R} and docker login --username AWS --password-stdin ${H}: $(calls)"
	[ "$(cat "${D}/stdin" 2> /dev/null)" == "${TOKEN}" ] || fail "3: docker login did not read the token on stdin for REGISTRY=${V}"
	grep -qF "Logging in to ${H} " "${D}/out" || fail "3: login.sh does not say which registry it logs in to: $(out)"
	no_token 3
	N=$((N + 1))
done
echo "ok 3 - ${N} ECR registry hosts (with the trailing / and without, with a repository path, FIPS and dual-stack, us-gov-west-1 among them): aws ecr get-login-password --region <the host's region>, not AWS_REGION's, piped to docker login --username AWS --password-stdin <the host alone>; the token on stdin only; exit 0"

# --- 4. ./login.sh public ---
no_local_env
RC=$(run -- public)
[ "${RC}" == "0" ] || fail "4: ./login.sh public exited ${RC} (expected 0): $(out)"
[ "$(calls)" == "aws|ecr-public|get-login-password|--region|us-east-1| docker|login|--username|AWS|--password-stdin|public.ecr.aws| " ] \
	|| fail "4: ./login.sh public did not run exactly aws ecr-public get-login-password --region us-east-1 and docker login --username AWS --password-stdin public.ecr.aws: $(calls)"
[ "$(cat "${D}/stdin" 2> /dev/null)" == "${TOKEN}" ] || fail "4: docker login did not read the token on stdin"
no_token 4
echo "ok 4 - ./login.sh public: aws ecr-public get-login-password --region us-east-1 piped to docker login --username AWS --password-stdin public.ecr.aws, the token on stdin only, exit 0, REGISTRY empty"

# --- 5. ./login.sh <registry>, and the usage ---
RC=$(run -- registry.example.com:5000)
[ "${RC}" == "0" ] && [ "$(calls)" == "docker|login|registry.example.com:5000| " ] || fail "5: ./login.sh <registry> is not docker login <registry> alone (rc ${RC}): $(calls)"
# PLANTED: a word that the shell would split and expand, unquoted
RC=$(run -- 'registry.example.com *')
[ "${RC}" == "0" ] && [ "$(calls)" == "docker|login|registry.example.com *| " ] || fail "5: the registry argument did not reach docker login as one word (rc ${RC}): $(calls)"
for A in "a.example b.example" "-p"; do
	# shellcheck disable=SC2086  # the two words, as a caller typed them
	RC=$(run -- ${A})
	[ "${RC}" == "2" ] || fail "5: ./login.sh ${A} exited ${RC} (expected 2): $(out)"
	grep -q '^usage: ./login.sh' "${D}/out" || fail "5: ./login.sh ${A} did not print the usage line: $(out)"
	[ -e "${D}/calls" ] && fail "5: ./login.sh ${A} ran something: $(calls)"
done
RC=$(run -- -h)
[ "${RC}" == "0" ] && grep -q '^usage: ./login.sh' "${D}/out" && [ ! -e "${D}/calls" ] || fail "5: ./login.sh -h did not print the usage alone (rc ${RC}): $(out)"
no_token 5
echo "ok 5 - ./login.sh <registry>: docker login <registry>, the argument one word, no aws; two arguments or an option: exit 2 with the usage line, nothing ran; -h prints the usage"

# --- 6. a token command that fails fails the login ---
local_env "export REGISTRY=123456789012.dkr.ecr.us-east-1.amazonaws.com/"
for A in "" public; do
	# shellcheck disable=SC2086  # no argument, or the one word
	RC=$(run STUB_AWS_RC=255 -- ${A})
	[ "${RC}" == "1" ] || fail "6: ./login.sh ${A} exited ${RC} when aws get-login-password failed (expected 1; the pipe's failure must be login.sh's): $(out)"
	[ "$(grep -c '^login.sh: ERROR' "${D}/out")" == "1" ] || fail "6: not exactly one ERROR line when aws get-login-password failed: $(out)"
	grep -q 'planted: Unable to locate credentials' "${D}/out" || fail "6: aws's own error is not in login.sh's output: $(out)"
	no_token 6
done
echo "ok 6 - aws get-login-password failing (exit 255, nothing on stdout; docker exits 0 on the empty stdin): exit 1 with one ERROR line, in the ECR and the public mode"

echo "Test-login succeeded"
