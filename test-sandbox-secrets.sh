#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0

# Host-side test of to/sandbox/setup-secrets.sh and to/sandbox/cleanup-secrets.sh, which run.sh and stop.sh run for
# TO=sandbox (to/sandbox/README.md "Automatic secret setup with TO=sandbox"): both scripts are copied into
# ./scratch/test-sandbox-secrets (gitignored), every check gets a fresh HOME there, and an sbx stub on PATH records every
# call's words and, apart, whether AWS_BEARER_TOKEN_BEDROCK reached its environment; for secret set it runs the --command
# as sbx does when it stores a secret (from another directory) and keeps what it printed, the stored value. The keys are
# planted, no real credential: each carries the marker PLANTEDKEY and what a shell would act on ($(...), quotes, a space,
# a semicolon). No real sbx runs, nothing goes to the network, and nothing of the checkout or of the real HOME is read or
# written. After every run of every check the marker is in no sbx call's words and in none of the scripts' output.
# Each check FAILS if the property is removed:
#   1. a key in AWS_BEARER_TOKEN_BEDROCK: exit 0; ~/.local/share/sbx-bedrock is mode 0700 and holds token-<name>.sh, mode
#      0500, and nothing else (no temporary file); run as sbx runs it (another directory, an empty environment) the script
#      prints the key exactly and runs nothing of it; sbx ran once, secret set bedrock --sandbox <name> --command <that
#      path> --refresh 55m, and stored the key
#   2. a second run with a NEW key and no cleanup between (a rotated key; the first run's 0500 file in place): exit 0, the
#      script prints the new key and sbx stored the new key; the file was replaced whole (another file than the first
#      run's, which a second name keeps: written beside it and moved into place, never rewritten in place), 0700 and 0500
#      again, nothing else in the directory, no "Permission denied"
#   3. one WARNING: it names AWS_BEARER_TOKEN_BEDROCK, says a long-term key is stored in the script's path until ./stop.sh
#      removes it, and names the short-term key the kit documents (bedrock-token.sh, the README's "Model credential")
#   4. DRY_RUN=true: exit 0, nothing at all under HOME, sbx never ran; the output names the path and the sbx command
#   5. no key (unset, empty) or AWS_BEARER_TOKEN_BEDROCK=proxy-managed: exit 0, nothing under HOME, sbx never ran
#   6. a write that fails exits 1 with one ERROR line, sbx never runs and no file holds the key (PLANTED: a file where the
#      directory goes; a directory where the script goes); sbx secret set failing (PLANTED: exit 3): exit 1, one ERROR
#      line, the script removed
#   7. the key is never printed and never passed on: under bash -x and with VERBOSE=true the output does not carry it, and
#      sbx never had it in its environment
#   8. a sandbox name that is not a plain name (PLANTED: a path, ../, a leading - and ., a newline, empty, two names):
#      exit 2, nothing under HOME, sbx never ran
#   9. cleanup-secrets.sh <name> removes exactly what setup-secrets.sh created: the script, and a temporary file a killed
#      run left (PLANTED); the directory stays, and so do the other sandboxes' files (PLANTED: <name>-prebuild's script
#      and temporary file, another's script) and the README's helper bedrock-token.sh (PLANTED); DRY_RUN=true removes
#      nothing; a second cleanup exits 0; a name that is a path is refused (exit 2)

BASE_DIR="$(cd "$(dirname "$0")" && pwd)"
D=${BASE_DIR}/scratch/test-sandbox-secrets
rm -rf "${D:?}"
mkdir -p "${D}/copy/to/sandbox" "${D}/bin" "${D}/cwd" "${D}/sbx-cwd"

fail()
{
	echo "Test-sandbox-secrets FAILED: $1"
	exit 1
}

cp "${BASE_DIR}/to/sandbox/setup-secrets.sh" "${BASE_DIR}/to/sandbox/cleanup-secrets.sh" "${D}/copy/to/sandbox/" \
	|| fail "could not copy setup-secrets.sh and cleanup-secrets.sh"
