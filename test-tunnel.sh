#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0

# Host-side test of the SSM tunnel scripts (docs/manual/install.md "Reaching the UIs with an SSM tunnel"), on macOS or
# Linux, with no AWS call and no network. tunnel-start.sh, tunnel-status.sh and tunnel-stop.sh are copied with .env and
# .fun into two checkouts under ./scratch/test-tunnel (gitignored), each with a planted .env.local (the example instance
# i-0123456789abcdef0, us-east-1 and a free port), and run with HOME and XDG_STATE_HOME in that folder and stubs first on
# PATH: aws records every word it gets and, for ssm start-session, runs the session-manager-plugin stub as the AWS CLI
# runs the plugin; that stub listens on 127.0.0.1:<the local port> (python3's http.server, loopback only) as the plugin
# does. A guard keeps the scripts under test from signalling anything but the test's own processes: BASH_ENV gives every
# bash the test starts a kill that refuses, and logs, a signal to a pid that is not a positive number (kill -9 -1 is every
# process of yours) or to a live process that is not the test's, and pkill is a stub that passes only -P <one of the
# test's processes> to the real one. The test stops before it runs a script when the guard is not in force.
# Each check FAILS if the property is removed:
#   1. the state is not under wd/ (the agent container's /wd): tunnel-start.sh opens the stub tunnel and keeps its pid and
#      log as plain files in ${XDG_STATE_HOME}/do-agent-aws/tunnel/, made owner-only (0700, also when it was there with
#      0755), the pid that of the running aws ssm start-session; nothing named ssm-tunnel* in the checkout, no wd/tunnel;
#      tunnel-status.sh says running, the port listens and the home page answers, exit 0; a second tunnel-start.sh says it
#      is already running and starts nothing; an empty or relative XDG_STATE_HOME means ~/.local/state; neither HOME nor
#      XDG_STATE_HOME an absolute path is refused before any aws call
#   2. tunnel-stop.sh stops the stub tunnel and nothing else: with a second checkout's tunnel and a harmless sleep running,
#      the first checkout's aws process and its plugin end (the port closes) and its pid file goes; the other tunnel and
#      the sleep keep running, and the only signals sent are to that aws process and its children
#   3. a planted pid that is not a process id (PLANTED: -1 - to kill, every process of yours - and 0, the process group),
#      in wd/tunnel/ssm-tunnel.pid, the file the agent container can write, and in the state folder's pid file: never
#      signalled (the guard logs no signal) and never taken for the tunnel - tunnel-stop.sh closes nothing,
#      tunnel-status.sh says not running (exit 1), tunnel-start.sh opens a new tunnel
#   4. a planted pid of a live process that is not the tunnel (PLANTED: a harmless sleep's pid, in the same two files):
#      never signalled (the sleep survives) and never taken for the tunnel, with the real ps and with a ps that prints
#      nothing for -o, as Git Bash's ps does; with that ps, where /proc shows the command line (Linux) the real tunnel is
#      still found and closed, and where nothing does (macOS) it is not taken for the tunnel and not signalled
#   5. a pid or log file that is a symbolic link is never written or read through (PLANTED: links to files of yours): in
#      wd/tunnel/ the links' targets are untouched by tunnel-start.sh, tunnel-status.sh and tunnel-stop.sh; in the state
#      folder a linked pid file, log file or folder is refused (exit 1) by all three - but a linked log by tunnel-stop.sh,
#      which does not use the log - before any aws call and without a signal, the target unchanged and not printed
#   6. -h and --help print the usage, exit 0; any other argument is refused by name with the usage, exit 2; no aws call
#   7. tunnel-install.sh installs the pinned release only, and only a file with the pinned SHA-256: run alone with stubs
#      for uname (each route: macOS x86_64 and arm64, Linux x86_64 and aarch64 with dpkg and with rpm, Windows), curl (it
#      writes a PLANTED artifact that is not the plugin), sudo, dpkg, rpm, dnf, unzip, cygpath, powershell.exe and brew,
#      and the system's tools it needs, nothing else on PATH: each route fetches its file of PLUGIN_VERSION (never
#      plugin/latest), refuses it by its SHA-256 (exit 1), runs no install step and leaves nothing in TMPDIR; with
#      sha256sum, shasum or openssl alone the check works, with none of them it refuses; Homebrew, when there, installs the
#      cask and nothing is downloaded, and when brew fails the bundle is checked the same way. CONTROL: a copy whose pins
#      are the planted artifact's sum reaches each route's install step, so the harness sees an install when one happens
# Usage: bash test-tunnel.sh [--scripts <dir>] [<check>...] - --scripts tests the tunnel-*.sh in <dir> instead of this
# checkout's (.env and .fun stay this checkout's): the planted control, with the scripts of an earlier commit
# (git show <commit>:tunnel-stop.sh > <dir>/tunnel-stop.sh, and so on); <check> is a check's number, all when none is given.

BASE_DIR="$(cd "$(dirname "$0")" && pwd)"
SCRIPTS=${BASE_DIR}
CHECKS=""

usage()
{
	echo "Usage: $0 [--scripts <dir>] [<check>...] - the tunnel scripts' host test, checks 1-7 (all when none is given); --scripts <dir> tests the tunnel-*.sh in <dir>"
}
while [ $# -gt 0 ]; do
	case "$1" in
		-h|--help) usage; exit 0 ;;
		--scripts) [ -d "$2" ] || { echo "test-tunnel.sh: --scripts needs a folder"; usage; exit 2; }; SCRIPTS=$(cd "$2" && pwd); shift 2 ;;
		[1-7]) CHECKS="${CHECKS} $1"; shift ;;
		*) echo "test-tunnel.sh: unknown argument '$1'"; usage; exit 2 ;;
	esac
done
[ -n "${CHECKS}" ] || CHECKS=" 1 2 3 4 5 6 7"
want() { case "${CHECKS} " in *" $1 "*) return 0 ;; esac; return 1; }

D=${BASE_DIR}/scratch/test-tunnel
NAP=7207

fail()
{
	echo "Test-tunnel FAILED: $1"
	exit 1
}

REAL_PS=$(type -P ps)
REAL_PKILL=$(type -P pkill)
REAL_PYTHON3=$(type -P python3)
[ -n "${REAL_PS}" ] && "${REAL_PS}" -ww -p $$ -o command= > /dev/null 2>&1 || fail "this test needs a ps with -o (macOS or Linux)"
[ -n "${REAL_PYTHON3}" ] || fail "this test needs python3 (the stub plugin listens with its http.server)"
for S in tunnel-start.sh tunnel-status.sh tunnel-stop.sh; do
	[ "$(head -1 "${SCRIPTS}/${S}" 2>/dev/null)" == "#!/bin/bash" ] || fail "${SCRIPTS}/${S} is missing or not a #!/bin/bash script (the guard is bash's BASH_ENV)"
done

