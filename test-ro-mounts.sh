#!/bin/bash

# Host-side test of what the agent container may write on the host (H-3; .env "Volume map", README.md "Settings"): the
# checkout - whose .env and .env.local every host script sources -, ~/.aws (its config's credential_process runs on the
# host) and ~/.kube (its kubeconfig's exec plugins run on the host) were mounted read-write, so one command in the
# container became code execution as the operator on the host. Run by test.sh like test-exec.sh; needs bash, envsubst
# and the checkout - no Docker. .env is sourced from a copy in ./scratch/test-ro-mounts (gitignored), with a planted HOME
# that has ~/.aws and ~/.kube and, per check, a planted .env.local. Each check FAILS if the property is removed:
#   1. the shipped defaults: in VOL_MAP (the docker target's mounts) every mount of the checkout - at VOLUME_PATH_INTERNAL
#      and at /aws-do-agent - and of ~/.aws and ~/.kube ends with :ro, and /wd (the agent's working state) is the one
#      host directory mounted read-write; run.sh's docker start command carries ${VOL_MAP} as it is
#   2. the opt-ins, each in a planted .env.local: MOUNT_CHECKOUT_RW=true mounts the checkout read-write and leaves the
#      credentials read-only; MOUNT_CREDENTIALS_RW=true the other way round; any other value is the default (read-only)
#   3. the compose target: the template rendered with envsubst over that environment mounts the checkout read-only
#      (VOLUME_PATH_INTERNAL with :ro), and read-write only with MOUNT_CHECKOUT_RW=true
#   4. TEST_VOL_MAP (test.sh's throwaway container) is unchanged: the checkout and the credentials read-only, /wd a tmpfs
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

echo "Test-ro-mounts succeeded"
