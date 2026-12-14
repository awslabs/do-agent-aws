#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0

# Host-side test of what the agent container may write on the host (H-3; .env "Volume map", README.md "Settings"): the
# checkout - whose .env and .env.local every host script sources -, ~/.aws (its config's credential_process runs on the
# host) and ~/.kube (its kubeconfig's exec plugins run on the host) were mounted read-write, so one command in the
# container became code execution as the operator on the host. Run by test.sh like test-exec.sh; needs bash, envsubst,
# python3 and the checkout - no Docker (checks 5 and 6 run ./run.sh with a docker and a docker-compose stub). .env is
# sourced from a copy in ./scratch/test-ro-mounts (gitignored), with a planted HOME that has ~/.aws and ~/.kube and, per
# check, a planted .env.local. Each check FAILS if the property is removed:
#   1. the shipped defaults: in VOL_MAP (the docker target's mounts) every mount of the checkout - at VOLUME_PATH_INTERNAL
#      and at /aws-do-agent - and of ~/.aws and ~/.kube ends with :ro, and /wd (the agent's working state) is the one
#      host directory mounted read-write; run.sh's docker start command carries ${VOL_MAP} as it is
#   2. the opt-ins, each in a planted .env.local: MOUNT_CHECKOUT_RW=true mounts the checkout read-write and leaves the
#      credentials read-only; MOUNT_CREDENTIALS_RW=true the other way round; any other value is the default (read-only)
#   3. the compose target: the template rendered with envsubst over that environment mounts the checkout read-only
#      (VOLUME_PATH_INTERNAL with :ro), and read-write only with MOUNT_CHECKOUT_RW=true
#   4. TEST_VOL_MAP (test.sh's throwaway container) is unchanged: the checkout and the credentials read-only, /wd a tmpfs
#   5. the opt-ins are announced: ./run.sh in a copy of it and the files it reads (a planted .env.local with its own
#      container name and the boards and the build substrate off, so no sidecar starts; the docker and docker-compose
#      stubs answer as a sound host and record the start command; nothing of the caller's environment) prints no WARNING
#      about either opt-in with the defaults; MOUNT_CHECKOUT_RW=true is one WARNING on stderr, naming the setting and what
#      the container can then make the host run, on the docker target and on compose and swarm (the compose file mounts
#      the checkout there); MOUNT_CREDENTIALS_RW=true is its own WARNING on the docker target and none on compose (the
#      compose file mounts no host credentials); each start goes on as the default one does (exit 0, the start command run)
#   6. so is a start without no-new-privileges, the same way: AGENT_SECURITY_OPTS="" (the setting for the snap package of
#      Docker) and a value that replaces the option are each one WARNING on stderr naming the setting, the reason it
#      exists and the fix that keeps the protection, and the start goes on without the option; the default warns nothing
#      and starts with --security-opt no-new-privileges; compose with AGENT_SECURITY_OPTS="" warns nothing, its file
#      keeping no-new-privileges:true
# What it does not prove: Docker refusing a write through a :ro mount (that is Docker's), or what an in-container tool
# does when a read-only ~/.aws or ~/.kube refuses its cache write (README.md "Settings" lists the consequences).

BASE_DIR="$(cd "$(dirname "$0")" && pwd)"
D=${BASE_DIR}/scratch/test-ro-mounts
rm -rf "${D:?}"
mkdir -p "${D}/home/.aws" "${D}/home/.kube"
command -v envsubst > /dev/null 2>&1 || { echo "Test-ro-mounts FAILED: envsubst is not on PATH (the compose target renders its file with it)"; exit 1; }

fail()
{
	echo "Test-ro-mounts FAILED: $1"
	exit 1
}