# cmd_of <pid> - the pid's command line, from the real ps (empty when it does not run)
cmd_of()
{
	local C
	C=$("${REAL_PS}" -ww -p "$1" -o command= 2>/dev/null)
	C=${C#"${C%%[![:space:]]*}"}
	echo "${C%"${C##*[![:space:]]}"}"
}
# ours - the pids of the test's processes still running: the aws and plugin stubs and their listeners
ours()
{
	# (the names reach awk through its environment, so that awk's own command line does not hold them)
	"${REAL_PS}" -A -o pid= -o command= 2>/dev/null | OURS_AWS="${D}/bin/aws " OURS_PLUGIN="${D}/bin/session-manager-plugin " \
		OURS_WWW="--directory ${D}/www " awk 'index($0, ENVIRON["OURS_AWS"]) || index($0, ENVIRON["OURS_PLUGIN"]) || index($0, ENVIRON["OURS_WWW"]) { print $1 }'
}
# napping <pid> - the pid is one of the test's harmless sleeps, still running
napping() { kill -0 "$1" 2>/dev/null && [ "$(cmd_of "$1")" == "sleep ${NAP}" ]; }
cleanup()
{
	local P
	for P in $(ours); do kill "${P}" 2>/dev/null; done
	if [ -f "${D}/bystanders" ]; then
		while read -r P; do napping "${P}" && kill "${P}" 2>/dev/null; done < "${D}/bystanders"
	fi
}
# what an earlier run left running goes first
cleanup
trap cleanup EXIT
rm -rf "${D:?}"
mkdir -p "${D}/bin" "${D}/bin-nops" "${D}/www" "${D}/home" "${D}/state" || fail "could not create ${D}"
echo "test-tunnel stub home page" > "${D}/www/index.html"
: > "${D}/bystanders"

cat > "${D}/guard.sh" << 'GUARD'
# test-tunnel.sh's guard, read by every bash the test starts (BASH_ENV): a kill with a real signal reaches only the test's
# own processes - the aws and plugin stubs in ${GUARD_DIR}/bin, their listeners on ${GUARD_DIR}/www and the test's
# harmless sleeps (listed in ${GUARD_DIR}/bystanders, still sleep ${GUARD_NAP}) - or a pid with nothing left to harm
# (gone, a zombie, or not yours to signal: the real kill fails on it as well). A target that is not a positive number
# (-1 is every process of yours, 0 and -<n> are process groups), or a live process that is not the test's, is refused.
# Every kill with a real signal is a line of ${GUARD_LOG}, "sent: kill ..." or "refused: kill ..."; kill -0 (is it
# alive) and kill -l pass.
guard_ours()
{
	local C
	C=$("${GUARD_PS}" -ww -p "$1" -o command= 2>/dev/null)
	C=${C#"${C%%[![:space:]]*}"}
	C=${C%"${C##*[![:space:]]}"}
	case "${C}" in
		*"${GUARD_DIR}/bin/aws "*|*"${GUARD_DIR}/bin/session-manager-plugin "*|*"--directory ${GUARD_DIR}/www "*) return 0 ;;
		"sleep ${GUARD_NAP}") grep -qxF -- "$1" "${GUARD_DIR}/bystanders" 2>/dev/null && return 0 ;;
	esac
	return 1
}
# guard_spare <pid> - the pid may be signalled: a positive number, and one of the test's processes or nothing to harm (in
# that order, so that a process that ends meanwhile is not taken for a stranger)
guard_spare()
{
	[[ "$1" =~ ^[1-9][0-9]*$ ]] || return 1
	guard_ours "$1" && return 0
	case "$("${GUARD_PS}" -p "$1" -o stat= 2>/dev/null)" in *Z*) return 0 ;; esac
	! builtin kill -0 "$1" 2>/dev/null
}
# guard_what <pid> - what the pid is, for the log
guard_what()
{
	[[ "$1" =~ ^[1-9][0-9]*$ ]] || return 0
	echo " (pid $1: $("${GUARD_PS}" -ww -p "$1" -o stat= -o command= 2>/dev/null | tr -s ' ' | cut -c1-120))"
}
kill()
{
	local ARGS=("$@") SIG=TERM P
	case "$1" in
		-l|-L) builtin kill "$@"; return ;;
		-s|-n) SIG=$2; shift 2 ;;
		--) ;;
		-*) SIG=${1#-}; shift ;;
	esac
	[ "$1" == "--" ] && shift
	if [ "${SIG}" == "0" ]; then
		builtin kill "${ARGS[@]}"
		return
	fi
	if [ $# -eq 0 ]; then
		echo "refused: kill ${ARGS[*]}" >> "${GUARD_LOG}"
		return 2
	fi
	for P in "$@"; do
		if ! guard_spare "${P}"; then
			echo "refused: kill ${ARGS[*]}$(guard_what "${P}")" >> "${GUARD_LOG}"
			return 1
		fi
	done
	echo "sent: kill ${ARGS[*]}" >> "${GUARD_LOG}"
	builtin kill "${ARGS[@]}"
}
GUARD
cat > "${D}/bin/pkill" << 'STUB'
#!/bin/bash
# test-tunnel.sh's pkill: only pkill -P <a pid the guard spares> reaches the real pkill (${GUARD_PKILL}); anything else is
# refused; both are logged in ${GUARD_LOG} (guard_spare is the guard's, from BASH_ENV)
if [ $# -eq 2 ] && [ "$1" == "-P" ] && [ -n "${GUARD_PKILL}" ] && guard_spare "$2"; then
	echo "sent: pkill $*" >> "${GUARD_LOG}"
	exec "${GUARD_PKILL}" -P "$2"
fi
echo "refused: pkill $*$(guard_what "$2")" >> "${GUARD_LOG}"
exit 1
STUB
cat > "${D}/bin/kill" << 'STUB'
#!/bin/bash
# test-tunnel.sh's kill for a kill run as a command (env kill, xargs kill): the guard's kill (BASH_ENV) decides
kill "$@"
STUB
cat > "${D}/bin/aws" << 'STUB'
#!/bin/bash
# test-tunnel.sh's aws: every call is a line of ${STUB_CALLS}, "aws" and each word followed by "|"; ssm start-session runs
# session-manager-plugin as the AWS CLI does (the session, the region, StartSession, the profile, the request - target,
# document and parameters - and the endpoint) and waits for it; anything else answers 0
printf '%s|' aws "$@" >> "${STUB_CALLS}"; echo >> "${STUB_CALLS}"
[ "$1 $2" == "ssm start-session" ] || exit 0
shift 2
TARGET=""
DOCUMENT=""
PARAMETERS="{}"
REGION=us-east-1
while [ $# -gt 0 ]; do
	case "$1" in
		--target) TARGET=$2; shift 2 ;;
		--document-name) DOCUMENT=$2; shift 2 ;;
		--parameters) PARAMETERS=$2; shift 2 ;;
		--region) REGION=$2; shift 2 ;;
		*) shift ;;
	esac
