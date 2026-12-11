#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Download a variant's pinned revision from Hugging Face to the instance store.
# Run it on every node that serves the model (each node loads its own pipeline stage).
#   ./fetch.sh mistral-large-3-nvfp4
# Each revision goes to its own directory, $MODELS_DIR/.revisions/<model-id>@<revision>. The
# marker file .revision is written only after a complete download, and only then does
# $MODELS_DIR/<model-id> (a symlink, what serve.sh and bench.sh mount) switch to it. A changed
# revision in config/models.json can therefore never serve old or mixed weights.
# shellcheck source=node/env.sh
source "$(dirname "$0")/env.sh"
ID="${1:?usage: fetch.sh <model-id>}"; require_model "$ID"
REPO="$(model_field "$ID" huggingfaceId)"; REV="$(model_field "$ID" revision)"
[[ "$REPO" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || die "huggingfaceId '$REPO' of $ID is not <owner>/<name>"
[[ "$REV" =~ ^[0-9a-f]{40}$ ]] || die "revision of $ID must be a full 40-character commit hash, got '$REV'"
[[ "$(model_field "$ID" gated)" == False ]] || die "$ID is a gated repository; this sample only fetches public ones"
# The allowlist of files to download. An empty or failed lookup must stop here: without
# --include, hf download would fetch the whole repository.
FILES="$(model_field "$ID" files)" || die "cannot read the file list of $ID from config/models.json"
[[ -n "$FILES" ]] || die "$ID has an empty file list in config/models.json"
INCLUDE=(); while IFS= read -r p; do if [[ -n "$p" ]]; then INCLUDE+=(--include "$p"); fi; done <<< "$FILES"
(( ${#INCLUDE[@]} > 0 )) || die "$ID has an empty file list in config/models.json"

LINK="$MODELS_DIR/$ID"
if [[ -e "$LINK" && ! -L "$LINK" ]]; then
  die "$LINK is a directory from an older version of this sample; remove it (rm -rf $LINK) and fetch again"
fi
REVDIR=".revisions/$ID@$REV"          # relative to $MODELS_DIR, so the symlink also resolves in containers
mkdir -p "$MODELS_DIR/$REVDIR"
rm -f "$MODELS_DIR/$REVDIR/.revision"  # no marker until this download has completed
# Large repositories (Mistral Large 3: 282 files) download far faster with more workers and the
# Xet high-performance mode (the image ships hf_xet). Restarts resume.
docker run --rm "${NO_TELEMETRY_ENV[@]}" -e HF_XET_HIGH_PERFORMANCE=1 -v "$MODELS_DIR:/models" \
  --entrypoint hf "$(image)" download "$REPO" --revision "$REV" "${INCLUDE[@]}" --local-dir "/models/$REVDIR" \
  --max-workers "${HF_MAX_WORKERS:-32}"
echo "$REPO@$REV" > "$MODELS_DIR/$REVDIR/.revision"
ln -sfn "$REVDIR" "$LINK"
du -shL "$LINK"