NAME=test-secrets-agent
MARK=PLANTEDKEY
RUN_WITH=""
# the planted keys: the marker, and what a shell would act on if the key were not quoted for it
KEY1="ABSK${MARK}one/+= \$(touch ran-one) 'q' \"d\" ;x"
KEY2="ABSK${MARK}two/+= \$(touch ran-two) 'q' \"d\" ;x"
cat > "${D}/bin/sbx" << 'EOF2'
#!/bin/bash
# test-sandbox-secrets.sh's sbx: one line of words in ${STUB_CALLS}, each followed by |, and a line in ${STUB_ENV} when
# AWS_BEARER_TOKEN_BEDROCK reached its environment; secret set runs its --command from ${STUB_CWD}, as sbx does when it
# stores a secret, keeps what it printed in ${STUB_STORED} and exits ${STUB_SECRET_RC:-0}
{ printf 'sbx|'; printf '%s|' "$@"; echo; } >> "${STUB_CALLS}"
[ -n "${AWS_BEARER_TOKEN_BEDROCK+set}" ] && echo "sbx $1 $2" >> "${STUB_ENV}"
if [ "$1 $2" == "secret set" ]; then
	C=""
	while [ $# -gt 0 ]; do [ "$1" == "--command" ] && C=$2; shift; done
	[ -n "${C}" ] && ( cd "${STUB_CWD}" && env -i PATH=/usr/bin:/bin "${C}" ) > "${STUB_STORED}" 2> /dev/null
	exit "${STUB_SECRET_RC:-0}"
fi
exit 0
EOF2
chmod +x "${D}/bin/sbx"

# fresh_home <check> - a new, empty HOME for the check: ${H}, the directory ${TD} and the script ${TS} in it
fresh_home()
{
	H=${D}/home-$1
	rm -rf "${H:?}"
	mkdir -p "${H}"
	TD=${H}/.local/share/sbx-bedrock
	TS=${TD}/token-${NAME}.sh
}
# run <script> [NAME=value...] [-- <arguments>] - to/sandbox/<script> in the copy, as run.sh and stop.sh run it, with the
# stub on PATH, HOME=${H}, none of the caller's AWS_BEARER_TOKEN_BEDROCK, DRY_RUN, VERBOSE or SBX, then those variables;
# the sandbox name ${NAME} unless arguments are given; RUN_WITH (bash -x) in front when set. Its output in ${D}/out, the
# sbx calls in ${D}/calls, the environment record in ${D}/env and the stored value in ${D}/stored; prints its exit status
run()
{
	local S=$1 VARS=()
	shift
	while [ $# -gt 0 ] && [ "$1" != "--" ]; do VARS+=("$1"); shift; done
	[ "$1" == "--" ] && shift
	[ $# -gt 0 ] || set -- "${NAME}"
	rm -f "${D:?}/calls" "${D:?}/env" "${D:?}/stored"
	# shellcheck disable=SC2086  # RUN_WITH is words (bash -x), or nothing
	( cd "${D}/copy" && env -u AWS_BEARER_TOKEN_BEDROCK -u DRY_RUN -u VERBOSE -u SBX PATH="${D}/bin:${PATH}" HOME="${H}" \
		STUB_CALLS="${D}/calls" STUB_ENV="${D}/env" STUB_STORED="${D}/stored" STUB_CWD="${D}/sbx-cwd" "${VARS[@]}" \
		${RUN_WITH} "./to/sandbox/${S}" "$@" ) > "${D}/out" 2>&1
	echo $?
}
out() { tail -3 "${D}/out" | sed "s/${MARK}/<marker>/g" | cut -c1-300 | tr '\n' ' '; }
calls() { cat "${D}/calls" 2> /dev/null | sed "s/${MARK}/<marker>/g"; }
# perm <path> <mode> - <path> has exactly the permission bits <mode> (find -perm reads them alike on macOS and Linux)
perm() { [ -n "$(find "$1" -maxdepth 0 -perm "$2" 2> /dev/null)" ]; }
# entries <directory> - the names in it, dot files included, sorted, each followed by a space
entries()
{
	local F
	for F in "$1"/* "$1"/.[!.]* "$1"/..?*; do
		if [ -e "${F}" ] || [ -L "${F}" ]; then printf '%s\n' "${F##*/}"; fi
	done | LC_ALL=C sort | tr '\n' ' '
}
# provider - the token script run as sbx runs it: from another directory, with an empty environment
provider() { ( cd "${D}/cwd" && env -i PATH=/usr/bin:/bin "${TS}" ) 2> /dev/null; }
# clean <check> - the marker is in no sbx call's words and not in the output, and nothing of a key ran
clean()
{
	grep -qF -- "${MARK}" "${D}/calls" 2> /dev/null && fail "$1: the key is in an sbx call's words: $(calls | tr '\n' ' ')"
	grep -qF -- "${MARK}" "${D}/out" && fail "$1: the key is in the script's output"
	for F in "${D}/copy/ran-one" "${D}/copy/ran-two" "${D}/cwd/ran-one" "${D}/cwd/ran-two" "${D}/sbx-cwd/ran-one" "${D}/sbx-cwd/ran-two"; do
		[ -e "${F}" ] && fail "$1: a part of the key ran as a command (${F} was created)"
	done
	return 0
}
# untouched <check> <case> - nothing under HOME and no sbx call
untouched()
{
	[ -z "$(find "${H}" -mindepth 1 2> /dev/null | head -1)" ] || fail "$1: $2 wrote under HOME: $(find "${H}" -mindepth 1 | sed "s|${H}|~|" | tr '\n' ' ')"
	[ -e "${D}/calls" ] && fail "$1: $2 ran sbx: $(calls | tr '\n' ' ')"
	return 0
}
SECRET_SET="sbx|secret|set|bedrock|--sandbox|${NAME}|--command|"

# --- 1. a key: the 0500 script in the 0700 directory prints it, and sbx stores it ---
fresh_home 1
RC=$(run setup-secrets.sh AWS_BEARER_TOKEN_BEDROCK="${KEY1}")
[ "${RC}" == "0" ] || fail "1: setup-secrets.sh exited ${RC} with a key in AWS_BEARER_TOKEN_BEDROCK (expected 0): $(out)"
[ -d "${TD}" ] && perm "${TD}" 700 || fail "1: ${TD} is not a directory of mode 0700: $(ls -ld "${TD}" 2>&1)"
[ -f "${TS}" ] && perm "${TS}" 500 || fail "1: ${TS} is not a file of mode 0500: $(ls -l "${TS}" 2>&1)"
[ "$(entries "${TD}")" == "token-${NAME}.sh " ] || fail "1: the directory holds more than the script: $(entries "${TD}")"
[ "$(provider)" == "${KEY1}" ] || fail "1: the script, run as sbx runs it, does not print the key exactly"
[ "$(calls)" == "${SECRET_SET}${TS}|--refresh|55m|" ] || fail "1: sbx did not run exactly once, secret set bedrock --sandbox ${NAME} --command ${TS} --refresh 55m: $(calls | tr '\n' ' ')"
[ "$(cat "${D}/stored" 2> /dev/null)" == "${KEY1}" ] || fail "1: the value sbx stored from the script is not the key"
clean 1
echo "ok 1 - a key: token-${NAME}.sh mode 0500 alone in ~/.local/share/sbx-bedrock mode 0700, printing the key exactly and running nothing of it; sbx secret set bedrock --sandbox ${NAME} --command <it> --refresh 55m, once, stored the key"

# --- 2. a rotated key: the second run replaces the script whole ---
# the first run's file, kept by a second name outside the directory: the same file after the run means a rewrite in place
ln "${TS}" "${D}/first-script" || fail "2: could not link the first run's script"
RC=$(run setup-secrets.sh AWS_BEARER_TOKEN_BEDROCK="${KEY2}")
[ "${RC}" == "0" ] || fail "2: the second run with a new key exited ${RC} (expected 0): $(out)"
[ "$(provider)" == "${KEY2}" ] || fail "2: after the second run the script does not print the NEW key (the rotated key is ignored): $(out)"
[ "$(cat "${D}/stored" 2> /dev/null)" == "${KEY2}" ] || fail "2: the value sbx stored at the second run is not the new key"
grep -q "Permission denied" "${D}/out" && fail "2: the second run could not write the script: $(out)"
[ "${TS}" -ef "${D}/first-script" ] && fail "2: the script was rewritten in place (the same file), not written beside it and moved into place"
rm -f "${D}/first-script"
perm "${TD}" 700 && perm "${TS}" 500 || fail "2: after the second run ${TD} is not mode 0700 or ${TS} not mode 0500"
[ "$(entries "${TD}")" == "token-${NAME}.sh " ] || fail "2: the directory holds more than the script after the second run: $(entries "${TD}")"
[ "$(calls)" == "${SECRET_SET}${TS}|--refresh|55m|" ] || fail "2: the second run's sbx call changed: $(calls | tr '\n' ' ')"
clean 2
echo "ok 2 - a second run with a new key over the first run's 0500 script: exit 0, the script prints the new key and sbx stored it; the file replaced whole (another file than the first run's), 0700 and 0500, nothing else beside it"

# --- 3. the WARNING ---
fresh_home 3
RC=$(run setup-secrets.sh AWS_BEARER_TOKEN_BEDROCK="${KEY1}")
[ "${RC}" == "0" ] || fail "3: setup-secrets.sh exited ${RC} (expected 0): $(out)"
[ "$(grep -c 'WARNING' "${D}/out")" == "1" ] || fail "3: not exactly one WARNING line with a key from the environment: $(out)"
W=$(grep 'WARNING' "${D}/out")
for P in "AWS_BEARER_TOKEN_BEDROCK" "long-term" "is stored in ${TS} until ./stop.sh removes it" "bedrock-token.sh" "to/sandbox/README.md \"Model credential\""; do
	echo "${W}" | grep -qF -- "${P}" || fail "3: the WARNING does not carry '${P}': ${W}"
done
clean 3
echo "ok 3 - one WARNING names AWS_BEARER_TOKEN_BEDROCK, says a long-term key is stored in ${TS##*/} until ./stop.sh removes it, and names bedrock-token.sh and the README's \"Model credential\"; the key not in it"

# --- 4. DRY_RUN writes nothing ---
fresh_home 4
RC=$(run setup-secrets.sh AWS_BEARER_TOKEN_BEDROCK="${KEY1}" DRY_RUN=true)
[ "${RC}" == "0" ] || fail "4: setup-secrets.sh with DRY_RUN=true exited ${RC} (expected 0): $(out)"
untouched 4 "DRY_RUN=true"
grep -qF "DRY_RUN - would write ${TS}" "${D}/out" && grep -qF "secret set bedrock --sandbox ${NAME} --command ${TS} --refresh 55m" "${D}/out" \
	|| fail "4: the DRY_RUN output does not name the script and the sbx command: $(out)"
clean 4
echo "ok 4 - DRY_RUN=true: exit 0, nothing under HOME, sbx never ran; the output names the script and the sbx command"

# --- 5. no key, or proxy-managed: nothing ---
for V in "-" "" proxy-managed; do
	fresh_home 5
	if [ "${V}" == "-" ]; then RC=$(run setup-secrets.sh VERBOSE=true); else RC=$(run setup-secrets.sh VERBOSE=true AWS_BEARER_TOKEN_BEDROCK="${V}"); fi
	[ "${RC}" == "0" ] || fail "5: setup-secrets.sh exited ${RC} with AWS_BEARER_TOKEN_BEDROCK '${V}' (expected 0): $(out)"
	untouched 5 "AWS_BEARER_TOKEN_BEDROCK '${V}'"
done
echo "ok 5 - AWS_BEARER_TOKEN_BEDROCK unset, empty or proxy-managed: exit 0, nothing under HOME, sbx never ran"

# --- 6. a write that fails, and sbx secret set failing ---
fresh_home 6
mkdir -p "${TD%/*}" && : > "${TD}"
RC=$(run setup-secrets.sh AWS_BEARER_TOKEN_BEDROCK="${KEY1}")
[ "${RC}" == "1" ] || fail "6: setup-secrets.sh exited ${RC} with a file where its directory goes (expected 1): $(out)"
[ "$(grep -c '^setup-secrets.sh: ERROR' "${D}/out")" == "1" ] || fail "6: not exactly one ERROR line when the directory cannot be made: $(out)"
[ -e "${D}/calls" ] && fail "6: sbx ran after a write that failed: $(calls | tr '\n' ' ')"
[ ! -s "${TD}" ] && [ "$(find "${H}" -type f | wc -l | tr -d ' ')" == "1" ] || fail "6: a file was written although the directory could not be made: $(find "${H}" -type f | tr '\n' ' ')"
fresh_home 6
mkdir -p "${TS}"
RC=$(run setup-secrets.sh AWS_BEARER_TOKEN_BEDROCK="${KEY1}")
[ "${RC}" == "1" ] || fail "6: setup-secrets.sh exited ${RC} with a directory where its script goes (expected 1): $(out)"
[ "$(grep -c '^setup-secrets.sh: ERROR' "${D}/out")" == "1" ] || fail "6: not exactly one ERROR line when the script cannot be written: $(out)"
[ -e "${D}/calls" ] && fail "6: sbx ran after a write that failed: $(calls | tr '\n' ' ')"
[ -z "$(find "${H}" -type f)" ] || fail "6: a file was left behind after a write that failed: $(find "${H}" -type f | tr '\n' ' ')"
fresh_home 6
RC=$(run setup-secrets.sh AWS_BEARER_TOKEN_BEDROCK="${KEY1}" STUB_SECRET_RC=3)
[ "${RC}" == "1" ] || fail "6: setup-secrets.sh exited ${RC} when sbx secret set exited 3 (expected 1): $(out)"
[ "$(grep -c '^setup-secrets.sh: ERROR' "${D}/out")" == "1" ] && grep -q '^setup-secrets.sh: ERROR.*(exit 3)' "${D}/out" || fail "6: no one ERROR line with sbx's status: $(out)"
[ "$(calls | grep -c '^sbx|secret|set|')" == "1" ] || fail "6: sbx secret set did not run once: $(calls | tr '\n' ' ')"
[ -z "$(find "${H}" -type f)" ] || fail "6: the script is left behind after sbx secret set failed: $(find "${H}" -type f | tr '\n' ' ')"
clean 6
echo "ok 6 - a file where the directory goes and a directory where the script goes: exit 1, one ERROR line, sbx never ran, no file with the key; sbx secret set exiting 3: exit 1, one ERROR line with the status, the script removed"

# --- 7. never printed, never passed on ---
fresh_home 7
RC=$(RUN_WITH="bash -x" run setup-secrets.sh AWS_BEARER_TOKEN_BEDROCK="${KEY1}" VERBOSE=true)
[ "${RC}" == "0" ] || fail "7: setup-secrets.sh under bash -x exited ${RC} (expected 0): $(out)"
clean 7
[ "$(provider)" == "${KEY1}" ] || fail "7: under bash -x the script does not print the key"
[ -e "${D}/env" ] && fail "7: AWS_BEARER_TOKEN_BEDROCK reached sbx's environment: $(cat "${D}/env")"
echo "ok 7 - under bash -x and VERBOSE=true the key is in no output line and no sbx word, and sbx never had it in its environment"

# --- 8. a sandbox name that is not a plain name ---
N=0
for V in a/b ../x -x .hidden "$(printf 'a\nb')" ""; do
	fresh_home 8
	RC=$(run setup-secrets.sh AWS_BEARER_TOKEN_BEDROCK="${KEY1}" -- "${V}")
	[ "${RC}" == "2" ] || fail "8: setup-secrets.sh exited ${RC} for the sandbox name '${V}' (expected 2): $(out)"
	untouched 8 "the sandbox name '${V}'"
	N=$((N + 1))
done
fresh_home 8
RC=$(run setup-secrets.sh AWS_BEARER_TOKEN_BEDROCK="${KEY1}" -- one two)
[ "${RC}" == "2" ] || fail "8: setup-secrets.sh exited ${RC} for two sandbox names (expected 2): $(out)"
untouched 8 "two sandbox names"
clean 8
echo "ok 8 - ${N} sandbox names that are not plain names (a path, ../, a leading - or ., a newline, empty) and two names: exit 2, nothing under HOME, sbx never ran"

# --- 9. cleanup-secrets.sh removes exactly what setup-secrets.sh created ---
fresh_home 9
RC=$(run setup-secrets.sh AWS_BEARER_TOKEN_BEDROCK="${KEY1}")
[ "${RC}" == "0" ] && [ -f "${TS}" ] || fail "9: setup-secrets.sh did not write the script (rc ${RC}): $(out)"
# PLANTED: a temporary file a killed run left, and what is not this sandbox's
for F in ".token-${NAME}.sh.Ab12Cd" "token-${NAME}-prebuild.sh" ".token-${NAME}-prebuild.sh.Zz98Yy" token-other.sh bedrock-token.sh; do
	echo "planted" > "${TD}/${F}"
done
RC=$(run cleanup-secrets.sh DRY_RUN=true)
[ "${RC}" == "0" ] && [ -f "${TS}" ] && [ -f "${TD}/.token-${NAME}.sh.Ab12Cd" ] || fail "9: cleanup-secrets.sh with DRY_RUN=true removed something (rc ${RC}): $(out)"
grep -qF "DRY_RUN - would remove: ${TS}" "${D}/out" || fail "9: the DRY_RUN output does not name the script: $(out)"
RC=$(run cleanup-secrets.sh VERBOSE=true)
[ "${RC}" == "0" ] || fail "9: cleanup-secrets.sh exited ${RC} (expected 0): $(out)"
[ -e "${TS}" ] && fail "9: cleanup-secrets.sh left the script ${TS}"
[ -e "${TD}/.token-${NAME}.sh.Ab12Cd" ] && fail "9: cleanup-secrets.sh left the temporary file a killed run left (it holds the key)"
[ -d "${TD}" ] || fail "9: cleanup-secrets.sh removed the directory"
[ "$(entries "${TD}")" == ".token-${NAME}-prebuild.sh.Zz98Yy bedrock-token.sh token-other.sh token-${NAME}-prebuild.sh " ] \
	|| fail "9: cleanup-secrets.sh did not leave the other sandboxes' files and bedrock-token.sh alone: $(entries "${TD}")"
[ -e "${D}/calls" ] && fail "9: cleanup-secrets.sh ran sbx: $(calls | tr '\n' ' ')"
RC=$(run cleanup-secrets.sh)
[ "${RC}" == "0" ] || fail "9: a second cleanup-secrets.sh exited ${RC} (expected 0): $(out)"
RC=$(run cleanup-secrets.sh -- ../x)
[ "${RC}" == "2" ] || fail "9: cleanup-secrets.sh exited ${RC} for the sandbox name ../x (expected 2): $(out)"
clean 9
echo "ok 9 - cleanup-secrets.sh <name> removes the script and a temporary file a killed run left, and nothing else: the directory, the other sandboxes' files and bedrock-token.sh stay; DRY_RUN=true removes nothing; a second run exits 0; a name that is a path exits 2"

echo "Test-sandbox-secrets succeeded"
