#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0

# ./login.sh [public | <registry>] - log this host's docker in to a container registry, for ./push.sh and ./pull.sh:
#   no argument   the Amazon ECR registry that REGISTRY names (.env; set it in .env.local): a registry host
#                 <12-digit account>.dkr.ecr.<region>.amazonaws.com, its FIPS form <account>.dkr.ecr-fips.<region>.amazonaws.com
#                 or a dual-stack one, <account>.dkr-ecr.<region>.on.aws or <account>.dkr-ecr-fips.<region>.on.aws, then the
#                 repository path REGISTRY may carry as the prefix of the image name (team/), with or without the trailing
#                 "/". The registry's token, from aws ecr get-login-password --region <the region in the host name>, goes to
#                 docker login --password-stdin <the host alone> through a pipe: never in an argument, a variable or the
#                 output. An empty REGISTRY, or one that does not start with such a host, is refused before anything runs:
#                 docker login without a host logs in to Docker Hub, which must never receive an ECR token
#   public        Amazon ECR Public (public.ecr.aws), whose token comes from us-east-1
#   <registry>    docker login <registry>: docker itself asks for the user name and the password
# Exit 0 once docker logged in; 1 when REGISTRY is refused or a step fails (the lines above the ERROR line name the
# cause); 2 on a usage error. test-login.sh checks each mode against stubs of aws and docker.

usage()
{
	echo "usage: ./login.sh [public | <registry>] - no argument logs in to the Amazon ECR registry REGISTRY names (.env.local), public to Amazon ECR Public (public.ecr.aws), <registry> with docker login's own prompt"
}
if [ $# -gt 1 ]; then
	usage >&2
	exit 2
fi
case "${1:-}" in
	-h|--help) usage; exit 0 ;;
	-*) echo "login.sh: unknown option '$1'" >&2; usage >&2; exit 2 ;;
esac

# The settings: .env, which reads .env.local itself when that file is there (docs/manual/install.md "Settings"), so a
# checkout without .env.local is no error. Read before the strict mode below: .env is every script's settings file and
# is not written for set -u
[ -f ./.env ] || { echo "login.sh: ERROR - no ./.env here: run ./login.sh from the repository root" >&2; exit 1; }
source ./.env

set -euo pipefail

# An Amazon ECR private registry host (the docker endpoints of docs.aws.amazon.com/general/latest/gr/ecr.html: dkr.ecr,
# dkr.ecr-fips, dkr-ecr and dkr-ecr-fips) and its region, then an optional repository path of the characters ECR allows in
# a repository name, with or without the trailing "/" of an image prefix. Group 1 is the host; the region is group 4
# (amazonaws.com) or group 7 (on.aws)
ECR_REGISTRY_RE='^([0-9]{12}\.(dkr\.ecr(-fips)?\.([a-z]{2}(-[a-z]+)+-[0-9]+)\.amazonaws\.com|dkr-ecr(-fips)?\.([a-z]{2}(-[a-z]+)+-[0-9]+)\.on\.aws))(/[a-z0-9._-]+)*/?$'

case "${1:-}" in
	"")
		if [ -z "${REGISTRY:-}" ]; then
			echo "login.sh: ERROR - REGISTRY is empty (.env's default), so there is no registry to log in to; docker login without one logs in to Docker Hub, which must never receive an ECR token. Set REGISTRY in .env.local to your Amazon ECR registry, <account>.dkr.ecr.<region>.amazonaws.com/ - or run ./login.sh public for Amazon ECR Public, ./login.sh <registry> for another registry" >&2
			exit 1
		fi
		if ! [[ "${REGISTRY}" =~ ${ECR_REGISTRY_RE} ]]; then
			echo "login.sh: ERROR - REGISTRY=${REGISTRY} is not an Amazon ECR registry host (<12-digit account>.dkr.ecr.<region>.amazonaws.com, dkr.ecr-fips, dkr-ecr.<region>.on.aws or dkr-ecr-fips, then an optional repository path), so no ECR token goes to it; for another registry run ./login.sh <registry> (docker asks for its password)" >&2
			exit 1
		fi
		HOST=${BASH_REMATCH[1]}
		REGION=${BASH_REMATCH[4]}${BASH_REMATCH[7]}
		echo "Logging in to ${HOST} (Amazon ECR, ${REGION}) ..."
		aws ecr get-login-password --region "${REGION}" | docker login --username AWS --password-stdin "${HOST}" \
			|| { echo "login.sh: ERROR - the login to ${HOST} failed (the lines above name the cause)" >&2; exit 1; }
		;;
	"public")
		echo "Logging in to public.ecr.aws ..."
		aws ecr-public get-login-password --region us-east-1 | docker login --username AWS --password-stdin public.ecr.aws \
			|| { echo "login.sh: ERROR - the login to public.ecr.aws failed (the lines above name the cause)" >&2; exit 1; }
		;;
	*)
		echo "Logging in to $1 ..."
		docker login "$1" || { echo "login.sh: ERROR - the login to $1 failed (the lines above name the cause)" >&2; exit 1; }
		;;
esac
