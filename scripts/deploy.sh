#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Create N g6 instances with EFA in one cluster placement group, then copy node/ to them.
#   NODES=4 ./scripts/deploy.sh
# Only G6 sizes with EFA (g6.8xlarge to g6.48xlarge); the example model needs 4 x g6.48xlarge.
# CDK_REQUIRE_APPROVAL=never skips the interactive approval of IAM and security group
# changes; only use it after reviewing them (cdk diff), e.g. in a non-interactive run.
#
# Access (see common.sh): ACCESS_MODE=ssm is the default where Session Manager exists.
# In the AWS European Sovereign Cloud the default is ACCESS_MODE=direct, which needs
#   KEY_PAIR=<name>            an EC2 key pair in the Region (aws ec2 import-key-pair)
#   OPERATOR_CIDR=<cidr>       private CIDR of your VPN or Direct Connect client network;
#                              the only inbound rule is SSH (TCP 22) from it
#   VPC_CIDR=<cidr>            optional, default 10.41.0.0/16; must not overlap your network
# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"
need aws; need npm
if [[ "$ACCESS_MODE" == direct ]]; then
  [[ -n "${KEY_PAIR:-}" ]] ||
    die "ACCESS_MODE=direct needs KEY_PAIR, an EC2 key pair in $AWS_REGION (aws ec2 import-key-pair --key-name <name> --public-key-material fileb://<your-key>.pub)"
  [[ -n "${OPERATOR_CIDR:-}" ]] ||
    die "ACCESS_MODE=direct needs OPERATOR_CIDR, the private CIDR of your VPN or Direct Connect client network (/16 or narrower)"
elif [[ -n "${KEY_PAIR:-}${OPERATOR_CIDR:-}" ]]; then
  die "KEY_PAIR and OPERATOR_CIDR are for ACCESS_MODE=direct; ACCESS_MODE=ssm opens no inbound rule"
fi
if [[ "$AWS_REGION" == eusc-* && "$ACCESS_MODE" == ssm ]]; then
  echo "warning: Session Manager is not available in the AWS European Sovereign Cloud at the time of writing;" \
    "push.sh and connect.sh will not reach the nodes. Use ACCESS_MODE=direct." >&2
fi
confirm_account
NODES="${NODES:-1}"
TYPE="${INSTANCE_TYPE:-g6.48xlarge}"
case "$TYPE" in
  g6.8xlarge|g6.12xlarge|g6.16xlarge|g6.24xlarge|g6.48xlarge) ;;
  # Reference runs with NVLink in commercial Regions (not offered in the AWS European Sovereign Cloud).
  p5.48xlarge) [[ "${NODES:-1}" =~ ^[12]$ ]] || die "p5.48xlarge is for reference runs on 1 or 2 nodes" ;;
  p5en.48xlarge) [[ "${NODES:-1}" == 1 ]] || die "p5en.48xlarge is for single-node reference runs (NODES=1)" ;;
  *) die "INSTANCE_TYPE must be a G6 size with EFA, or p5.48xlarge / p5en.48xlarge for a reference run" ;;
esac
[[ "$NODES" =~ ^[1-4]$ ]] || die "NODES must be 1 to 4"
if [[ -n "${AMI_ID:-}" ]]; then
  AMI="$AMI_ID"
  ROOT_DEVICE="$(aws ec2 describe-images --image-ids "$AMI" --query 'Images[0].RootDeviceName' --output text)"
  # Login user of the AMI for direct mode: Ubuntu AMIs use ubuntu, Amazon Linux uses ec2-user.
  case "$(aws ec2 describe-images --image-ids "$AMI" --query 'Images[0].Name' --output text)" in
    *Ubuntu*|*ubuntu*) AMI_USER=ubuntu ;;
    *) AMI_USER="${SSH_USER:-ec2-user}" ;;
  esac
else
  IFS=$'\t' read -r AMI _ AMI_USER ROOT_DEVICE <<< "$("$ROOT/scripts/find-ami.sh" || true)"
fi
[[ "${AMI:-}" == ami-* ]] || die "no Deep Learning Base GPU AMI found; set AMI_ID"
[[ "${ROOT_DEVICE:-}" == /dev/* ]] || die "could not read the root device name of $AMI"
(cd "$ROOT" && npm ci)
# CAPACITY_BLOCK=true with CAPACITY_RESERVATION=cr-... launches into a Capacity Block for ML.
# CAPACITY_RESERVATION=cr-... launches into a targeted On-Demand Capacity Reservation (then
# without the placement group, see infra/lib/gpu-nodes-stack.ts); set AZS to its zone.
# GPU capacity varies per zone. Try the zones that offer the type (or AZS) in order;
# on "insufficient capacity" CloudFormation rolls back and the next zone is tried.
read -r -a ZONES <<< "${AZS:-$(aws ec2 describe-instance-type-offerings --location-type availability-zone \
  --filters Name=instance-type,Values="$TYPE" --query 'InstanceTypeOfferings[].Location' --output text)}"
(( ${#ZONES[@]} > 0 )) || die "$TYPE is not offered in $AWS_REGION"
LOG="$(mktemp)"; trap 'rm -f "$LOG"' EXIT
for AZ in "${ZONES[@]}"; do
  echo "trying $NODES x $TYPE in $AZ"
  if (cd "$ROOT/infra" && npx cdk deploy "$STACK" --require-approval "${CDK_REQUIRE_APPROVAL:-broadening}" \
      -c amiId="$AMI" -c nodes="$NODES" -c instanceType="$TYPE" -c az="$AZ" \
      -c capacityReservationId="${CAPACITY_RESERVATION:-}" -c capacityBlock="${CAPACITY_BLOCK:-false}" \
      -c accessMode="$ACCESS_MODE" -c keyPairName="${KEY_PAIR:-}" -c operatorCidr="${OPERATOR_CIDR:-}" \
      -c vpcCidr="${VPC_CIDR:-}" -c rootDevice="$ROOT_DEVICE" -c sshUser="$AMI_USER") 2>&1 | tee "$LOG"; then
    DEPLOYED=1; break
  fi
  grep -qiE "insufficient.*capacity|sufficient [a-z0-9.]+ capacity" "$LOG" || die "deploy failed for another reason than capacity, see above"
done
[[ -n "${DEPLOYED:-}" ]] || die "no capacity for $NODES x $TYPE in: ${ZONES[*]}"
if [[ "$ACCESS_MODE" == direct ]]; then
  cat <<EOM
Stack deployed (ACCESS_MODE=direct). Before push.sh can reach the nodes, route between your
network ($OPERATOR_CIDR) and the VPC: attach your virtual private gateway or transit gateway
to VPC $(stack_output VpcId) and add a route (or enable route propagation) for
$OPERATOR_CIDR in route table $(stack_output PrivateRouteTableId). See the README, then run:
  ./scripts/push.sh
EOM
  exit 0
fi
"$ROOT/scripts/push.sh"
