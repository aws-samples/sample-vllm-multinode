#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Throughput and latency profiles with vLLM's benchmark client against 127.0.0.1:8000.
#   ./bench.sh <model-id> [profile]   profiles: chat (default), long, agent, table, all
#   table = 2,048 in / 512 out at 1, 8, 32, 64 users, then one 32k prompt
# shellcheck source=node/env.sh
source "$(dirname "$0")/env.sh"
ID="${1:?usage: bench.sh <model-id> [profile]}"; require_model "$ID"; PROFILE="${2:-chat}"
# Endpoint: every profile (the names describe the prompt shape) uses vLLM's random dataset
# (random token ids) and sends it to /v1/completions (--backend openai). On /v1/chat/completions
# the server passes each streamed delta of a model served with --tool-call-parser=mistral through
# the Mistral tool parser. The most likely cause of "Never received a valid chunk to calculate
# TTFT" on the chat endpoint for 32k-token prompts (not confirmed): on random-token input
# Mistral Large 3 produces tool-call-shaped output, and vLLM (v0.34.0 and v0.35.0; fix PR open) drops it for a request
# without tools. The failed requests ran as long as the successful ones, so the
# server generated a full answer; an answer ending at the first token is ruled out. Upstream:
# vLLM issues #55080 and #73520, PR #73579 (pre-v11 Mistral tokenizer format only).
# BENCH_ENDPOINT=chat runs the chat endpoint instead, for comparison.
# Client timeout: vllm bench serve in vLLM v0.34.0 and v0.35.0 (vllm/benchmarks/serve.py) gives
# every request a fixed aiohttp ClientTimeout(total=6 h); a timeout would appear as a Python
# traceback in the request's error, not as the message above.
# --ignore-eos makes every request generate its full output length, as throughput benchmarks
# usually do; --save-detailed keeps each request's error and generated text in the JSON result.
# Failed requests are reported, never retried. The vLLM server log of each run is saved next to
# the result (bench-<model>-<run>.server.log).
# A fresh --seed per run keeps long-prompt TTFTs cold. vLLM's random dataset (v0.34.0 and v0.35.0,
# vllm/benchmarks/datasets/datasets.py) starts request i at an offset that depends only on the seed
# (default 0, --random-range-ratio 0), so runs with the same seed share their prompts' leading tokens
# (table-c1's 2k prompts open table-32k's, agent's 32k prompts open long's 60k), and with prefix
# caching on a later run hits the cache (seen at 100k: with 2 requests the median TTFT was about half
# the cold value). The client's initial test request is not sent (no --ready-check-timeout-sec). The
# seed is kept in the result JSON (--metadata seed=...).
case "${BENCH_ENDPOINT:-completions}" in
  completions) ENDPOINT=(--backend openai --endpoint /v1/completions) ;;
  chat)        ENDPOINT=(--backend openai-chat --endpoint /v1/chat/completions) ;;
  *)           die "BENCH_ENDPOINT must be completions or chat" ;;
esac
run() { # name input output concurrency
  local seed since
  seed="$(printf '%s' "$ID-$1-$(date +%s)" | cksum | cut -d' ' -f1)"
  since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  local cmd=(docker run --rm --network host "${NO_TELEMETRY_ENV[@]}" -v "$MODELS_DIR:/models:ro" -v "$RESULTS:/results"
    --entrypoint vllm "$(image)" bench serve
    "${ENDPOINT[@]}" --base-url http://127.0.0.1:8000
    --model "$ID" --tokenizer "/models/$ID" --dataset-name random
    --random-input-len "$2" --random-output-len "$3" --max-concurrency "$4" --num-prompts "$(( $4 * 4 ))"
    --seed "$seed" --metadata "seed=$seed" "endpoint=${ENDPOINT[3]}"
    --ignore-eos --save-result --save-detailed --result-dir /results --result-filename "bench-$ID-$1.json")
  if [[ -n "${DRY_RUN:-}" ]]; then printf '%s\n' "${cmd[@]}"; return; fi
  local rc=0
  "${cmd[@]}" | tee "$RESULTS/bench-$ID-$1.txt" || rc=$?
  # The server log of the run, also when the client failed.
  docker logs --since "$since" vllm > "$RESULTS/bench-$ID-$1.server.log" 2>&1 ||
    echo "warning: no vLLM server log saved (container vllm not found on this node)" >&2
  return "$rc"
}
case "$PROFILE" in
  chat)  run chat-c1 2048 512 1; run chat-c8 2048 512 8 ;;
  agent) run agent-c4 32768 1024 4 ;;
  long)  run long-c1 60000 512 1 ;;   # 4 requests one after another; input + output must fit --max-model-len (65,536)
  table) for c in 1 8 32 64; do run "table-c$c" 2048 512 "$c"; done; run table-32k 32768 256 1 ;;
  all)   "$0" "$ID" chat; "$0" "$ID" agent; "$0" "$ID" long ;;
  *)     die "profiles: chat, agent, long, table, all" ;;
esac
