#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0

# Unit test of the conversations spoke's --stage (/agent/charters/conversations/loop.sh): the reply the agent asks it to
# stage is masked with the harness's /agent/redact.py before the engine's outbox gets it, so a credential the agent saw
# reaches neither the person approving the draft on the comms write surface nor Slack after the click. Offline: the
# pinned engine under COMMS_ENGINE_DIR (default /opt/comms), its Slack adapter built with a stub bot token, and no Slack
# call (staging with the ask's ts as the baseline reads nothing). Each check FAILS on what it guards:
#   1. syntax (bash -n)
#   2. a reply holding the value of a secret-named setting (STAGE_TEST_PASSWORD, a random value with no token shape,
#      which the engine's own credential-pattern scan lets through - check 4 shows it) is staged with the value replaced
#      by [redacted], the marker and the rest of the text kept; a reply without a secret is staged as written
#   3. a reply that cannot be masked (a copy of the spoke beside a redactor that fails) is refused - exit 4, REFUSED on
#      stdout - and nothing is staged
#   4. PLANTED CONTROL: a copy of the spoke without the mask stages the value verbatim, and check 2 fails on it
# Test-local: TEST_CONVERSATIONS_STAGE_DIR (default /tmp/conversations-stage-smoke); never /wd.

AGENT_DIR=${AGENT_DIR:-/agent}
SPOKE=${AGENT_DIR}/charters/conversations/loop.sh
export COMMS_ENGINE_DIR=${COMMS_ENGINE_DIR:-/opt/comms}
D=${TEST_CONVERSATIONS_STAGE_DIR:-/tmp/conversations-stage-smoke}
fail() { echo "Test-conversations-stage FAILED: $*"; exit 1; }
rm -rf "${D:?}" && mkdir -p "${D}" || fail "cannot create ${D}"

# 1. syntax
bash -n "${SPOKE}" || fail "1: bash -n ${SPOKE}"
echo "ok 1 - syntax"

if [ ! -f "${COMMS_ENGINE_DIR}/scripts/scheduler.py" ] || [ ! -f "${COMMS_ENGINE_DIR}/core/outbox.py" ]; then
	echo "Test-conversations-stage skipped: no communication engine under ${COMMS_ENGINE_DIR} (setup/install-comms.sh installs it)"
	exit 0
fi