done
echo "Starting session with SessionId: test-tunnel-session"
session-manager-plugin '{"SessionId": "test-tunnel-session"}' "${REGION}" StartSession "" \
	"{\"Target\": \"${TARGET}\", \"DocumentName\": \"${DOCUMENT}\", \"Parameters\": ${PARAMETERS}}" "ssm.${REGION}.example"
STUB
cat > "${D}/bin/session-manager-plugin" << 'STUB'
#!/bin/bash
# test-tunnel.sh's session-manager-plugin, run as the aws stub runs it: for AWS-StartPortForwardingSession it listens where
# the real plugin does, 127.0.0.1:<localPortNumber>, with python3's http.server (loopback only) serving ${STUB_WWW}
case "$5" in
	*'"DocumentName": "AWS-StartPortForwardingSession"'*) ;;
	*) echo "session-manager-plugin stub: not a port-forwarding session: $5" >&2; exit 1 ;;
esac
LOCAL=$(printf '%s' "$5" | sed -n 's/.*"localPortNumber": *\[ *"\([0-9][0-9]*\)".*/\1/p')
[ -n "${LOCAL}" ] || { echo "session-manager-plugin stub: no localPortNumber in $5" >&2; exit 1; }
echo "Port ${LOCAL} opened for sessionId test-tunnel-session."
echo "Waiting for connections..."
exec "${STUB_PYTHON3}" -I -m http.server --bind 127.0.0.1 --directory "${STUB_WWW}" "${LOCAL}"
STUB
cat > "${D}/bin-nops/ps" << 'STUB'
#!/bin/bash
# test-tunnel.sh's ps for the runs where ps cannot say what a pid is (Git Bash's ps has no -o): with -o it prints nothing
# and fails; anything else is the real ps
for A in "$@"; do
	case "${A}" in -o*) echo "ps: unknown option -- o" >&2; exit 1 ;; esac
done
exec "${GUARD_PS}" "$@"
STUB
chmod +x "${D}/bin/pkill" "${D}/bin/kill" "${D}/bin/aws" "${D}/bin/session-manager-plugin" "${D}/bin-nops/ps"

port_open() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
# free_port - a port nothing listens on, 20000-49999
free_port()
{
	local P _
	for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
		P=$((20000 + RANDOM % 30000))
		port_open "${P}" || { echo "${P}"; return 0; }
	done
	return 1
}
# checkout <dir> <port> - the tunnel scripts under test, this checkout's .env and .fun, a planted .env.local
checkout()
{
	mkdir -p "$1" && cp "${SCRIPTS}/tunnel-start.sh" "${SCRIPTS}/tunnel-status.sh" "${SCRIPTS}/tunnel-stop.sh" "${BASE_DIR}/.env" "${BASE_DIR}/.fun" "$1/" \
		|| fail "could not copy the tunnel scripts, .env and .fun into $1"
	printf 'export SSM_INSTANCE_ID=i-0123456789abcdef0\nexport SSM_REGION=us-east-1\nexport PORT_EXTERNAL_HOME=%s\n' "$2" > "$1/.env.local"
}
A=${D}/checkout-a
B=${D}/checkout-b
PORT_A=$(free_port) || fail "no free port"
PORT_B=$(free_port) || fail "no free port"
while [ "${PORT_B}" == "${PORT_A}" ]; do PORT_B=$(free_port) || fail "no free port"; done
checkout "${A}" "${PORT_A}"
checkout "${B}" "${PORT_B}"

# tun <checkout> <script> [NAME=value...] [-- <arguments>] - ./<script> in that checkout with the stubs first on PATH, HOME
# and XDG_STATE_HOME in the test folder, the guard, and the variables given (after the test's, so they win); its output
# in ${D}/out; prints its exit status
tun()
{
	local DIR=$1 SCRIPT=$2 VARS=()
	shift 2
	while [ $# -gt 0 ] && [ "$1" != "--" ]; do VARS+=("$1"); shift; done
	[ "$1" == "--" ] && shift
	( cd "${DIR}" && env PATH="${D}/bin:${PATH}" HOME="${D}/home" XDG_STATE_HOME="${D}/state" ENV_LOCAL_FILE= \
		BASH_ENV="${D}/guard.sh" GUARD_DIR="${D}" GUARD_PS="${REAL_PS}" GUARD_PKILL="${REAL_PKILL}" GUARD_NAP="${NAP}" \
		GUARD_LOG="${D}/guard.log" STUB_CALLS="${D}/calls" STUB_WWW="${D}/www" STUB_PYTHON3="${REAL_PYTHON3}" \
		no_proxy='*' NO_PROXY='*' "${VARS[@]}" "./${SCRIPT}" "$@" ) > "${D}/out" 2>&1 < /dev/null
	echo $?
}
out() { tail -4 "${D}/out" | cut -c1-300 | tr '\n' ' '; }
# reset - no aws call and no signal recorded yet
reset() { : > "${D}/calls"; : > "${D}/guard.log"; }
starts() { grep -c '^aws|ssm|start-session|' "${D}/calls"; }
# quiet <who> - fail when the guard logged a signal (sent, or refused: the script tried)
quiet()
{
	[ -s "${D}/guard.log" ] || return 0
	fail "$1 signalled a process (the test's guard logged: $(tr '\n' ';' < "${D}/guard.log"))$(grep -q -- ' -1$' "${D}/guard.log" && echo " - kill -9 -1 is every process of yours")"
}
key_of() { (cd "$1" && pwd -P | cksum | cut -d ' ' -f 1); }
STATE=${D}/state/do-agent-aws/tunnel
mode_of() { ls -ld "$1" | cut -c1-10; }
# is_stub_tunnel <pid> - the pid is the aws stub's ssm start-session of a port-forwarding session
is_stub_tunnel()
{
	case "$(cmd_of "$1")" in
		*"${D}/bin/aws ssm start-session "*AWS-StartPortForwardingSession*) return 0 ;;
	esac
	return 1
}
# gone <pid> - within 5 s the pid is no longer the stub tunnel (ended, or a zombie)
gone()
{
	local _
	for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
		is_stub_tunnel "$1" || return 0
		sleep 0.25
	done
	return 1
}
# closed <port> - within 5 s nothing listens on 127.0.0.1:<port>
closed()
{
	local _
	for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
		port_open "$1" || return 0
		sleep 0.25
	done
	return 1
}
# opens <checkout> <check> [NAME=value...] - ./tunnel-start.sh there opens a new stub tunnel: exit 0, "tunnel open (pid N)",
# N the stub's aws ssm start-session; N is left in OPENED
opens()
{
	local DIR=$1 CHECK=$2 RC
	shift 2
	RC=$(tun "${DIR}" tunnel-start.sh "$@")
	[ "${RC}" == "0" ] || fail "${CHECK}: tunnel-start.sh exited ${RC} (expected 0): $(out)"
	OPENED=$(sed -n 's/^tunnel-start\.sh: tunnel open (pid \([0-9][0-9]*\)).*/\1/p' "${D}/out" | head -1)
	[ -n "${OPENED}" ] || fail "${CHECK}: tunnel-start.sh did not open a new tunnel: $(out)"
	is_stub_tunnel "${OPENED}" || fail "${CHECK}: pid ${OPENED} is not the stub's aws ssm start-session: $(cmd_of "${OPENED}")"
}
# closes <checkout> <pid> <port> <check> [NAME=value...] - ./tunnel-stop.sh there closes the stub tunnel <pid>: exit 0, it
# says so, the aws process ends and the port stops listening (the plugin ended too)
closes()
{
	local DIR=$1 PID=$2 PORT=$3 CHECK=$4 RC
	shift 4
	RC=$(tun "${DIR}" tunnel-stop.sh "$@")
	[ "${RC}" == "0" ] || fail "${CHECK}: tunnel-stop.sh exited ${RC} (expected 0): $(out)"
	grep -qxF "tunnel-stop.sh: tunnel closed (pid ${PID})" "${D}/out" || fail "${CHECK}: tunnel-stop.sh did not close the tunnel (pid ${PID}): $(out)"
	gone "${PID}" || fail "${CHECK}: the tunnel's aws process ${PID} still runs after tunnel-stop.sh"
	closed "${PORT}" || fail "${CHECK}: 127.0.0.1:${PORT} still listens after tunnel-stop.sh (the plugin did not end)"
}
# bystander - a harmless sleep that is not the tunnel (sleep ${NAP}, not a child of the test); prints its pid
bystander()
{
	local P
	P=$( (sleep "${NAP}" > /dev/null 2>&1 & echo $!) )
	echo "${P}" >> "${D}/bystanders"
	echo "${P}"
}
PF_A=${STATE}/ssm-tunnel-$(key_of "${A}").pid
LF_A=${STATE}/ssm-tunnel-$(key_of "${A}").log
PF_B=${STATE}/ssm-tunnel-$(key_of "${B}").pid
WD_PF=${A}/wd/tunnel/ssm-tunnel.pid
WD_LF=${A}/wd/tunnel/ssm-tunnel.log

