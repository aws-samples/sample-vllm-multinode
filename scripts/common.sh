#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Shared settings for the scripts that run on your machine.
# shellcheck disable=SC2034  # variables are used by the scripts that source this file
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
: "${AWS_REGION:?set AWS_REGION to a Region that offers g6.48xlarge}"; export AWS_REGION
STACK="VllmMultinode"

die() { echo "error: $*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "$1 is required"; }

# How you reach the nodes (infra/lib/access.ts):
#   ssm     AWS Systems Manager: Session Manager for shells and the API port forwarding,
#           Run Command for push.sh. No inbound rule, no SSH key.
#   direct  SSH over your own private network path to the VPC (AWS Site-to-Site VPN, AWS
#           Direct Connect, transit gateway), with an EC2 key pair. For partitions without
#           Session Manager, such as the AWS European Sovereign Cloud (Region eusc-*).
case "$AWS_REGION" in
  eusc-*) DEFAULT_ACCESS_MODE=direct ;;
  *)      DEFAULT_ACCESS_MODE=ssm ;;
esac
ACCESS_MODE_SET="${ACCESS_MODE:+1}"
ACCESS_MODE="${ACCESS_MODE:-$DEFAULT_ACCESS_MODE}"
[[ "$ACCESS_MODE" == ssm || "$ACCESS_MODE" == direct ]] || die "ACCESS_MODE must be ssm or direct"
# direct mode: login user of the Deep Learning Base AMI (stack output SshUser: ubuntu on the
# Ubuntu AMI, ec2-user on Amazon Linux 2023; SSH_USER overrides it) and an optional private key
# file (otherwise ssh uses your agent and ~/.ssh/config). Host keys are never trusted on first
# contact: ensure_known_host reads each node's public host keys from the EC2 console output
# (cloud-init prints them there) into a known_hosts file of this sample, and ssh/scp run with
# StrictHostKeyChecking=yes against that file only.
SSH_USER_SET="${SSH_USER:+1}"
SSH_USER="${SSH_USER:-ubuntu}"
KNOWN_HOSTS="${KNOWN_HOSTS:-$ROOT/.ssh/known_hosts.$STACK.$AWS_REGION}"
SSH_OPTS=(-o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$KNOWN_HOSTS" -o GlobalKnownHostsFile=/dev/null
  -o ServerAliveInterval=30)
if [[ -n "${SSH_KEY:-}" ]]; then SSH_OPTS+=(-i "$SSH_KEY" -o IdentitiesOnly=yes); fi

# Refuse to act on an account the caller did not name: CONFIRM_ACCOUNT must match the
# credentials. Also pins the account and Region CDK synthesizes for (AZs are baked in).
confirm_account() {
  local account
  account="$(aws sts get-caller-identity --query Account --output text)"
  [[ "${CONFIRM_ACCOUNT:-}" == "$account" ]] ||
    die "credentials are for account $account in $AWS_REGION; set CONFIRM_ACCOUNT=$account to continue"
  export CDK_DEFAULT_ACCOUNT="$account" CDK_DEFAULT_REGION="$AWS_REGION"
}

stack_output() {
  aws cloudformation describe-stacks --stack-name "$STACK" \
    --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text
}
stack_nodes() { stack_output Nodes; }
# The deployed stack decides the access mode; an explicit ACCESS_MODE must agree with it.
stack_access_mode() {
  local deployed
  deployed="$(stack_output AccessMode)"
  [[ "$deployed" == ssm || "$deployed" == direct ]] || deployed=ssm  # stacks from before ACCESS_MODE
  if [[ -n "${ACCESS_MODE_SET:-}" && "$ACCESS_MODE" != "$deployed" ]]; then
    die "ACCESS_MODE=$ACCESS_MODE, but stack $STACK was deployed with $deployed"
  fi
  ACCESS_MODE="$deployed"
}
node_instance() { stack_output "Node${1}Id"; }
node_ip() { stack_output "Node${1}PrivateIp"; }
# Login user from the stack (stacks from before the SshUser output: ubuntu), unless SSH_USER is set.
stack_ssh_user() {
  [[ -n "${SSH_USER_SET:-}" ]] && return 0
  local u
  u="$(stack_output SshUser)"
  [[ "$u" =~ ^[a-z_][a-z0-9_-]*$ ]] && SSH_USER="$u"
  return 0
}

# direct mode: put node <rank>'s host keys from its EC2 console output into $KNOWN_HOSTS,
# replacing any older entry for its IP (a new stack can reuse an address). The console output
# appears a few minutes after launch; this waits up to about 10 minutes.
host_keys_from_console() { # stdin: console output; stdout: "<type> <base64>" per key
  awk '/-----BEGIN SSH HOST KEY KEYS-----/{f=1; next} /-----END SSH HOST KEY KEYS-----/{f=0} f' |
    tr -d '\r' | awk '$1 ~ /^(ssh-ed25519|ecdsa-sha2-nistp(256|384|521)|ssh-rsa)$/ && $2 ~ /^[A-Za-z0-9+\/=]+$/ {print $1, $2}'
}
ensure_known_host() {
  local rank="$1" id ip keys=""
  id="$(node_instance "$rank")"; ip="$(node_ip "$rank")"
  [[ "$id" == i-* && "$ip" =~ ^[0-9.]+$ ]] || die "no instance ID or IP for node $rank in stack $STACK"
  for _ in $(seq 60); do
    keys="$(aws ec2 get-console-output --instance-id "$id" --latest --query Output --output text 2>/dev/null |
      host_keys_from_console || true)"
    [[ -n "$keys" ]] && break
    sleep 10
  done
  [[ -n "$keys" ]] || die "no SSH host keys in the console output of node $rank ($id) yet; try again in a few minutes"
  mkdir -p "$(dirname "$KNOWN_HOSTS")"; chmod 700 "$(dirname "$KNOWN_HOSTS")"
  touch "$KNOWN_HOSTS"; chmod 600 "$KNOWN_HOSTS"
  {
    grep -v "^$ip " "$KNOWN_HOSTS" || true
    while read -r type key; do printf '%s %s %s\n' "$ip" "$type" "$key"; done <<< "$keys"
  } > "$KNOWN_HOSTS.new"
  chmod 600 "$KNOWN_HOSTS.new"; mv "$KNOWN_HOSTS.new" "$KNOWN_HOSTS"
}

# Files that scripts/push.sh copies to the nodes. In ssm mode one Run Command per group (each
# must stay under the 60,000-character limit of an SSM command; push.sh checks it).
PAYLOAD_GROUPS=("node/*.sh" "node/*.py config/models.json")
