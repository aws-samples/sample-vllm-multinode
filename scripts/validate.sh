#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Local checks before a merge. No AWS credentials needed. CI (.github/workflows/ci.yml)
# runs the same build, tests, synth and shellcheck on Linux.
#   ./scripts/validate.sh
set -euo pipefail
# Offline checks: no AWS call uses the Region, so any value satisfies common.sh.
export AWS_REGION="${AWS_REGION:-offline}"
# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"
need npm; need shellcheck; need python3
cd "$ROOT"

echo "== TypeScript, CDK and Python unit tests"
npm run build --silent
npm test --silent

echo "== cdk synth with cdk-nag (AwsSolutions)"
npm run synth --silent

echo "== Shell scripts"
npm run lint:sh --silent
# The scripts in scripts/ run on your machine; macOS ships bash 3.2 as /bin/bash, and a
# script that only parses under bash 4+ breaks there.
if [[ "$(/bin/bash -c 'echo "${BASH_VERSINFO[0]}"' 2>/dev/null)" == 3 ]]; then
  echo "-- bash 3.2 syntax (/bin/bash -n)"
  for f in scripts/*.sh; do /bin/bash -n "$f" || die "$f does not parse under /bin/bash 3.2"; done
else
  echo "-- /bin/bash is not bash 3.x, bash 3.2 syntax check skipped"
fi

echo "All checks passed."