# the guard must be in force in a bash started as the scripts are, or no script runs
reset
# (the probe's target, the process group 999999999, does not exist: without the guard its kill fails, harmless)
# shellcheck disable=SC2016 # the probe's $(type -t kill) runs in the probe
printf '#!/bin/bash\necho "kill is a $(type -t kill)"\nkill -TERM -999999999\n' > "${A}/guard-probe.sh" && chmod +x "${A}/guard-probe.sh" || fail "could not write the guard probe"
tun "${A}" guard-probe.sh > /dev/null
grep -qxF "kill is a function" "${D}/out" && grep -qxF "refused: kill -TERM -999999999" "${D}/guard.log" \
	|| fail "the test's guard (BASH_ENV) is not in force in the scripts' bash - not running them: $(out) $(cat "${D}/guard.log")"
rm -f "${A}/guard-probe.sh"

# --- 1. the state is outside wd/, in an owner-only folder ---
if want 1; then
	reset
	mkdir -p "${STATE}" && chmod 755 "${STATE}" || fail "1: could not plant the state folder with mode 0755"
	opens "${A}" 1
	PID=${OPENED}
	[ "$(starts)" == "1" ] || fail "1: tunnel-start.sh made $(starts) start-session calls (expected 1)"
	grep -qxF "aws|ssm|start-session|--target|i-0123456789abcdef0|--document-name|AWS-StartPortForwardingSession|--parameters|{\"portNumber\":[\"${PORT_A}\"],\"localPortNumber\":[\"${PORT_A}\"]}|--region|us-east-1|" "${D}/calls" \
		|| fail "1: the aws call is not the port-forwarding session to the planted instance, port and region: $(cat "${D}/calls")"
	[ -f "${PF_A}" ] && [ ! -L "${PF_A}" ] || fail "1: no pid file ${PF_A}; in the checkout: $(cd "${A}" && find . -name 'ssm-tunnel*' | tr '\n' ' ')"
	[ "$(cat "${PF_A}")" == "${PID}" ] || fail "1: ${PF_A} holds '$(cat "${PF_A}")', not the tunnel's pid ${PID}"
	[ -f "${LF_A}" ] && [ ! -L "${LF_A}" ] && grep -q "Starting session with SessionId" "${LF_A}" || fail "1: ${LF_A} is not a plain file with the session's output"
	[ "$(mode_of "${STATE}")" == "drwx------" ] || fail "1: the state folder is $(mode_of "${STATE}"), not owner-only (drwx------)"
	[ -z "$(cd "${A}" && find . -name 'ssm-tunnel*')" ] && [ ! -e "${A}/wd/tunnel" ] \
		|| fail "1: tunnel state in the checkout: $(cd "${A}" && find . -name 'ssm-tunnel*' -o -name tunnel | tr '\n' ' ')"
	RC=$(tun "${A}" tunnel-status.sh)
	[ "${RC}" == "0" ] || fail "1: tunnel-status.sh exited ${RC} with the tunnel up (expected 0): $(out)"
	for L in "tunnel:   running (pid ${PID})" "port:     127.0.0.1:${PORT_A} listens" "home:     answers (HTTP 200): http://localhost:${PORT_A}"; do
		grep -qxF "${L}" "${D}/out" || fail "1: no '${L}' line from tunnel-status.sh: $(out)"
	done
	RC=$(tun "${A}" tunnel-start.sh)
	[ "${RC}" == "0" ] && grep -qF "tunnel-start.sh: the tunnel is already running (pid ${PID})" "${D}/out" || fail "1: a second tunnel-start.sh did not say the tunnel runs (exit ${RC}): $(out)"
	[ "$(starts)" == "1" ] || fail "1: the second tunnel-start.sh started another session"
	closes "${A}" "${PID}" "${PORT_A}" 1
	[ ! -e "${PF_A}" ] || fail "1: tunnel-stop.sh left ${PF_A}"
	# an empty or relative XDG_STATE_HOME: ~/.local/state
	HOME_STATE=${D}/home/.local/state/do-agent-aws
	for X in "" relative/state; do
		opens "${A}" 1 XDG_STATE_HOME="${X}"
		[ "$(cat "${HOME_STATE}/tunnel/ssm-tunnel-$(key_of "${A}").pid" 2>/dev/null)" == "${OPENED}" ] \
			|| fail "1: with XDG_STATE_HOME='${X}' the pid file is not in ${HOME_STATE}/tunnel: $(find "${D}/home" "${A}" -name 'ssm-tunnel*' | tr '\n' ' ')"
		[ "$(mode_of "${HOME_STATE}")" == "drwx------" ] && [ "$(mode_of "${HOME_STATE}/tunnel")" == "drwx------" ] \
			|| fail "1: ${HOME_STATE} and its tunnel folder are not owner-only: $(mode_of "${HOME_STATE}") $(mode_of "${HOME_STATE}/tunnel")"
		[ ! -e "${A}/relative" ] || fail "1: the relative XDG_STATE_HOME was used (${A}/relative)"
		closes "${A}" "${OPENED}" "${PORT_A}" 1 XDG_STATE_HOME="${X}"
	done
	# neither HOME nor XDG_STATE_HOME an absolute path: refused before any aws call
	reset
	RC=$(tun "${A}" tunnel-start.sh HOME= XDG_STATE_HOME=)
	[ "${RC}" == "1" ] && grep -qF "absolute HOME or XDG_STATE_HOME" "${D}/out" || fail "1: an empty HOME and XDG_STATE_HOME were not refused (exit ${RC}): $(out)"
	[ "$(starts)" == "0" ] || fail "1: tunnel-start.sh called aws with no state folder"
	echo "ok 1 - the tunnel's pid and log are plain files in \${XDG_STATE_HOME}/do-agent-aws/tunnel/ (made 0700 from 0755), not under wd/; status up (exit 0); a second start starts nothing; empty or relative XDG_STATE_HOME is ~/.local/state (0700); no absolute HOME or XDG_STATE_HOME is refused before aws runs"
