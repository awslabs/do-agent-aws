#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0

# Host-side test of tools/backtests/run_backtests.py (run by test.sh): tools/backtests/test_run_backtests.py runs it with
# docker and curl stubbed on PATH and FAILS if a transcript name the agent container chooses reaches a shell on this
# host, or reaches docker as more than one word. Stdlib only, no container, no network.
cd "$(dirname "$0")" || exit 1
exec python3 -I tools/backtests/test_run_backtests.py
