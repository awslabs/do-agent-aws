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
# folder that is removed at the end: the plugin release PLUGIN_VERSION below, never plugin/latest, and each file is checked
# against the SHA-256 pinned below before anything runs as root - a file that differs is deleted and nothing is installed.
# Homebrew's cask pins its own version and SHA-256 (of AWS's signed .pkg), which brew checks before it installs.
# Already installed is not an error: it says so and exits 0. ./tunnel-uninstall.sh removes it. Any argument but -h or
# --help is refused with the usage line, exit 2, before anything runs.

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

# The plugin release installed, and the SHA-256 of each of its files, pinned: what runs as root is the file whose sum is
# here, never whatever plugin/latest holds that day. AWS's release notes:
# https://docs.aws.amazon.com/systems-manager/latest/userguide/plugin-version-history.html. To move to a newer release,
# set PLUGIN_VERSION and replace each sum with that of the release's file, fetched once from ${BASE_URL}/<platform>/<file>
# and checked first: AWS signs the Linux .deb and .rpm (GPG key 2C4D4AFF6F6757EE, fingerprint 7959 6371 24CE 093A D501
# D47A 2C4D 4AFF 6F67 57EE; https://docs.aws.amazon.com/systems-manager/latest/userguide/install-plugin-linux-verify-signature.html),
# and documents no signature check for the macOS bundle or the Windows installer, so for those the pinned sum is the check.
PLUGIN_VERSION=1.2.896.0
BASE_URL=https://s3.amazonaws.com/session-manager-downloads/plugin/${PLUGIN_VERSION}

fail()
{
	echo "tunnel-install.sh: ERROR - $*" >&2
	exit 1
}

# pinned_sha256 <platform>/<file> - the SHA-256 of that file of PLUGIN_VERSION; nothing for a file that is not pinned
pinned_sha256()
{
	case "$1" in
		mac/sessionmanager-bundle.zip)           echo 66e826fd48a6a6d06ad06b0892805986f7c455295b61974f99cb2a43d29624d7 ;;
		mac_arm64/sessionmanager-bundle.zip)     echo 05c5ef53fb262de2fa1b46cf457890ee4152ec1dd8b2fdd94d028fa9b885ff36 ;;
		ubuntu_64bit/session-manager-plugin.deb) echo 53f51fcc67314a4bf85888a38a3967cd41f8d0f28a60a9469a63acf935ba713e ;;
		ubuntu_arm64/session-manager-plugin.deb) echo 914eeca87b18b55356c58be197080f73742b3ca60d3823f0a45670dc9056aa9c ;;
		linux_64bit/session-manager-plugin.rpm)  echo 89a4a07fcb92169bdd2f07c2531acd11b84857338172e7638964aaa08fd5f0e3 ;;
		linux_arm64/session-manager-plugin.rpm)  echo edb766755393202e1193f8d2578c356a5ce409182e618b302da4e9c253d05895 ;;
		windows/SessionManagerPluginSetup.exe)   echo 116a121ca6a781b7985d0c9fa3c5c9143440acde7822de2e32733665eed30347 ;;
	esac
}

# sha256_of <file> - the file's SHA-256 in hex, with what this system has: sha256sum (Linux, Git Bash), shasum (macOS) or
# openssl; nothing when it has none of them
sha256_of()
{
	local SUM=""
	if command -v sha256sum >/dev/null 2>&1; then
		SUM=$(sha256sum "$1" 2>/dev/null)
	elif command -v shasum >/dev/null 2>&1; then
		SUM=$(shasum -a 256 "$1" 2>/dev/null)
	elif command -v openssl >/dev/null 2>&1; then
		SUM=$(openssl dgst -sha256 -r "$1" 2>/dev/null)
	fi
	# sha256sum starts the line with a backslash for a name with one in it
	SUM=${SUM#\\}
	echo "${SUM%% *}" | tr 'A-F' 'a-f'
}

# run <command...> - show the command when VERBOSE=true, run it unless DRY_RUN=true
run()
{
	[ "${VERBOSE}" == "true" ] && echo "+ $*"
	[ "${DRY_RUN}" == "true" ] && return 0
	"$@"
}

# download <platform>/<file> <dest> - fetch that file of PLUGIN_VERSION from AWS's bucket, failing on an HTTP error, and
# check it against its pinned SHA-256 before anything uses it: a file that differs is deleted and the install stops
download()
{
	local URL=${BASE_URL}/$1 WANT GOT
	WANT=$(pinned_sha256 "$1")
	[ -n "${WANT}" ] || fail "no SHA-256 is pinned for $1 - not downloading it"
	command -v curl >/dev/null 2>&1 || fail "curl is not installed"
	run curl -fsSL --proto '=https' --tlsv1.2 -o "$2" "${URL}" || fail "the download of ${URL} failed"
	[ "${DRY_RUN}" == "true" ] && return 0
	GOT=$(sha256_of "$2")
	if [ -z "${GOT}" ]; then
		rm -f "$2"
		fail "no sha256sum, shasum or openssl here to check ${URL} - not installing it"
	fi
	if [ "${GOT}" != "${WANT}" ]; then
		rm -f "$2"
		fail "${URL} has SHA-256 ${GOT}, not the pinned ${WANT} - not installing it"
	fi
	echo "tunnel-install.sh: SHA-256 checked: $1 of release ${PLUGIN_VERSION} is the pinned file"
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
	download "${DIR}/sessionmanager-bundle.zip" "${WORK}/bundle.zip"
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
		download "${DEB_DIR}/session-manager-plugin.deb" "${WORK}/session-manager-plugin.deb"
		run sudo dpkg -i "${WORK}/session-manager-plugin.deb"
	elif command -v rpm >/dev/null 2>&1; then
		echo "tunnel-install.sh: Linux (${ARCH}, rpm) - installing AWS's .rpm; sudo asks for your password"
		download "${RPM_DIR}/session-manager-plugin.rpm" "${WORK}/session-manager-plugin.rpm"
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
	download windows/SessionManagerPluginSetup.exe "${WORK}/SessionManagerPluginSetup.exe"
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