# the value of a secret-named setting, random for each run, with no token shape the engine's scan knows
SECRET="v$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')"
[ ${#SECRET} -eq 25 ] || fail "could not make a test value"
export STAGE_TEST_PASSWORD=${SECRET}
export SLACK_BOT_TOKEN=xoxb-stub-not-a-token SLACK_CHANNELS=C0STAGE COMMS_SEND_MARKER='[AGENT]'
unset CONVERSATIONS_SPOKE_REPLY_POLICY COMMS_SETTINGS

# rows <spoke working directory> - "<state>\t<text>" per outbox row, oldest first
rows()
{
	python3 -I - "$1/settings.json" << 'PY'
import os, sqlite3, sys
sys.path.insert(0, os.environ["COMMS_ENGINE_DIR"])
from core.config import load
cfg = load(sys.argv[1])
db = cfg.outbox_path_for(cfg.instances[0].name)
if os.path.exists(db):
    conn = sqlite3.connect(f"file:{db}?mode=ro", uri=True)
    for state, text in conn.execute("SELECT state, text FROM outbox ORDER BY created_at"):
        print(f"{state}\t{text}")
PY
}

# check2 <spoke> <working directory> - stages a reply holding the secret and one without; prints the first property that
# does not hold and returns 1 (check 4 runs it on a copy of the spoke without the mask, which must fail it)
check2()
{
	local S=$1 W=$2 OUT RC WANT
	OUT=$(CONVERSATIONS_SPOKE_WD="${W}" bash "${S}" --stage C0STAGE 1700000001.000100 "the service answers with ${SECRET} today" 2>&1); RC=$?
	{ [ "${RC}" == "0" ] && echo "${OUT}" | grep -q '^STAGED key='; } || { echo "the reply holding the secret was not staged (rc=${RC}): ${OUT//${SECRET}/<the secret>}"; return 1; }
	OUT=$(CONVERSATIONS_SPOKE_WD="${W}" bash "${S}" --stage C0STAGE 1700000002.000100 "the dashboard is at /comms/" 2>&1); RC=$?
	{ [ "${RC}" == "0" ] && echo "${OUT}" | grep -q '^STAGED key='; } || { echo "the reply without a secret was not staged (rc=${RC}): ${OUT}"; return 1; }
	rows "${W}" > "${W}/rows" 2>&1 || { echo "the outbox could not be read: $(cat "${W}/rows")"; return 1; }
	grep -qF "${SECRET}" "${W}/rows" && { echo "the secret's value is in a staged row"; return 1; }
	WANT=$(printf 'STAGED\t%s\n' "[AGENT] the service answers with [redacted] today" "[AGENT] the dashboard is at /comms/")
	[ "$(cat "${W}/rows")" == "${WANT}" ] || { echo "the staged rows are not the masked reply and the plain one: $(tr '\n' '|' < "${W}/rows")"; return 1; }
}

# 2. the agent's reply is masked before it is staged
R=$(check2 "${SPOKE}" "${D}/wd") || fail "2: ${R}"
echo "ok 2 - a reply holding the value of a secret-named setting is staged with it masked ([redacted]); a plain reply is staged as written"

# 3. a reply that cannot be masked is not staged
mkdir -p "${D}/broken/agent/charters/conversations"
cp "${SPOKE}" "${D}/broken/agent/charters/conversations/loop.sh"
printf 'import sys\nsys.exit(1)\n' > "${D}/broken/agent/redact.py"
OUT=$(CONVERSATIONS_SPOKE_WD="${D}/wd-broken" bash "${D}/broken/agent/charters/conversations/loop.sh" --stage C0STAGE 1700000001.000100 "a reply" 2>&1); RC=$?
[ "${RC}" == "4" ] || fail "3: a reply the redactor could not mask exited ${RC}, not 4: ${OUT}"
echo "${OUT}" | grep -q '^REFUSED: the text could not be masked for credentials' || fail "3: no REFUSED line: ${OUT}"
[ -z "$(rows "${D}/wd-broken")" ] || fail "3: a row was staged although the text could not be masked: $(rows "${D}/wd-broken" | tr '\n' '|')"
echo "ok 3 - a reply that cannot be masked is refused (exit 4, REFUSED) and nothing is staged"

# 4. PLANTED CONTROL: without the mask the value is staged as the agent wrote it, and check 2 fails on it
mkdir -p "${D}/nomask/agent/charters/conversations"
# shellcheck disable=SC2016 # the mask's pipe into the redactor is matched literally
sed 's/ | python3 -I "\${REDACT_PY}"//' "${SPOKE}" > "${D}/nomask/agent/charters/conversations/loop.sh"
cmp -s "${SPOKE}" "${D}/nomask/agent/charters/conversations/loop.sh" && fail "4: the planted copy is identical to the spoke (the mask line moved?)"
R=$(check2 "${D}/nomask/agent/charters/conversations/loop.sh" "${D}/wd-nomask") && fail "4: PLANTED CONTROL: check 2 passed on a spoke without the mask"
grep -qF "${SECRET}" "${D}/wd-nomask/rows" || fail "4: PLANTED CONTROL: without the mask the value still did not reach the outbox - the engine refused it, not a valid plant (${R})"
echo "ok 4 - PLANTED CONTROL: a spoke without the mask stages the value verbatim (the engine's own scan lets it through), and check 2 fails on it: ${R}"

rm -rf "${D:?}"
echo "Test-conversations-stage succeeded"
