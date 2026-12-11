#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Copy node/ and config/models.json to /opt/vllm-g6 on every node.
#   ssm     through SSM Run Command (no SSH)
#   direct  with scp to the node's private IP over your VPN or Direct Connect path
# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"
need aws; need tar
export COPYFILE_DISABLE=1  # macOS tar: no ._ AppleDouble files on the nodes
confirm_account   # CONFIRM_ACCOUNT must name the account of your credentials, as in deploy.sh and destroy.sh
stack_access_mode
stack_ssh_user
cd "$ROOT"
NODES="$(stack_nodes)"
[[ "$NODES" =~ ^[1-9][0-9]*$ ]] || die "stack $STACK has no Nodes output; deploy it first"

if [[ "$ACCESS_MODE" == direct ]]; then
  need ssh; need scp
  TARBALL="$(mktemp)"; trap 'rm -f "$TARBALL"' EXIT
  ALL=()
  for g in "${PAYLOAD_GROUPS[@]}"; do
    # shellcheck disable=SC2206  # groups are space-separated globs relative to the repo root
    ALL+=($g)
  done
  tar -C "$ROOT" --exclude=__pycache__ -czf "$TARBALL" "${ALL[@]}"
  for ((i = 0; i < NODES; i++)); do
    IP="$(node_ip "$i")"; DEST="$SSH_USER@$IP"
    ensure_known_host "$i"
    # sshd needs a minute or two after launch. Without a route from your network (or with a key
    # that needs a passphrase and no agent) this gives up after about 6 minutes per node.
    for _ in $(seq 24); do
      ssh "${SSH_OPTS[@]}" -o BatchMode=yes -o ConnectTimeout=5 "$DEST" true 2>/dev/null && break
      sleep 10
    done
    ssh "${SSH_OPTS[@]}" -o BatchMode=yes -o ConnectTimeout=5 "$DEST" true ||
      die "no SSH to node $i ($IP): check the route from your network to the VPC, OPERATOR_CIDR and the key pair"
    REMOTE="$(ssh "${SSH_OPTS[@]}" "$DEST" 'mktemp /tmp/vllm-push.XXXXXX')"
    [[ "$REMOTE" =~ ^/tmp/vllm-push\.[A-Za-z0-9]+$ ]] || die "unexpected temp file name from node $i"
    scp -q "${SSH_OPTS[@]}" "$TARBALL" "$DEST:$REMOTE"
    # shellcheck disable=SC2029  # $REMOTE expands here on purpose (validated above)
    ssh "${SSH_OPTS[@]}" "$DEST" "sudo mkdir -p /opt/vllm-g6 && sudo tar --no-same-owner -xzf $REMOTE -C /opt/vllm-g6 && sudo chmod +x /opt/vllm-g6/node/* && rm -f $REMOTE"
  done
  echo "Pushed to $NODES node(s). Shell: ./scripts/connect.sh shell 0"
  exit 0
fi

need base64
PAYLOADS=()
for g in "${PAYLOAD_GROUPS[@]}"; do
  # shellcheck disable=SC2206  # groups are space-separated globs relative to the repo root
  FILES=($g)
  P="$(tar -C "$ROOT" --exclude=__pycache__ -czf - "${FILES[@]}" | base64 | tr -d '\n')"
  (( ${#P} < 60000 )) || die "payload group '$g' too large for an SSM command"
  PAYLOADS+=("$P")
done
for ((i = 0; i < NODES; i++)); do
  ID="$(node_instance "$i")"
  # The SSM agent needs a few minutes after launch before it accepts commands.
  for _ in $(seq 60); do
    [[ "$(aws ssm describe-instance-information --filters "Key=InstanceIds,Values=$ID" \
      --query 'InstanceInformationList[0].PingStatus' --output text)" == Online ]] && break
    sleep 10
  done
  for PAYLOAD in "${PAYLOADS[@]}"; do
    CID="$(aws ssm send-command --instance-ids "$ID" --document-name AWS-RunShellScript \
      --comment "vllm-g6 push" --output text --query Command.CommandId \
      --parameters "commands=[\"mkdir -p /opt/vllm-g6 && echo $PAYLOAD | base64 -d | tar --no-same-owner -xzf - -C /opt/vllm-g6 && chmod +x /opt/vllm-g6/node/*\"]")"
    # Run Command is asynchronous: wait for the result (the waiter polls for about 100 s).
    aws ssm wait command-executed --command-id "$CID" --instance-id "$ID" ||
      die "push to node $i ($ID) failed: aws ssm get-command-invocation --command-id $CID --instance-id $ID"
  done
done
echo "Pushed to $NODES node(s). Shell: ./scripts/connect.sh shell 0"
