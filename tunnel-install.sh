#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0

# ./tunnel-install.sh - install the AWS Session Manager plugin on THIS machine, which ./tunnel-start.sh needs beside the AWS CLI
# (docs/manual/install.md "Reaching the UIs with an SSM tunnel"). It picks the install for the operating system:
#   macOS            Homebrew (brew install --cask session-manager-plugin) when brew is there and works; otherwise AWS's
#                    bundle, installed to /usr/local/sessionmanagerplugin with a link in /usr/local/bin (asks for sudo)
#   Linux            AWS's .deb (dpkg) or .rpm (rpm), by what the system has; x86_64 and arm64 (asks for sudo)
#   Windows          AWS's installer, run silently with an elevation prompt, from Git Bash, MSYS2 or Cygwin
# Everything is downloaded over HTTPS from AWS's own bucket (s3.amazonaws.com/session-manager-downloads) into a temporary
# folder that is removed at the end. Already installed is not an error: it says so and exits 0. ./tunnel-uninstall.sh
# removes it. Any argument but -h or --help is refused with the usage line, exit 2, before anything runs.

usage()
{
	echo "Usage: $0 - install the AWS Session Manager plugin on this machine (macOS, Linux, Windows); ./tunnel-uninstall.sh removes it; -h prints this"
}
while [ $# -gt 0 ]; do
	case "$1" in
		-h|--help) usage; exit 0 ;;
		*) echo "tunnel-install.sh: unknown argument '$1' - tunnel-install.sh takes no argument" >&2; usage >&2; exit 2 ;;
	esac
done

source .env

if [ "${DEBUG}" == "true" ]; then
	set -x
fi

BASE_URL=https://s3.amazonaws.com/session-manager-downloads/plugin/latest

fail()
{
	echo "tunnel-install.sh: ERROR - $*" >&2
	exit 1
}

# run <command...> - show the command when VERBOSE=true, run it unless DRY_RUN=true
run()
{
	[ "${VERBOSE}" == "true" ] && echo "+ $*"
	[ "${DRY_RUN}" == "true" ] && return 0
	"$@"
}

# download <url> <file> - fetch from AWS's bucket, failing on an HTTP error
download()
{
	command -v curl >/dev/null 2>&1 || fail "curl is not installed"
	run curl -fsSL --proto '=https' --tlsv1.2 -o "$2" "$1" || fail "the download of $1 failed"
}

if command -v session-manager-plugin >/dev/null 2>&1; then
	echo "tunnel-install.sh: the Session Manager plugin is already installed: $(command -v session-manager-plugin)"
	exit 0
fi

OS=$(uname -s)
ARCH=$(uname -m)
WORK=$(mktemp -d "${TMPDIR:-/tmp}/tunnel-install.XXXXXX") || fail "cannot create a temporary folder"
trap 'rm -rf "${WORK}"' EXIT

install_mac()
{
	if command -v brew >/dev/null 2>&1; then
		echo "tunnel-install.sh: macOS - installing with Homebrew"
		if run brew install --cask session-manager-plugin; then
			return 0
		fi
		echo "tunnel-install.sh: Homebrew could not install it; trying AWS's bundle" >&2
	fi
	local DIR=mac
	[ "${ARCH}" == "arm64" ] && DIR=mac_arm64
	echo "tunnel-install.sh: macOS (${ARCH}) - installing AWS's bundle; sudo asks for your password"
	download "${BASE_URL}/${DIR}/sessionmanager-bundle.zip" "${WORK}/bundle.zip"
	command -v unzip >/dev/null 2>&1 || fail "unzip is not installed"
	run unzip -q "${WORK}/bundle.zip" -d "${WORK}" || fail "the bundle did not unzip"
	run sudo "${WORK}/sessionmanager-bundle/install" -i /usr/local/sessionmanagerplugin -b /usr/local/bin/session-manager-plugin
}

install_linux()
{
	local DEB_DIR RPM_DIR
	case "${ARCH}" in
		x86_64|amd64)  DEB_DIR=ubuntu_64bit; RPM_DIR=linux_64bit ;;
		aarch64|arm64) DEB_DIR=ubuntu_arm64; RPM_DIR=linux_arm64 ;;
		*) fail "no Session Manager plugin package for ${ARCH}" ;;
	esac
	if command -v dpkg >/dev/null 2>&1; then
		echo "tunnel-install.sh: Linux (${ARCH}, dpkg) - installing AWS's .deb; sudo asks for your password"
		download "${BASE_URL}/${DEB_DIR}/session-manager-plugin.deb" "${WORK}/session-manager-plugin.deb"
		run sudo dpkg -i "${WORK}/session-manager-plugin.deb"
	elif command -v rpm >/dev/null 2>&1; then
		echo "tunnel-install.sh: Linux (${ARCH}, rpm) - installing AWS's .rpm; sudo asks for your password"
		download "${BASE_URL}/${RPM_DIR}/session-manager-plugin.rpm" "${WORK}/session-manager-plugin.rpm"
		if command -v dnf >/dev/null 2>&1; then
			run sudo dnf install -y "${WORK}/session-manager-plugin.rpm"
		elif command -v yum >/dev/null 2>&1; then
			run sudo yum install -y "${WORK}/session-manager-plugin.rpm"
		else
			run sudo rpm -i "${WORK}/session-manager-plugin.rpm"
		fi
	else
		fail "this Linux has neither dpkg nor rpm; install the plugin by hand: https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html"
	fi
}

install_windows()
{
	command -v powershell.exe >/dev/null 2>&1 || fail "powershell.exe is not on the PATH of this shell"
	echo "tunnel-install.sh: Windows - installing AWS's installer silently; accept the administrator prompt"
	download "${BASE_URL}/windows/SessionManagerPluginSetup.exe" "${WORK}/SessionManagerPluginSetup.exe"
	local EXE
	EXE=$(cygpath -w "${WORK}/SessionManagerPluginSetup.exe" 2>/dev/null) || EXE="${WORK}/SessionManagerPluginSetup.exe"
	run powershell.exe -NoProfile -Command "\$p = Start-Process -FilePath '${EXE}' -ArgumentList '/quiet' -Verb RunAs -Wait -PassThru; exit \$p.ExitCode"
}

case "${OS}" in
	Darwin) install_mac ;;
	Linux) install_linux ;;
	MINGW*|MSYS*|CYGWIN*) install_windows ;;
	*) fail "unsupported operating system '${OS}'" ;;
esac
RC=$?

if [ "${DRY_RUN}" == "true" ]; then
	exit 0
fi
if [ "${RC}" -ne 0 ]; then
	fail "the install failed (exit ${RC})"
fi

# the plugin is on the PATH of a new shell; on Windows the shell this runs in does not see it yet
if command -v session-manager-plugin >/dev/null 2>&1; then
	echo "tunnel-install.sh: installed: $(command -v session-manager-plugin) $(session-manager-plugin --version 2>/dev/null)"
else
	echo "tunnel-install.sh: installed; open a new terminal so the PATH includes it, then run ./tunnel-start.sh"
fi

if [ "${DEBUG}" == "true" ]; then
	set +x
fi