fi

# --- 2. tunnel-stop.sh stops the stub tunnel and nothing else ---
if want 2; then
	reset
	NAPPER=$(bystander)
	opens "${A}" 2
	PID_A=${OPENED}
	opens "${B}" 2
	PID_B=${OPENED}
	[ -f "${PF_A}" ] && [ -f "${PF_B}" ] && [ "${PF_A}" != "${PF_B}" ] || fail "2: the two checkouts do not keep their own pid files: $(ls "${STATE}" 2>/dev/null | tr '\n' ' ')"
	: > "${D}/guard.log"
	closes "${A}" "${PID_A}" "${PORT_A}" 2
	[ ! -e "${PF_A}" ] || fail "2: tunnel-stop.sh left ${PF_A}"
	is_stub_tunnel "${PID_B}" && port_open "${PORT_B}" && [ "$(cat "${PF_B}" 2>/dev/null)" == "${PID_B}" ] \
		|| fail "2: the other checkout's tunnel (pid ${PID_B}, port ${PORT_B}) did not survive tunnel-stop.sh"
	napping "${NAPPER}" || fail "2: the sleep ${NAPPER} did not survive tunnel-stop.sh"
	OTHER=$(grep -vxF -e "sent: pkill -P ${PID_A}" -e "sent: kill ${PID_A}" "${D}/guard.log")
	[ -z "${OTHER}" ] || fail "2: tunnel-stop.sh sent other signals than to pid ${PID_A} and its children: $(echo "${OTHER}" | tr '\n' ';')"
	grep -qxF "sent: kill ${PID_A}" "${D}/guard.log" || fail "2: the guard's log has no kill ${PID_A}: $(tr '\n' ';' < "${D}/guard.log")"
	RC=$(tun "${A}" tunnel-stop.sh)
	[ "${RC}" == "0" ] && grep -qxF "tunnel-stop.sh: no tunnel is recorded as running" "${D}/out" || fail "2: a second tunnel-stop.sh did not say no tunnel runs (exit ${RC}): $(out)"
	closes "${B}" "${PID_B}" "${PORT_B}" 2
	echo "ok 2 - tunnel-stop.sh ends the checkout's aws process and its plugin (the port closes) and removes its pid file; the other checkout's tunnel and a sleep keep running; no signal to anything else"
fi

# --- 3. a planted pid that is not a process id: never signalled, never the tunnel ---
if want 3; then
	for BAD in -1 0; do
		for WHERE in "${WD_PF}" "${PF_A}"; do
			reset
			rm -f "${WD_PF}" "${PF_A}"
			mkdir -p "$(dirname "${WHERE}")" && printf '%s\n' "${BAD}" > "${WHERE}" || fail "3: could not plant ${BAD} in ${WHERE}"
			RC=$(tun "${A}" tunnel-stop.sh)
			quiet "3: tunnel-stop.sh, with the pid ${BAD} planted in ${WHERE#"${D}/"},"
			[ "${RC}" == "0" ] || fail "3: tunnel-stop.sh exited ${RC} with ${BAD} planted in ${WHERE#"${D}/"} (expected 0): $(out)"
			grep -qF "tunnel closed (pid ${BAD})" "${D}/out" && fail "3: tunnel-stop.sh took the planted ${BAD} for the tunnel: $(out)"
			printf '%s\n' "${BAD}" > "${WHERE}"
			RC=$(tun "${A}" tunnel-status.sh)
			quiet "3: tunnel-status.sh, with the pid ${BAD} planted in ${WHERE#"${D}/"},"
			[ "${RC}" == "1" ] && grep -qxF "tunnel:   not running (./tunnel-start.sh opens it)" "${D}/out" \
				|| fail "3: tunnel-status.sh took the planted ${BAD} in ${WHERE#"${D}/"} for the tunnel (exit ${RC}): $(out)"
			printf '%s\n' "${BAD}" > "${WHERE}"
			opens "${A}" "3 (${BAD} planted in ${WHERE#"${D}/"})"
			quiet "3: tunnel-start.sh, with the pid ${BAD} planted in ${WHERE#"${D}/"},"
			closes "${A}" "${OPENED}" "${PORT_A}" 3
		done
	done
	rm -f "${WD_PF}"
	echo "ok 3 - -1 and 0 planted in wd/tunnel/ssm-tunnel.pid or in the state pid file: no signal sent or tried, stop closes nothing, status says not running (exit 1), start opens a new tunnel"
fi

