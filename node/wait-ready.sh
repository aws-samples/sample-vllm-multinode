#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Wait until the local vLLM (leader, rank 0) answers /health (default 60 minutes) and print the load time.
# shellcheck source=node/env.sh
source "$(dirname "$0")/env.sh"
LIMIT="${1:-3600}"; START=$SECONDS; NAME="${NAME:-vllm}"; PORT="${PORT:-8000}"
until curl -sf "http://127.0.0.1:$PORT/health" >/dev/null; do
  (( SECONDS - START < LIMIT )) || { docker logs --tail 80 "$NAME" 2>&1; die "not ready after ${LIMIT}s ($NAME)"; }
  if ! docker inspect -f '{{.State.Running}}' "$NAME" 2>/dev/null | grep -q true; then
    docker logs --tail 80 "$NAME" 2>&1; die "container $NAME stopped"
  fi
  sleep 10
done
echo "ready after $((SECONDS - START))s"
