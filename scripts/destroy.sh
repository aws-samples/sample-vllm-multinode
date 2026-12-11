#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Terminate the GPU instances and remove the stack (VPC, NAT gateway, roles, logs).
# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"
need aws; need npm
confirm_account
# CONFIRM_ACCOUNT (confirm_account above) is the confirmation; cdk refuses without a TTY otherwise.
(cd "$ROOT/infra" && npx cdk destroy "$STACK" --force -c amiId=unused)