# maps <name> [.env.local line]: a copy of .env and .fun in its own directory, the line planted as its .env.local, and
# what sourcing it there gives: VOL_MAP, TEST_VOL_MAP, VOLUME_PATH_INTERNAL, the copy's directory and the rendered
# compose file, one a line
maps()
{
	local C=${D}/$1
	mkdir -p "${C}"
	cp "${BASE_DIR}/.env" "${BASE_DIR}/.fun" "${C}/" || fail "could not copy .env and .fun"
	[ -n "$2" ] && echo "$2" > "${C}/.env.local"
	( cd "${C}" && env -i PATH="${PATH}" HOME="${D}/home" bash -c 'source ./.env > /dev/null 2>&1
		printf "%s\n" "${VOL_MAP}" "${TEST_VOL_MAP}" "${VOLUME_PATH_INTERNAL}" "$(pwd)"
		envsubst < "$1" | grep -E "^ +- [^ ]+:${VOLUME_PATH_INTERNAL}(:ro)?$"' _ "${BASE_DIR}/to/compose/template/docker-compose.yaml" )
}

# mounts <VOL_MAP>: each -v spec, "<source> <target> <mode>" a line (mode rw or ro)
mounts()
{
	python3 -I - "$1" << 'PY'
import shlex, sys
w = shlex.split(sys.argv[1])
for i, x in enumerate(w):
    if x == "-v" and i + 1 < len(w):
        p = w[i + 1].split(":")
        print(p[0], p[1], "ro" if len(p) > 2 and "ro" in p[2].split(",") else "rw")
PY
}

# check <label> <VOL_MAP> <checkout dir> <internal path> <expected checkout mode> <expected credentials mode>
check()
{
	local L=$1 VM=$2 CO=$3 IN=$4 WANT_CO=$5 WANT_CR=$6
	local M N_CO=0 N_CR=0 SRC TGT MODE
	M=$(mounts "${VM}")
	[ -n "${M}" ] || fail "${L}: VOL_MAP has no -v mounts: ${VM}"
	while read -r SRC TGT MODE; do
		case "${TGT}" in
			"${IN}"|/aws-do-agent)
				[ "${SRC}" == "${CO}" ] || fail "${L}: ${TGT} is not the checkout (${SRC})"
				[ "${MODE}" == "${WANT_CO}" ] || fail "${L}: the checkout is mounted at ${TGT} ${MODE}, expected ${WANT_CO}: ${VM}"
				N_CO=$((N_CO + 1)) ;;
			/home/agent/.aws|/home/agent/.kube)
				[ "${MODE}" == "${WANT_CR}" ] || fail "${L}: ${SRC} is mounted at ${TGT} ${MODE}, expected ${WANT_CR}: ${VM}"
				N_CR=$((N_CR + 1)) ;;
			/wd)
				[ "${SRC}" == "${CO}/wd" ] && [ "${MODE}" == "rw" ] || fail "${L}: /wd is not the checkout's wd/ read-write: ${SRC} ${MODE}" ;;
			*)
				[ "${MODE}" == "ro" ] || fail "${L}: an unexpected host directory is mounted read-write: ${SRC} at ${TGT}" ;;
		esac
	done <<< "${M}"
	[ "${N_CO}" -ge 1 ] || fail "${L}: VOL_MAP does not mount the checkout at all: ${VM}"
	[ "${N_CR}" == "2" ] || fail "${L}: VOL_MAP does not mount the planted ~/.aws and ~/.kube (found ${N_CR}): ${VM}"
}

# --- 1. the defaults ---
OUT=$(maps default "")
VM=$(sed -n 1p <<< "${OUT}"); TM=$(sed -n 2p <<< "${OUT}"); IN=$(sed -n 3p <<< "${OUT}"); CO=$(sed -n 4p <<< "${OUT}"); CF=$(sed -n 5p <<< "${OUT}")
[ -n "${IN}" ] || fail "1: sourcing .env gave no VOLUME_PATH_INTERNAL"
check 1 "${VM}" "${CO}" "${IN}" ro ro
grep -qE '^[[:space:]]*CMD="docker container run .* \$\{VOL_MAP\} ' "${BASE_DIR}/run.sh" || fail "1: run.sh's docker start command does not carry \${VOL_MAP}"
echo "ok 1 - the shipped defaults: the checkout (${IN} and /aws-do-agent), ~/.aws and ~/.kube mounted :ro; /wd the one read-write host directory; run.sh starts the container with VOL_MAP"

