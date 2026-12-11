#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Start vLLM for a variant with exactly the arguments from config/models.json.
# The API listens on 127.0.0.1:8000 on the leader only; reach it with scripts/connect.sh api.
#   ./serve.sh <model-id>                        # single node
#   ./serve.sh <model-id> <rank> <leader-ip>     # multi-node: run on every node, rank 0 = leader
#   ./serve.sh stop
# Multi-node uses vLLM's own launcher, no Ray: every node runs the same command with
# --nnodes/--node-rank/--master-addr; ranks > 0 run --headless (engine workers, no API server).
# shellcheck source=node/env.sh
source "$(dirname "$0")/env.sh"
NAME=vllm; PORT="${PORT:-8000}"
[[ "${1:-}" == stop ]] && { docker rm -f "$NAME" 2>/dev/null || true; exit 0; }
ID="${1:?usage: serve.sh <model-id> [rank leader-ip] | stop}"; require_model "$ID"
# The weights on disk must be exactly the configured repository and revision (fetch.sh writes
# the marker only after a complete download of that revision).
WANT="$(model_field "$ID" huggingfaceId)@$(model_field "$ID" revision)"
[[ -f "$MODELS_DIR/$ID/.revision" ]] || die "no complete download of $ID; run fetch.sh $ID first"
HAVE="$(cat "$MODELS_DIR/$ID/.revision")"
[[ "$HAVE" == "$WANT" ]] || die "$MODELS_DIR/$ID holds $HAVE, config/models.json wants $WANT; run fetch.sh $ID"
NODES="$(model_field "$ID" nodes)"; RANK="${2:-0}"; LEADER="${3:-}"
if ! [[ "$RANK" =~ ^[0-9]+$ ]] || (( RANK >= NODES )); then die "rank must be 0 to $((NODES - 1))"; fi
# Effective args (node/model_args.py). SPECULATIVE=auto (model default) | on | off.
# A rejected setting must stop here, before the running container is touched: capture the
# output (set -e does not see the exit status of a process substitution).
OUT="$(python3 "$(dirname "$0")/model_args.py" "$CONFIG" "$ID" ${SPECULATIVE:+"$SPECULATIVE"})" ||
  die "node/model_args.py rejected the configuration of $ID"
[[ -n "$OUT" ]] || die "node/model_args.py returned no vLLM arguments for $ID"
ARGS=(); while IFS= read -r a; do ARGS+=("$a"); done <<< "$OUT"
ARGS=("/models/$ID" "--served-model-name=$ID" "${ARGS[@]}")
# Experiments: DROP_ARGS is a regex of flags to remove, EXTRA_ARGS adds flags.
#   DROP_ARGS='--max-num-seqs' EXTRA_ARGS='--max-num-seqs=32' ./serve.sh ...
if [[ -n "${DROP_ARGS:-}" ]]; then
  KEPT=(); for a in "${ARGS[@]}"; do [[ "$a" =~ ^(${DROP_ARGS})(=|$) ]] || KEPT+=("$a"); done; ARGS=("${KEPT[@]}")
fi
if [[ -n "${EXTRA_ARGS:-}" ]]; then read -r -a EXTRA <<< "$EXTRA_ARGS"; ARGS+=("${EXTRA[@]}"); fi
if (( NODES > 1 )); then
  [[ "$LEADER" =~ ^[0-9.]+$ ]] || die "multi-node variant ($NODES nodes): pass rank and leader IP"
  ARGS+=("--nnodes=$NODES" "--node-rank=$RANK" "--master-addr=$LEADER")
  if (( RANK > 0 )); then ARGS+=("--headless"); fi
fi
# Loopback only: the OpenAI-compatible API has no authentication of its own.
if (( RANK == 0 )); then ARGS+=("--host=127.0.0.1" "--port=$PORT"); fi

# YaRN beyond the native window: vLLM refuses --max-model-len above max_position_embeddings
# unless VLLM_ALLOW_LONG_MAX_MODEL_LEN=1. Set it only when the variant stretches the window
# with --hf-overrides (rope scaling); the example model stays inside its native window.
LONG=(); for a in "${ARGS[@]}"; do if [[ "$a" == --hf-overrides=* ]]; then LONG=(-e VLLM_ALLOW_LONG_MAX_MODEL_LEN=1); fi; done
# Per-model environment from models.json ("env"). On 8 x L4 without NVLink or GPU peer-to-peer
# NCCL's own pick for the small decode all-reduce is TREE/Simple (about 108 us per 8 KB call);
# NCCL_ALGO=Ring NCCL_PROTO=LL,Simple takes about 33 us and lets NCCL keep Simple for large
# (prefill) messages. NCCL_ALGO / NCCL_PROTO in the caller's environment override the model's
# values for A/B runs; "auto" removes them (NCCL's own choice).
ENVOUT="$(python3 -c 'import json,os,sys; m=next(x for x in json.load(open(sys.argv[1]))["models"] if x["id"]==sys.argv[2]); e=dict(m.get("env",{}))
for k in ("NCCL_ALGO","NCCL_PROTO"):
    if os.environ.get(k) == "auto": e.pop(k, None)
    elif os.environ.get(k): e[k]=os.environ[k]
print("\n".join(f"{k}={v}" for k,v in sorted(e.items())))' "$CONFIG" "$ID")" || die "cannot read the environment of $ID from config/models.json"
NCCLENV=(); while IFS='=' read -r k v; do if [[ -n "$k" ]]; then NCCLENV+=(-e "$k=$v"); fi; done <<< "$ENVOUT"
# Inter-node traffic on this node's private address only (see node_private_ip in env.sh).
HOST_IP="$(node_private_ip)" || exit 1
RUNENV=("${NO_TELEMETRY_ENV[@]}" -e "VLLM_HOST_IP=$HOST_IP")
# DRY_RUN=1 prints the vLLM arguments and the per-model environment instead
# of starting it (the ${X[@]+...} form keeps it working with bash 3.2's set -u, e.g. on macOS for the tests).
if [[ -n "${DRY_RUN:-}" ]]; then printf '%s\n' "${ARGS[@]}" ${NCCLENV[@]+"${NCCLENV[@]}"} ${LONG[@]+"${LONG[@]}"} "${RUNENV[@]}"; exit 0; fi
docker rm -f "$NAME" 2>/dev/null || true
# Host networking: NCCL and the vLLM multi-node ports need the node's EFA and IP;
# the security group admits only the other GPU nodes. The API itself binds to 127.0.0.1.
# --ipc host and unlimited memlock: NCCL's shared-memory transport inside the host (no GPU
# peer-to-peer on G6) and EFA memory registration.
docker run -d --name "$NAME" --gpus all --network host --ipc host \
  --ulimit memlock=-1 --ulimit stack=67108864 --cap-add IPC_LOCK "${EFA_DEVICES[@]}" \
  "${EFA_ENV[@]}" "${RUNENV[@]}" -e HF_HUB_OFFLINE=1 -e VLLM_ENGINE_READY_TIMEOUT_S=3600 \
  "${LONG[@]}" "${NCCLENV[@]}" \
  -v "$MODELS_DIR:/models:ro" "$(image)" "${ARGS[@]}"
echo "logs: docker logs -f $NAME"