# --- 4. a planted pid of a live process that is not the tunnel: never signalled, never the tunnel ---
if want 4; then
	NAPPER=$(bystander)
	napping "${NAPPER}" || fail "4: the sleep did not start"
	for PS_KIND in real nops; do
		VARS=()
		WHO="the real ps"
		if [ "${PS_KIND}" == "nops" ]; then
			VARS=(PATH="${D}/bin-nops:${D}/bin:${PATH}")
			WHO="a ps that prints nothing for -o, as Git Bash's"
		fi
		for WHERE in "${WD_PF}" "${PF_A}"; do
			reset
			rm -f "${WD_PF}" "${PF_A}"
			mkdir -p "$(dirname "${WHERE}")" && printf '%s\n' "${NAPPER}" > "${WHERE}" || fail "4: could not plant ${NAPPER} in ${WHERE}"
			RC=$(tun "${A}" tunnel-stop.sh "${VARS[@]}")
			napping "${NAPPER}" || fail "4: tunnel-stop.sh (${WHO}) killed the planted pid ${NAPPER} (${WHERE#"${D}/"}), a sleep that is not the tunnel: $(out)"
			quiet "4: tunnel-stop.sh (${WHO}), with the sleep's pid planted in ${WHERE#"${D}/"},"
			[ "${RC}" == "0" ] || fail "4: tunnel-stop.sh (${WHO}) exited ${RC} (expected 0): $(out)"
			grep -qF "tunnel closed (pid ${NAPPER})" "${D}/out" && fail "4: tunnel-stop.sh (${WHO}) took the sleep ${NAPPER} for the tunnel: $(out)"
			printf '%s\n' "${NAPPER}" > "${WHERE}"
			RC=$(tun "${A}" tunnel-status.sh "${VARS[@]}")
			[ "${RC}" == "1" ] && grep -qxF "tunnel:   not running (./tunnel-start.sh opens it)" "${D}/out" \
				|| fail "4: tunnel-status.sh (${WHO}) took the sleep ${NAPPER} in ${WHERE#"${D}/"} for the tunnel (exit ${RC}): $(out)"
			printf '%s\n' "${NAPPER}" > "${WHERE}"
			opens "${A}" "4 (${WHO}, the sleep's pid planted in ${WHERE#"${D}/"})" "${VARS[@]}"
			napping "${NAPPER}" || fail "4: tunnel-start.sh (${WHO}) killed the sleep ${NAPPER}"
			quiet "4: tunnel-start.sh (${WHO}), with the sleep's pid planted in ${WHERE#"${D}/"},"
			# closed with the real ps, which shows the new tunnel's command line
			closes "${A}" "${OPENED}" "${PORT_A}" 4
			napping "${NAPPER}" || fail "4: tunnel-stop.sh killed the sleep ${NAPPER} while it closed the tunnel"
		done
	done
	rm -f "${WD_PF}"
	# the real tunnel with a ps that prints nothing for -o: found through /proc where there is one, else left alone
	NOPS=(PATH="${D}/bin-nops:${D}/bin:${PATH}")
	reset
	opens "${A}" 4
	RC=$(tun "${A}" tunnel-status.sh "${NOPS[@]}")
	if [ -r "/proc/$$/cmdline" ]; then
		[ "${RC}" == "0" ] && grep -qxF "tunnel:   running (pid ${OPENED})" "${D}/out" \
			|| fail "4: with a ps that prints nothing for -o, tunnel-status.sh did not find the tunnel through /proc (exit ${RC}): $(out)"
		closes "${A}" "${OPENED}" "${PORT_A}" 4 "${NOPS[@]}"
		NOPS_SAYS="found and closed through /proc"
	else
		[ "${RC}" == "1" ] || fail "4: with a ps that prints nothing for -o and no /proc, tunnel-status.sh took pid ${OPENED} for the tunnel (exit ${RC}): $(out)"
		RC=$(tun "${A}" tunnel-stop.sh "${NOPS[@]}")
		quiet "4: tunnel-stop.sh, with a ps that prints nothing for -o and no /proc,"
		is_stub_tunnel "${OPENED}" && grep -qF "pid ${OPENED} is alive but ps does not show it is the tunnel's" "${D}/out" \
			|| fail "4: with a ps that prints nothing for -o and no /proc, tunnel-stop.sh did not leave pid ${OPENED} alone and say so (exit ${RC}): $(out)"
		# the test closes that tunnel itself
		pkill -P "${OPENED}"
		kill "${OPENED}"
		gone "${OPENED}" && closed "${PORT_A}" || fail "4: could not close the stub tunnel ${OPENED}"
		NOPS_SAYS="not signalled where nothing shows its command line"
	fi
	echo "ok 4 - a live sleep's pid planted in wd/tunnel/ssm-tunnel.pid or in the state pid file, with the real ps and with a ps that prints nothing for -o: never signalled (the sleep survives), stop closes nothing, status says not running, start opens a new tunnel; with that ps the real tunnel is ${NOPS_SAYS}"
fi

# --- 5. a pid or log file that is a symbolic link is never written or read through ---
if want 5; then
	VICTIM=${D}/victim.txt
	VICTIM_PID=${D}/victim-pid.txt
	printf 'precious line of a file of yours\n' > "${VICTIM}"
	printf 'precious pid file of yours\n' > "${VICTIM_PID}"
	cp "${VICTIM}" "${D}/victim.orig" && cp "${VICTIM_PID}" "${D}/victim-pid.orig" || fail "5: could not keep the targets' copies"
	untouched() { cmp -s "${VICTIM}" "${D}/victim.orig" && cmp -s "${VICTIM_PID}" "${D}/victim-pid.orig"; }
	# in wd/tunnel/, the agent container's /wd/tunnel: links to files of yours
	reset
	rm -f "${PF_A}" "${LF_A}"
	mkdir -p "${A}/wd/tunnel" && ln -s "${VICTIM}" "${WD_LF}" && ln -s "${VICTIM_PID}" "${WD_PF}" || fail "5: could not plant the links in wd/tunnel"
	RC=$(tun "${A}" tunnel-start.sh)
	untouched || fail "5: tunnel-start.sh wrote through a link planted in wd/tunnel/: ${VICTIM} now holds '$(head -1 "${VICTIM}")', ${VICTIM_PID} '$(head -1 "${VICTIM_PID}")'"
	[ "${RC}" == "0" ] || fail "5: tunnel-start.sh exited ${RC} with links in wd/tunnel/ (expected 0): $(out)"
	OPENED=$(sed -n 's/^tunnel-start\.sh: tunnel open (pid \([0-9][0-9]*\)).*/\1/p' "${D}/out" | head -1)
	[ -n "${OPENED}" ] || fail "5: tunnel-start.sh did not open a tunnel with links in wd/tunnel/: $(out)"
	RC=$(tun "${A}" tunnel-status.sh)
	grep -qF "precious" "${D}/out" && fail "5: tunnel-status.sh printed a planted link's target: $(out)"
	closes "${A}" "${OPENED}" "${PORT_A}" 5
	untouched || fail "5: tunnel-status.sh or tunnel-stop.sh wrote through a link planted in wd/tunnel/"
	[ -L "${WD_LF}" ] && [ -L "${WD_PF}" ] || fail "5: the links planted in wd/tunnel/ were replaced: the scripts write there"
	rm -f "${WD_LF}" "${WD_PF}"
	# in the state folder: a linked pid file, log file and folder are refused
	for LINK in pid log folder; do
		reset
		rm -f "${PF_A}" "${LF_A}"
		case "${LINK}" in
			pid) ln -s "${VICTIM_PID}" "${PF_A}" ;;
			log) ln -s "${VICTIM}" "${LF_A}" ;;
			folder) rm -rf "${STATE:?}" && mkdir -p "${D}/elsewhere" && ln -s "${D}/elsewhere" "${STATE}" ;;
		esac || fail "5: could not plant the ${LINK} link in the state folder"
		for S in tunnel-start.sh tunnel-status.sh tunnel-stop.sh; do
			RC=$(tun "${A}" "${S}")
			if [ "${S} ${LINK}" == "tunnel-stop.sh log" ]; then
				# tunnel-stop.sh neither reads nor writes the log
				[ "${RC}" == "0" ] || fail "5: tunnel-stop.sh exited ${RC} with the state log a link (expected 0, it does not use the log): $(out)"
			else
				[ "${RC}" == "1" ] && grep -qF "is a symbolic link" "${D}/out" || fail "5: ${S} did not refuse the state ${LINK} as a link (exit ${RC}): $(out)"
			fi
			grep -qF "precious" "${D}/out" && fail "5: ${S} printed the linked ${LINK}'s target: $(out)"
		done
		[ "$(starts)" == "0" ] || fail "5: aws ran although the state ${LINK} is a link"
		quiet "5: with the state ${LINK} a link, a script"
		untouched || fail "5: a script wrote through the state ${LINK} link"
		[ -z "$(ls -A "${D}/elsewhere" 2>/dev/null)" ] || fail "5: a script wrote into the linked state folder's target: $(ls -A "${D}/elsewhere" | tr '\n' ' ')"
		case "${LINK}" in
			pid) rm -f "${PF_A}" ;;
			log) rm -f "${LF_A}" ;;
			folder) rm -f "${STATE}" ;;
		esac
	done
	echo "ok 5 - links planted in wd/tunnel/ are not written or read through (their targets untouched, not printed); a linked pid file or state folder is refused by start, status and stop, a linked log by start and status (exit 1), before any aws call, without a signal, the target unchanged"