# --- 2. the opt-ins ---
OUT=$(maps checkout-rw 'export MOUNT_CHECKOUT_RW=true')
check "2 (MOUNT_CHECKOUT_RW=true)" "$(sed -n 1p <<< "${OUT}")" "$(sed -n 4p <<< "${OUT}")" "${IN}" rw ro
CF_RW=$(sed -n 5p <<< "${OUT}")
OUT=$(maps credentials-rw 'export MOUNT_CREDENTIALS_RW=true')
check "2 (MOUNT_CREDENTIALS_RW=true)" "$(sed -n 1p <<< "${OUT}")" "$(sed -n 4p <<< "${OUT}")" "${IN}" ro rw
OUT=$(maps checkout-yes 'export MOUNT_CHECKOUT_RW=yes')
check "2 (MOUNT_CHECKOUT_RW=yes)" "$(sed -n 1p <<< "${OUT}")" "$(sed -n 4p <<< "${OUT}")" "${IN}" ro ro
echo "ok 2 - MOUNT_CHECKOUT_RW=true and MOUNT_CREDENTIALS_RW=true each open their own mounts read-write and nothing else; another value keeps the default"

# --- 3. the compose target ---
[ -n "${CF}" ] || fail "3: the rendered compose file mounts nothing at ${IN}"
case "${CF}" in *":${IN}:ro") ;; *) fail "3: the compose file mounts the checkout read-write: [${CF}]" ;; esac
case "${CF_RW}" in *":${IN}") ;; *) fail "3: with MOUNT_CHECKOUT_RW=true the compose file does not mount the checkout read-write: [${CF_RW}]" ;; esac
echo "ok 3 - the compose file mounts the checkout read-only (${CF# *- }), read-write only with MOUNT_CHECKOUT_RW=true"

# --- 4. the test container's mounts, as before ---
case " ${TM} " in *":${IN}:ro --tmpfs /wd:rw,size=256m "*) ;; *) fail "4: TEST_VOL_MAP no longer mounts the checkout read-only with a throwaway /wd: ${TM}" ;; esac
case " ${TM} " in *"/.aws:/home/agent/.aws:ro "*) ;; *) fail "4: TEST_VOL_MAP does not mount ~/.aws read-only: ${TM}" ;; esac
case " ${TM} " in *"/.kube:/home/agent/.kube:ro "*) ;; *) fail "4: TEST_VOL_MAP does not mount ~/.kube read-only: ${TM}" ;; esac
echo "ok 4 - TEST_VOL_MAP unchanged: the checkout and the credentials read-only, /wd a tmpfs"

# --- run.sh in a copy, for checks 5 and 6 ---
R=${D}/run
mkdir -p "${R}/to/compose/template" "${D}/bin"
cp "${BASE_DIR}/run.sh" "${BASE_DIR}/.env" "${BASE_DIR}/.fun" "${BASE_DIR}/env-local.sh" "${BASE_DIR}/preflight.sh" "${R}/" \
	&& cp "${BASE_DIR}/to/compose/template/docker-compose.yaml" "${R}/to/compose/template/" || fail "could not copy run.sh and the files it reads"
cat > "${D}/bin/docker" << 'EOF'
#!/bin/bash
# test-ro-mounts.sh's docker: a sound host for run.sh's preflight (no network in use); `container run` and `stack deploy`
# write their words to ${STUB_ARGV}, one a line, and the agent container runs after its start; any other call answers 0
case "$1 $2" in
	"info "*) [ "$2" == "--format" ] && echo /var/lib/docker; exit 0 ;;
	"container run"|"stack deploy") shift 2; printf '%s\n' "$@" > "${STUB_ARGV}"; echo 0123456789abcdef; exit 0 ;;
	"container inspect") echo "running 0"; exit 0 ;;
esac
exit 0
EOF
cat > "${D}/bin/docker-compose" << 'EOF'
#!/bin/bash
# test-ro-mounts.sh's docker-compose: writes its words to ${STUB_ARGV}, one a line
printf '%s\n' "$@" > "${STUB_ARGV}"
exit 0
EOF
chmod +x "${D}/bin/docker" "${D}/bin/docker-compose"

