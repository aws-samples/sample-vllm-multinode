#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Print the newest AWS Deep Learning Base OSS Nvidia Driver GPU AMI in the Region as
#   <ami-id> <tab> <name> <tab> <login user> <tab> <root device>
# It ships the NVIDIA driver, Docker, the NVIDIA container toolkit and the EFA software.
# Ubuntu 24.04 is preferred. Where the Region offers only the Amazon Linux 2023 variant (the
# AWS European Sovereign Cloud at the time of writing), that one is used.
# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"
need aws
newest() {
  aws ec2 describe-images --owners amazon \
    --filters "Name=name,Values=Deep Learning Base OSS Nvidia Driver GPU AMI ($1)*" 'Name=state,Values=available' \
    --query 'sort_by(Images,&CreationDate)[-1].[ImageId,Name,RootDeviceName]' --output text
}
for variant in "Ubuntu 24.04:ubuntu" "Amazon Linux 2023:ec2-user"; do
  read -r id rest <<< "$(newest "${variant%%:*}")"
  if [[ "$id" == ami-* ]]; then
    name="${rest%$'\t'*}"; root="${rest##*$'\t'}"
    printf '%s\t%s\t%s\t%s\n' "$id" "$name" "${variant##*:}" "$root"
    exit 0
  fi
done
exit 1