fi

# --- 6. the options: -h and --help, and any other argument refused ---
if want 6; then
	for S in tunnel-start.sh tunnel-status.sh tunnel-stop.sh; do
		for ARG in -h --help -x start; do
			reset
			RC=$(tun "${A}" "${S}" -- "${ARG}")
			case "${ARG}" in
				-h|--help) [ "${RC}" == "0" ] || fail "6: ${S} ${ARG} exited ${RC} (expected 0): $(out)" ;;
				*)
					[ "${RC}" == "2" ] || fail "6: ${S} exited ${RC} on the argument '${ARG}' (expected 2): $(out)"
					grep -qF "${S}: unknown argument '${ARG}'" "${D}/out" || fail "6: ${S} did not name the refused argument '${ARG}': $(out)"
					;;
			esac
			grep -qF "Usage: ./${S} - " "${D}/out" || fail "6: ${S} ${ARG} printed no usage line: $(out)"
			[ "$(starts)" == "0" ] || fail "6: ${S} ${ARG} ran aws"
		done
	done
	echo "ok 6 - start, status and stop: -h and --help print the usage (exit 0); -x and a word are refused by name with the usage (exit 2); no aws call"
fi

# --- 7. tunnel-install.sh: the pinned release only, and only a file with the pinned SHA-256 ---
if want 7; then
	I=${D}/checkout-install
	mkdir -p "${I}" "${D}/sys" "${D}/ibin" "${D}/ibin-dpkg" "${D}/ibin-rpm" "${D}/ibin-brew" "${D}/itmp" \
		&& cp "${SCRIPTS}/tunnel-install.sh" "${BASE_DIR}/.env" "${BASE_DIR}/.fun" "${I}/" || fail "7: could not copy tunnel-install.sh, .env and .fun"
	# the system's tools that .env, .fun and tunnel-install.sh use, and nothing else: no real brew, sudo, dpkg, rpm, curl
	# or session-manager-plugin is on the PATH of these runs; the hash tools each in a folder of its own
	for T in awk basename cat chmod cksum cut date dirname env grep head hostname id ifconfig ls mkdir mktemp rm sed sort tail tr uniq wc whoami; do
		P=$(type -P "${T}") && ln -s "${P}" "${D}/sys/${T}"
	done
	HASH_TOOLS=""
	for T in sha256sum shasum openssl; do
		P=$(type -P "${T}") || continue
		mkdir -p "${D}/hash-${T}" && ln -s "${P}" "${D}/hash-${T}/${T}" && HASH_TOOLS="${HASH_TOOLS} ${T}"
	done
	[ -n "${HASH_TOOLS}" ] || fail "7: this system has none of sha256sum, shasum and openssl"
	mkdir -p "${D}/hash-none"
	ALL_HASH=""
	for T in ${HASH_TOOLS}; do ALL_HASH="${ALL_HASH}:${D}/hash-${T}"; done
	cat > "${D}/ibin/uname" << 'STUB'
#!/bin/bash
# test-tunnel.sh's uname: the system of the route under test
case "$1" in
	-s) echo "${STUB_UNAME_S}" ;;
	-m) echo "${STUB_UNAME_M}" ;;
	*) echo "${STUB_UNAME_S} test-host 1.0 test ${STUB_UNAME_M}" ;;
esac
STUB
	cat > "${D}/ibin/curl" << 'STUB'
#!/bin/bash
# test-tunnel.sh's curl: records its words and writes ${STUB_ARTIFACT} to the -o file; nothing is fetched
printf '%s|' curl "$@" >> "${STUB_CALLS}"; echo >> "${STUB_CALLS}"
while [ $# -gt 0 ]; do
	case "$1" in
		-o) cat "${STUB_ARTIFACT}" > "$2"; shift 2 ;;
		*) shift ;;
	esac