# start <name> [.env.local line]...: ./run.sh in the copy, with the planted HOME, the stubs first on PATH and nothing
# else of the caller's environment; its .env.local: the test's container name, the boards and the build substrate off
# (no sidecar starts), then the lines given. run.sh's stdout in ${D}/<name>.out, its stderr in ${D}/<name>.err, the
# start command's words in ${D}/<name>.argv; prints run.sh's exit status
start()
{
	local N=$1
	shift
	{ echo "export CONTAINER=test-ro-mounts-agent"; echo "export UI_PLANE=false"; echo "export UI_VIBE_KANBAN=false"; echo "export SPOKE_DOCKER=false"; printf '%s\n' "$@"; } > "${R}/.env.local"
	rm -f "${D:?}/${N}.argv"
	( cd "${R}" && env -i PATH="${D}/bin:${PATH}" HOME="${D}/home" ENV_LOCAL_SETUP=false STUB_ARGV="${D}/${N}.argv" ./run.sh ) > "${D}/${N}.out" 2> "${D}/${N}.err"
	echo $?
}
# went_on <check> <name> <exit status>: the start went on as the default one does - exit 0 and its start command run
went_on()
{
	[ "$3" == "0" ] || fail "$1: the start ${2} exited $3, the default start exits 0: $(tail -3 "${D}/$2.err" | cut -c1-300)"
	[ -s "${D}/$2.argv" ] || fail "$1: the start ${2} did not run its start command: $(tail -3 "${D}/$2.out" | cut -c1-300)"
}
# warned <check> <name> <WARNING line>: run.sh's stderr has the line once, its stdout has none of it
warned()
{
	grep -qxF -- "$3" "${D}/$2.err" || fail "$1: the start ${2} has no WARNING [${3%% - *}] on stderr: $(grep -h WARNING "${D}/$2.err" "${D}/$2.out" | cut -c1-300)"
	[ "$(grep -cF -- "${3%% - *}" "${D}/$2.err")" == "1" ] || fail "$1: the start ${2} prints [${3%% - *}] more than once"
	grep -qF -- "${3%% - *}" "${D}/$2.out" && fail "$1: the start ${2} prints [${3%% - *}] on stdout, not stderr"
	return 0
}
# quiet <check> <name> <text>...: neither stdout nor stderr of the start names any of the texts
quiet()
{
	local C=$1 N=$2 T
	shift 2
	for T in "$@"; do
		grep -qF -- "${T}" "${D}/${N}.out" "${D}/${N}.err" && fail "${C}: the start ${N} warns about ${T}: $(grep -hF -- "${T}" "${D}/${N}.out" "${D}/${N}.err" | cut -c1-300)"
	done
	return 0
}
W_CHECKOUT="WARNING: MOUNT_CHECKOUT_RW=true - the checkout is mounted read-write in the agent container: a command in it can change this checkout's .env.local, .env and scripts, which the next ./run.sh, ./stop.sh or other host script runs as you on this host. Keep it false unless nothing untrusted can reach the agent (SECURITY.md \"Security model\")"
W_CREDENTIALS="WARNING: MOUNT_CREDENTIALS_RW=true - ~/.aws and ~/.kube (each one this host has) are mounted read-write in the agent container: a command in it can add a credential_process to ~/.aws/config or an exec plugin to a kubeconfig, which this host's aws and kubectl then run as you. Keep it false and run aws sso login and kubeconfig changes on the host (SECURITY.md \"Security model\")"
# w_nnp <AGENT_SECURITY_OPTS value>: the WARNING for a start without no-new-privileges
w_nnp() { echo "WARNING: AGENT_SECURITY_OPTS=\"$1\" lacks --security-opt no-new-privileges - the agent container starts without it, so a process in it can gain privileges through a setuid or setgid binary. The setting is there for the snap package of Docker, whose AppArmor profile makes the kernel refuse the container's first exec with the option; the fix that keeps the protection is the docker-ce engine in place of the snap, and then no AGENT_SECURITY_OPTS in .env.local (.env AGENT_SECURITY_OPTS, SECURITY.md \"Security model\")"; }
# the default starts, on the docker target and on compose
RC=$(start default)
went_on "5" default "${RC}"
RC=$(start default-compose 'export TO=compose')
went_on "5" default-compose "${RC}"

