#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0

# ./tunnel-uninstall.sh - remove the AWS Session Manager plugin ./tunnel-install.sh installed (docs/manual/install.md "Reaching
# the UIs with an SSM tunnel"), the way it was installed:
#   macOS            brew uninstall --cask when Homebrew installed it; AWS's bundle: /usr/local/sessionmanagerplugin and the
#                    link in /usr/local/bin (asks for sudo)
#   Linux            dpkg -r or rpm -e, by the package manager that holds it (asks for sudo)
#   Windows          the plugin's own uninstaller, silently, with an elevation prompt, from Git Bash, MSYS2 or Cygwin
# Not installed is not an error (exit 0). The AWS CLI and your AWS credentials are not touched. A tunnel that is open is
# not closed: run ./tunnel-stop.sh first. Any argument but -h or --help is refused with the usage line, exit 2.

usage()
{
	echo "Usage: $0 - remove the AWS Session Manager plugin from this machine (macOS, Linux, Windows); -h prints this"
}
while [ $# -gt 0 ]; do
	case "$1" in
		-h|--help) usage; exit 0 ;;
		*) echo "tunnel-uninstall.sh: unknown argument '$1' - tunnel-uninstall.sh takes no argument" >&2; usage >&2; exit 2 ;;
	esac
done

source .env

if [ "${DEBUG}" == "true" ]; then
	set -x
fi

fail()
{
	echo "tunnel-uninstall.sh: ERROR - $*" >&2
	exit 1
}

# run <command...> - show the command when VERBOSE=true, run it unless DRY_RUN=true
run()
{
	[ "${VERBOSE}" == "true" ] && echo "+ $*"
	[ "${DRY_RUN}" == "true" ] && return 0
	"$@"
}

OS=$(uname -s)
DONE=false

uninstall_mac()
{
	if command -v brew >/dev/null 2>&1 && brew list --cask session-manager-plugin >/dev/null 2>&1; then
		echo "tunnel-uninstall.sh: macOS - removing the Homebrew cask"
		run brew uninstall --cask session-manager-plugin || fail "brew could not remove it"
		DONE=true
	fi
	if [ -d /usr/local/sessionmanagerplugin ]; then
		echo "tunnel-uninstall.sh: macOS - removing AWS's bundle; sudo asks for your password"
		run sudo rm -rf /usr/local/sessionmanagerplugin || fail "could not remove /usr/local/sessionmanagerplugin"
		# the link in /usr/local/bin, only when it is a link (a file another tool put there is left alone)
		[ -L /usr/local/bin/session-manager-plugin ] && { run sudo rm -f /usr/local/bin/session-manager-plugin || fail "could not remove the link"; }
		DONE=true
	fi
}

uninstall_linux()
{
	if command -v dpkg >/dev/null 2>&1 && dpkg -s session-manager-plugin >/dev/null 2>&1; then
		echo "tunnel-uninstall.sh: Linux (dpkg) - removing the package; sudo asks for your password"
		run sudo dpkg -r session-manager-plugin || fail "dpkg could not remove it"
		DONE=true
	elif command -v rpm >/dev/null 2>&1 && rpm -q session-manager-plugin >/dev/null 2>&1; then
		echo "tunnel-uninstall.sh: Linux (rpm) - removing the package; sudo asks for your password"
		run sudo rpm -e session-manager-plugin || fail "rpm could not remove it"
		DONE=true
	fi
}

uninstall_windows()
{
	command -v powershell.exe >/dev/null 2>&1 || fail "powershell.exe is not on the PATH of this shell"
	echo "tunnel-uninstall.sh: Windows - running the plugin's uninstaller silently; accept the administrator prompt"
	# the Programs and Features entry the installer wrote; its uninstall string is run with /quiet
	run powershell.exe -NoProfile -Command "
		\$keys = 'HKLM:\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\*','HKLM:\\SOFTWARE\\WOW6432Node\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\*'
		\$e = Get-ItemProperty \$keys -ErrorAction SilentlyContinue | Where-Object { \$_.DisplayName -like 'Session Manager Plugin*' } | Select-Object -First 1
		if (-not \$e) { exit 3 }
		\$cmd = if (\$e.QuietUninstallString) { \$e.QuietUninstallString } else { \$e.UninstallString + ' /quiet' }
		\$p = Start-Process -FilePath cmd.exe -ArgumentList '/c', \$cmd -Verb RunAs -Wait -PassThru
		exit \$p.ExitCode"
	local RC=$?
	case "${RC}" in
		0) DONE=true ;;
		3) ;;
		*) fail "the Windows uninstaller failed (exit ${RC}); remove it in Settings, Apps, Session Manager Plugin" ;;
	esac
}

case "${OS}" in
	Darwin) uninstall_mac ;;
	Linux) uninstall_linux ;;
	MINGW*|MSYS*|CYGWIN*) uninstall_windows ;;
	*) fail "unsupported operating system '${OS}'" ;;
esac

if [ "${DONE}" == "true" ]; then
	echo "tunnel-uninstall.sh: the Session Manager plugin is removed"
else
	echo "tunnel-uninstall.sh: nothing to remove - the plugin was not installed by ./tunnel-install.sh or is already gone"
fi

if [ "${DEBUG}" == "true" ]; then
	set +x
fi
