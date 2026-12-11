#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Hardware facts that decide TP size and EFA use: GPU topology, PCIe P2P, EFA devices;
# plus where Docker keeps its data (the user data moves it to the instance store NVMe).
# shellcheck source=node/env.sh
source "$(dirname "$0")/env.sh"
OUT="$RESULTS/node-$(hostname).txt"
{
  nvidia-smi --query-gpu=index,name,memory.total,memory.reserved,pcie.link.gen.max,pcie.link.width.max --format=csv
  nvidia-smi topo -m
  nvidia-smi topo -p2p r
  fi_info -p efa -t FI_EP_RDM 2>&1 | head -20 || true
  ls -l /dev/infiniband/ 2>&1 || true
  docker info -f 'Docker data root: {{.DockerRootDir}} ({{.Driver}} {{.DriverStatus}})' 2>&1 || true
} | tee "$OUT"