# --- 5. a WARNING for each mount opt-in ---
quiet 5 default MOUNT_CHECKOUT_RW MOUNT_CREDENTIALS_RW
quiet 5 default-compose MOUNT_CHECKOUT_RW MOUNT_CREDENTIALS_RW
RC=$(start checkout 'export MOUNT_CHECKOUT_RW=true')
went_on 5 checkout "${RC}"; warned 5 checkout "${W_CHECKOUT}"; quiet 5 checkout MOUNT_CREDENTIALS_RW
RC=$(start credentials 'export MOUNT_CREDENTIALS_RW=true')
went_on 5 credentials "${RC}"; warned 5 credentials "${W_CREDENTIALS}"; quiet 5 credentials MOUNT_CHECKOUT_RW
RC=$(start checkout-compose 'export TO=compose' 'export MOUNT_CHECKOUT_RW=true')
went_on 5 checkout-compose "${RC}"; warned 5 checkout-compose "${W_CHECKOUT}"
RC=$(start checkout-swarm 'export TO=swarm' 'export UI_BIND_PUBLIC_OK=true' 'export MOUNT_CHECKOUT_RW=true')
went_on 5 checkout-swarm "${RC}"; warned 5 checkout-swarm "${W_CHECKOUT}"
RC=$(start credentials-compose 'export TO=compose' 'export MOUNT_CREDENTIALS_RW=true')
went_on 5 credentials-compose "${RC}"; quiet 5 credentials-compose MOUNT_CREDENTIALS_RW
echo "ok 5 - run.sh announces the mount opt-ins: no WARNING with the defaults; MOUNT_CHECKOUT_RW=true one WARNING on stderr on the docker, compose and swarm targets, MOUNT_CREDENTIALS_RW=true one on the docker target and none on compose; each start goes on (exit 0)"

# --- 6. a WARNING for a docker start without no-new-privileges ---
quiet 6 default "WARNING: AGENT_SECURITY_OPTS"
grep -qxF -- "no-new-privileges" "${D}/default.argv" && grep -B1 -xF -- "no-new-privileges" "${D}/default.argv" | grep -qxF -- "--security-opt" \
	|| fail "6: the default start does not carry --security-opt no-new-privileges: $(tr '\n' ' ' < "${D}/default.argv" | cut -c1-300)"
RC=$(start nnp-empty 'export AGENT_SECURITY_OPTS=""')
went_on 6 nnp-empty "${RC}"; warned 6 nnp-empty "$(w_nnp "")"
grep -qF -- "no-new-privileges" "${D}/nnp-empty.argv" && fail "6: with AGENT_SECURITY_OPTS=\"\" the start still carries no-new-privileges"
RC=$(start nnp-replaced "export AGENT_SECURITY_OPTS='--security-opt seccomp=unconfined'")
went_on 6 nnp-replaced "${RC}"; warned 6 nnp-replaced "$(w_nnp "--security-opt seccomp=unconfined")"
RC=$(start nnp-compose 'export TO=compose' 'export AGENT_SECURITY_OPTS=""')
went_on 6 nnp-compose "${RC}"; quiet 6 nnp-compose "WARNING: AGENT_SECURITY_OPTS"
grep -qxE -- " +- no-new-privileges:true" "${R}/to/compose/app/docker-compose.yaml" \
	|| fail "6: with AGENT_SECURITY_OPTS=\"\" the rendered compose file no longer keeps no-new-privileges:true"
echo "ok 6 - run.sh announces a docker start without no-new-privileges: AGENT_SECURITY_OPTS=\"\" and a replaced value each one WARNING on stderr, and the start goes on without the option; the default warns nothing and carries the option; compose warns nothing and keeps no-new-privileges:true"

echo "Test-ro-mounts succeeded"