done
exit 0
STUB
	for T in sudo unzip cygpath powershell.exe ibin-dpkg/dpkg ibin-rpm/rpm ibin-rpm/dnf ibin-brew/brew; do
		case "${T}" in */*) F=${D}/${T}; T=${T#*/} ;; *) F=${D}/ibin/${T} ;; esac
		# each records its words and answers 0; brew answers ${STUB_BREW_RC} (0 when unset)
		X=0
		# shellcheck disable=SC2016 # expanded by the stub
		[ "${T}" == "brew" ] && X='${STUB_BREW_RC:-0}'
		printf '#!/bin/bash\nprintf '"'"'%%s|'"'"' %s "$@" >> "${STUB_CALLS}"; echo >> "${STUB_CALLS}"\nexit %s\n' "${T}" "${X}" > "${F}"
	done
	chmod +x "${D}"/ibin/* "${D}"/ibin-dpkg/* "${D}"/ibin-rpm/* "${D}"/ibin-brew/*
	# PLANTED: the artifact every download gets, a file that is not the plugin
	printf 'not the Session Manager plugin\n' > "${D}/artifact"
	PLANTED_SUM=$( (sha256sum "${D}/artifact" || shasum -a 256 "${D}/artifact" || openssl dgst -sha256 -r "${D}/artifact") 2>/dev/null | cut -d ' ' -f 1)
	[[ "${PLANTED_SUM}" =~ ^[0-9a-f]{64}$ ]] || fail "7: could not hash the planted artifact (${PLANTED_SUM})"
	PLUGIN_VERSION=$(sed -n 's/^PLUGIN_VERSION=\([0-9][0-9.]*\)$/\1/p' "${I}/tunnel-install.sh")
	# CONTROL: the same script with the planted artifact's sum for every pin
	sed "s/[0-9a-f]\{64\}/${PLANTED_SUM}/g" "${I}/tunnel-install.sh" > "${I}/tunnel-install-control.sh" && chmod +x "${I}/tunnel-install-control.sh" \
		|| fail "7: could not write the control copy"
	# itun <script> <folders> <uname -s> <uname -m> [NAME=value...] - ./<script> in the install checkout, the environment
	# emptied, PATH the stub folders given and the system's tools; its output in ${D}/out; prints its exit status
	itun()
	{
		local SCRIPT=$1 DIRS=$2 S=$3 M=$4
		shift 4
		: > "${D}/calls"
		( cd "${I}" && env -i PATH="${DIRS}:${D}/sys" HOME="${D}/home" TMPDIR="${D}/itmp" STUB_CALLS="${D}/calls" \
			STUB_ARTIFACT="${D}/artifact" STUB_UNAME_S="${S}" STUB_UNAME_M="${M}" "$@" "./${SCRIPT}" ) > "${D}/out" 2>&1 < /dev/null
		echo $?
	}
	installs() { grep -E '^(sudo|dpkg|rpm|dnf|yum|unzip|cygpath|powershell\.exe)\|' "${D}/calls"; }
	fetched() { sed -n 's/^curl|.*|\(https:[^|]*\)|$/\1/p' "${D}/calls"; }
	ROUTES="Darwin:x86_64::mac/sessionmanager-bundle.zip Darwin:arm64::mac_arm64/sessionmanager-bundle.zip
		Linux:x86_64:dpkg:ubuntu_64bit/session-manager-plugin.deb Linux:aarch64:dpkg:ubuntu_arm64/session-manager-plugin.deb
		Linux:x86_64:rpm:linux_64bit/session-manager-plugin.rpm Linux:aarch64:rpm:linux_arm64/session-manager-plugin.rpm
		MINGW64_NT-10.0-19045:x86_64::windows/SessionManagerPluginSetup.exe"
	for R in ${ROUTES}; do
		S=${R%%:*}; R=${R#*:}; M=${R%%:*}; R=${R#*:}; PM=${R%%:*}; FILE=${R#*:}
		DIRS=${D}/ibin${PM:+:${D}/ibin-${PM}}${ALL_HASH}
		WHO="${S%%_*} ${M}${PM:+ ${PM}}"
		RC=$(itun tunnel-install.sh "${DIRS}" "${S}" "${M}")
		[ -z "$(installs)" ] || fail "7: tunnel-install.sh (${WHO}) went on to install a download whose SHA-256 is not the pinned one: $(installs | tr '\n' ' ')"
		[ "${RC}" == "1" ] || fail "7: tunnel-install.sh (${WHO}) exited ${RC} on an artifact that is not the pinned file (expected 1): $(out)"
		grep -qF "has SHA-256 ${PLANTED_SUM}, not the pinned " "${D}/out" || fail "7: tunnel-install.sh (${WHO}) did not refuse the artifact by its SHA-256: $(out)"
		[ -n "${PLUGIN_VERSION}" ] && [ "$(fetched)" == "https://s3.amazonaws.com/session-manager-downloads/plugin/${PLUGIN_VERSION}/${FILE}" ] \
			|| fail "7: tunnel-install.sh (${WHO}) fetched '$(fetched)', not ${FILE} of a pinned release (PLUGIN_VERSION='${PLUGIN_VERSION}')"
		[ -z "$(ls -A "${D}/itmp")" ] || fail "7: tunnel-install.sh (${WHO}) left files in TMPDIR: $(ls -A "${D}/itmp" | tr '\n' ' ')"
		# CONTROL: with the planted sum pinned, the route's install step runs
		RC=$(itun tunnel-install-control.sh "${DIRS}" "${S}" "${M}")
		[ "${RC}" == "0" ] && [ -n "$(installs)" ] && grep -qF "SHA-256 checked: ${FILE} of release ${PLUGIN_VERSION}" "${D}/out" \
			|| fail "7: CONTROL: the copy with the planted sum pinned did not install on ${WHO} (exit ${RC}): $(out) $(installs | tr '\n' ' ')"
	done
	# each hash tool alone, and none
	for T in ${HASH_TOOLS} none; do
		DIRS=${D}/ibin:${D}/ibin-dpkg:${D}/hash-${T}
		RC=$(itun tunnel-install.sh "${DIRS}" Linux x86_64)
		if [ "${T}" == "none" ]; then
			[ "${RC}" == "1" ] && grep -qF "no sha256sum, shasum or openssl here to check" "${D}/out" || fail "7: with no hash tool, tunnel-install.sh did not refuse (exit ${RC}): $(out)"
			[ -z "$(installs)" ] || fail "7: with no hash tool, tunnel-install.sh installed: $(installs | tr '\n' ' ')"
			continue
		fi
		[ "${RC}" == "1" ] && grep -qF "has SHA-256 ${PLANTED_SUM}, not the pinned " "${D}/out" && [ -z "$(installs)" ] \
			|| fail "7: with ${T} alone, tunnel-install.sh did not refuse the artifact by its SHA-256 (exit ${RC}): $(out)"
		RC=$(itun tunnel-install-control.sh "${DIRS}" Linux x86_64)
		case "${RC} $(installs)" in
			"0 sudo|dpkg|-i|${D}/itmp/tunnel-install."*"/session-manager-plugin.deb|") ;;
			*) fail "7: CONTROL: with ${T} alone, the copy with the planted sum pinned did not reach sudo dpkg -i (exit ${RC}): $(out) $(installs | tr '\n' ' ')" ;;
		esac
	done
	# Homebrew: the cask, nothing downloaded; brew failing: the bundle, checked the same way
	RC=$(itun tunnel-install.sh "${D}/ibin:${D}/ibin-brew${ALL_HASH}" Darwin arm64)
	[ "${RC}" == "0" ] && grep -qxF "brew|install|--cask|session-manager-plugin|" "${D}/calls" && [ -z "$(fetched)" ] && [ -z "$(installs)" ] \
		|| fail "7: with brew, tunnel-install.sh did not install the cask alone (exit ${RC}): $(out) $(tr '\n' ' ' < "${D}/calls")"
	RC=$(itun tunnel-install.sh "${D}/ibin:${D}/ibin-brew${ALL_HASH}" Darwin arm64 STUB_BREW_RC=1)
	[ "${RC}" == "1" ] && grep -qF "has SHA-256 ${PLANTED_SUM}, not the pinned " "${D}/out" && [ -z "$(installs)" ] \
		|| fail "7: when brew fails, the bundle was not refused by its SHA-256 (exit ${RC}): $(out) $(installs | tr '\n' ' ')"
	echo "ok 7 - tunnel-install.sh on macOS x86_64 and arm64, Linux x86_64 and aarch64 (dpkg, rpm) and Windows fetches its file of release ${PLUGIN_VERSION}, refuses one whose SHA-256 is not pinned (exit 1, no install step, TMPDIR empty); with${HASH_TOOLS} each alone the check works, with none it refuses; brew installs the cask with nothing downloaded; CONTROL: a copy with the planted sum pinned installs on every route"
fi

echo "Test-tunnel succeeded"
