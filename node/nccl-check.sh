#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# NCCL all-reduce bandwidth and GPU-to-GPU latency inside the node and across nodes
# (torch from the vLLM image, same EFA settings as serve.sh).
#   ./nccl-check.sh                              # single node, all GPUs
#   ./nccl-check.sh <nodes> <rank> <leader-ip>   # run on every node at the same time
# shellcheck source=node/env.sh
source "$(dirname "$0")/env.sh"
NODES="${1:-1}"; RANK="${2:-0}"; LEADER="${3:-127.0.0.1}"
GPUS="$(nvidia-smi -L | wc -l | tr -d ' ')"
LOG="$RESULTS/nccl-${NODES}n-rank${RANK}.log"; STATUS=()
# Inter-node traffic on this node's private address only (see node_private_ip in env.sh).
HOST_IP="$(node_private_ip)" || exit 1
# torchrun's rendezvous (port 29511) and NCCL use host networking; the security group admits
# only the other GPU nodes. --local-addr binds the rendezvous to this node's address.
docker run --rm --gpus all --network host --ipc host --ulimit memlock=-1 --cap-add IPC_LOCK "${EFA_DEVICES[@]}" \
  "${EFA_ENV[@]}" "${NO_TELEMETRY_ENV[@]}" -e "VLLM_HOST_IP=$HOST_IP" -e NCCL_DEBUG_SUBSYS=INIT,NET \
  -v "$BASE/node:/node:ro" --entrypoint torchrun "$(image)" \
  --nnodes="$NODES" --node-rank="$RANK" --nproc-per-node="$GPUS" --local-addr="$HOST_IP" \
  --master-addr="$LEADER" --master-port=29511 /node/nccl_check.py 2>&1 | tee "$LOG" \
  | grep -E 'NET/|Libfabric|Selected provider|P2P|SHM|busbw|size|latency' || STATUS=("${PIPESTATUS[@]}")
# grep finding nothing is fine; a failed test run (docker/torchrun) is not.
(( ${STATUS[0]:-0} == 0 )) || die "NCCL test failed (exit ${STATUS[0]}), see $LOG"
echo "full log: $LOG"
