#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Shared settings on a GPU node (pushed to /opt/vllm-g6 by scripts/push.sh).
# shellcheck disable=SC2034  # variables are used by the scripts that source this file
set -euo pipefail
BASE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG="$BASE/config/models.json"
DATA="${DATA:-/opt/dlami/nvme}"   # instance store RAID0 (see the user data in infra/lib)
MODELS_DIR="$DATA/models"
RESULTS="$DATA/results"
mkdir -p "$MODELS_DIR" "$RESULTS"
die() { echo "error: $*" >&2; exit 1; }
model_field() { python3 -c 'import json,sys; m=next(x for x in json.load(open(sys.argv[1]))["models"] if x["id"]==sys.argv[2]); v=m[sys.argv[3]]; print("\n".join(v) if isinstance(v,list) else v)' "$CONFIG" "$1" "$2"; }
image() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["defaults"]["vllmImage"])' "$CONFIG"; }
require_model() {
  python3 -c 'import json,sys; sys.exit(0 if any(m["id"]==sys.argv[2] for m in json.load(open(sys.argv[1]))["models"]) else 1)' "$CONFIG" "$1" \
    || die "unknown model '$1' (see config/models.json)"
}

# EFA and NCCL settings for G6 (8 x NVIDIA L4, PCIe, one EFA interface), shared by serve.sh
# and nccl-check.sh. Measured with vllm/vllm-openai:v0.34.0 (the sample now pins v0.35.0) on the Deep Learning Base OSS
# Nvidia Driver GPU AMI (Ubuntu 24.04); checked on 4 x g6.48xlarge with the Amazon Linux 2023 variant as well (NCCL over EFA, serve, verify).
EFA_ENV=(
  # The image ships aws-ofi-nccl as /opt/amazon/ofi-nccl/lib/libnccl-net-ofi.so, but NCCL only
  # loads it when told to. Without these two settings NCCL silently falls back to TCP
  # (NET/Socket) between the hosts. Confirm "NET/OFI Selected provider is efa" and
  # "via NET/Libfabric" in the log (NCCL_DEBUG=INFO below).
  -e NCCL_NET_PLUGIN=ofi
  -e LD_LIBRARY_PATH=/opt/amazon/ofi-nccl/lib:/opt/amazon/efa/lib:/usr/local/nvidia/lib64:/usr/local/cuda/lib64:/usr/local/nvidia/lib
  -e FI_PROVIDER=efa
  # Deliberately NOT set: FI_EFA_USE_DEVICE_RDMA=0, a flag that common EFA examples carry.
  # G6 supports EFA RDMA (not GPUDirect RDMA: GPU buffers are staged through host memory
  # either way). The flag makes libfabric emulate all RMA; NCCL measured the same with and
  # without it, other RDMA users (for example KV-cache transfer) were much slower with it.
  -e NCCL_DEBUG=INFO
)
# Every container from the vLLM image: no usage statistics to stats.vllm.ai (vLLM collects
# them by default, see docs/usage/usage_stats.md in the vLLM repository) and no Hugging Face
# Hub telemetry. The only outbound traffic is then Systems Manager (ssm mode), the image pull
# and the model download.
NO_TELEMETRY_ENV=(-e VLLM_NO_USAGE_STATS=1 -e DO_NOT_TRACK=1 -e HF_HUB_DISABLE_TELEMETRY=1)
# This node's private IPv4 address (the primary interface, the one the stack outputs and
# --master-addr use). vLLM's security guide asks for VLLM_HOST_IP on a specific address,
# because its inter-node traffic is not secured and PyTorch's TCPStore listens on all
# interfaces otherwise. NODE_IP overrides the lookup (tests); else IMDSv2 on the host.
node_private_ip() {
  local ip="${NODE_IP:-}" token
  if [[ -z "$ip" ]]; then
    token="$(curl -sf --max-time 2 -X PUT http://169.254.169.254/latest/api/token \
      -H 'X-aws-ec2-metadata-token-ttl-seconds: 60')" || die "cannot reach the instance metadata service; set NODE_IP"
    ip="$(curl -sf --max-time 2 -H "X-aws-ec2-metadata-token: $token" \
      http://169.254.169.254/latest/meta-data/local-ipv4)" || die "cannot read local-ipv4 from the instance metadata service; set NODE_IP"
  fi
  [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || die "node IP '$ip' is not an IPv4 address"
  printf '%s\n' "$ip"
}
# EFA devices for the container (one per EFA interface).
EFA_DEVICES=(); for d in /dev/infiniband/uverbs*; do if [[ -e "$d" ]]; then EFA_DEVICES+=(--device "$d"); fi; done
