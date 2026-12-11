#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Shell on a node, or forward the leader's vLLM port to 127.0.0.1:8000 on your machine.
#   ./scripts/connect.sh shell [rank]
#   ./scripts/connect.sh api              # then: curl http://127.0.0.1:8000/v1/models
#   ./scripts/connect.sh api 0 8000 8001  # node 0's port 8000 on local port 8001
# The access mode comes from the stack (common.sh):
#   ssm     Systems Manager Session Manager; nothing is opened on the node or in the
#           security group.
#   direct  SSH to the node's private IP over your VPN or Direct Connect path; the API is
#           forwarded with ssh -L. vLLM stays bound to 127.0.0.1 on the node.
# Either way the local end listens on 127.0.0.1 only.
# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"
need aws
stack_access_mode
stack_ssh_user
RANK="${2:-0}"
[[ "$RANK" =~ ^[0-9]+$ ]] || die "rank must be a number"
NODES="$(stack_nodes)"
[[ "$NODES" =~ ^[1-9][0-9]*$ ]] || die "stack $STACK has no Nodes output; deploy it first"
(( RANK < NODES )) || die "rank must be 0 to $(( NODES - 1 ))"
case "${1:-shell}" in
  shell)
    if [[ "$ACCESS_MODE" == direct ]]; then
      need ssh
      ensure_known_host "$RANK"
      exec ssh "${SSH_OPTS[@]}" "$SSH_USER@$(node_ip "$RANK")"
    fi
    exec aws ssm start-session --target "$(node_instance "$RANK")" ;;
  api)
    RPORT="${3:-8000}"; LPORT="${4:-$RPORT}"
    [[ "$RPORT" =~ ^[0-9]+$ && "$LPORT" =~ ^[0-9]+$ ]] || die "ports must be numbers"
    if [[ "$ACCESS_MODE" == direct ]]; then
      need ssh
      ensure_known_host "$RANK"
      echo "Forwarding 127.0.0.1:$LPORT to 127.0.0.1:$RPORT on node $RANK (Ctrl-C to stop)"
      exec ssh "${SSH_OPTS[@]}" -N -o ExitOnForwardFailure=yes \
        -L "127.0.0.1:$LPORT:127.0.0.1:$RPORT" "$SSH_USER@$(node_ip "$RANK")"
    fi
    exec aws ssm start-session --target "$(node_instance "$RANK")" \
      --document-name AWS-StartPortForwardingSession \
      --parameters "{\"portNumber\":[\"$RPORT\"],\"localPortNumber\":[\"$LPORT\"]}" ;;
  *) die "usage: $0 shell [rank] | api [rank] [remote-port] [local-port]" ;;
esac
