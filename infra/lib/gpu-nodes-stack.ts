// Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
// SPDX-License-Identifier: MIT-0
import {
  Annotations,
  CfnOutput,
  CfnParameter,
  Fn,
  RemovalPolicy,
  Stack,
  type StackProps,
  Tags,
  aws_ec2 as ec2,
  aws_iam as iam,
  aws_logs as logs,
} from 'aws-cdk-lib';
import { NagSuppressions } from 'cdk-nag';
import type { Construct } from 'constructs';
import { readFileSync } from 'node:fs';
import {
  type AccessMode,
  parseAccessMode,
  validateKeyPairName,
  validateOperatorCidr,
  validateVpcCidr,
} from './access.js';

export const DEFAULT_VPC_CIDR = '10.41.0.0/16';

/** Node bootstrap step that moves Docker's data root to the instance store (see the script). */
const DOCKER_ON_NVME = '/usr/local/sbin/vllm-g6-docker-on-nvme';
const dockerOnNvme = readFileSync(new URL('./docker-on-nvme.sh', import.meta.url), 'utf8');

export interface GpuNodesStackProps extends StackProps {
  /** Number of G6 instances: one vLLM node rank per instance (1 to 4). */
  nodes: number;
  /**
   * AMI id of the AWS Deep Learning Base OSS Nvidia Driver GPU AMI in this Region
   * (scripts/find-ami.sh). If unset, the template takes it from the AmiId stack parameter.
   */
  amiId?: string;
  instanceType: string;
  /** Size of the encrypted root volume. Weights and Docker data go to the instance store NVMe, see the user data. */
  rootVolumeGiB: number;
  /** Availability Zone for the nodes (EFA and the cluster placement group are single-AZ). Default: the first one. */
  availabilityZone?: string;
  /**
   * Targeted On-Demand Capacity Reservation to launch into (must be in availabilityZone).
   * A reservation outside a placement group cannot serve placement-group launches, so the
   * nodes then run without the cluster placement group; EFA still works within the zone.
   */
  capacityReservationId?: string;
  /** True when capacityReservationId is a Capacity Block for ML (reference runs on p5 in commercial Regions). */
  capacityBlock?: boolean;
  /**
   * How the operator reaches the nodes (see lib/access.ts). Default: `direct` in the AWS
   * European Sovereign Cloud (Region eusc-*, no Session Manager), `ssm` elsewhere.
   */
  accessMode?: AccessMode;
  /** direct mode: name of an existing EC2 key pair (for example your public key, imported). */
  keyPairName?: string;
  /** Root device name of the AMI: /dev/sda1 on the Ubuntu AMI (default), /dev/xvda on Amazon Linux 2023. */
  rootDevice?: string;
  /** Login user of the AMI for direct mode: ubuntu (default) or ec2-user on Amazon Linux 2023. */
  sshUser?: string;
  /**
   * direct mode: private IPv4 CIDR of the operator network (VPN or Direct Connect client
   * range) that may open SSH (TCP 22) to the nodes. /16 or narrower; no public ranges.
   * Without it the stack has no inbound rule from outside the security group.
   */
  operatorCidr?: string;
  /** VPC CIDR, /16 to /19 (default 10.41.0.0/16). Pick one that does not overlap your network in direct mode. */
  vpcCidr?: string;
}

/**
 * N GPU instances for one vLLM deployment that spans all of them.
 *
 * - N instances in one cluster placement group, one EFA interface each.
 * - Private subnet only, no public IP, no inbound rule except instance-to-instance
 *   traffic inside the security group (required by EFA and vLLM multi-node), plus in
 *   direct mode SSH from the operator CIDR if one is given.
 * - Access: Systems Manager (ssm) or SSH over the operator's private network path
 *   (direct); IMDSv2 only.
 */
export class GpuNodesStack extends Stack {
  constructor(scope: Construct, id: string, props: GpuNodesStackProps) {
    super(scope, id, props);

    const accessMode = parseAccessMode(props.accessMode, props.env?.region);
    const vpcCidr = validateVpcCidr(props.vpcCidr ?? DEFAULT_VPC_CIDR);
    if (accessMode === 'ssm' && (props.keyPairName || props.operatorCidr)) {
      throw new Error('keyPairName and operatorCidr are for accessMode direct; ssm mode needs no key and no inbound rule');
    }
    const keyName = props.keyPairName ? validateKeyPairName(props.keyPairName) : undefined;
    const operatorCidr = props.operatorCidr ? validateOperatorCidr(props.operatorCidr, vpcCidr) : undefined;
    if (accessMode === 'direct' && !keyName) {
      Annotations.of(this).addWarningV2('vllm:directNoKey', 'accessMode direct without keyPairName: nobody can log in to the nodes');
    }
    if (accessMode === 'direct' && !operatorCidr) {
      Annotations.of(this).addWarningV2('vllm:directNoCidr', 'accessMode direct without operatorCidr: no SSH rule, the nodes are not reachable');
    }

    const rootDevice = props.rootDevice ?? '/dev/sda1';
    if (!/^\/dev\/[a-z0-9]+$/.test(rootDevice)) throw new Error(`rootDevice must look like /dev/xvda, got ${rootDevice}`);
    const sshUser = props.sshUser ?? 'ubuntu';
    if (!/^[a-z_][a-z0-9_-]{0,31}$/.test(sshUser)) throw new Error(`sshUser is not a valid user name: ${sshUser}`);

    const amiId =
      props.amiId ??
      new CfnParameter(this, 'AmiId', {
        type: 'AWS::EC2::Image::Id',
        description: 'Deep Learning Base OSS Nvidia Driver GPU AMI (Ubuntu 24.04 or Amazon Linux 2023) in this Region, see scripts/find-ami.sh',
      }).valueAsString;

    const vpc = new ec2.Vpc(this, 'Vpc', {
      ipAddresses: ec2.IpAddresses.cidr(vpcCidr),
      // EFA and the placement group are single-AZ anyway; pick the zone that has capacity.
      ...(props.availabilityZone ? { availabilityZones: [props.availabilityZone] } : { maxAzs: 1 }),
      // The public subnet holds only the NAT gateway; the instances never get a public IP.
      natGateways: 1,
      subnetConfiguration: [
        // NAT gateway only (it gets an Elastic IP); nothing launched here gets a public IP.
        { name: 'public', subnetType: ec2.SubnetType.PUBLIC, cidrMask: 24, mapPublicIpOnLaunch: false },
        { name: 'gpu', subnetType: ec2.SubnetType.PRIVATE_WITH_EGRESS, cidrMask: 20 },
      ],
      restrictDefaultSecurityGroup: true,
    });
    const flowLogs = new logs.LogGroup(this, 'FlowLogs', {
      retention: logs.RetentionDays.ONE_MONTH,
      removalPolicy: RemovalPolicy.DESTROY,
    });
    vpc.addFlowLog('FlowLog', { destination: ec2.FlowLogDestination.toCloudWatchLogs(flowLogs) });

    // EFA needs all traffic allowed between members of the same security group, in and out.
    const sg = new ec2.SecurityGroup(this, 'GpuSg', {
      vpc,
      description: 'GPU nodes: traffic only between members (EFA, NCCL, vLLM multi-node)',
      // Outbound through the NAT gateway (SSM, container image, weights); in direct mode also
      // to every range your VPN, Direct Connect or transit gateway route reaches.
      allowAllOutbound: true,
    });
    // EFA needs self-referencing rules in BOTH directions; the all-IPv4 egress rule does not
    // cover EFA's OS-bypass traffic ("Unreachable remote" from NCCL/libfabric otherwise).
    sg.addIngressRule(sg, ec2.Port.allTraffic(), 'EFA and vLLM between GPU nodes');
    new ec2.CfnSecurityGroupEgress(this, 'GpuSgEfaEgress', {
      groupId: sg.securityGroupId,
      destinationSecurityGroupId: sg.securityGroupId,
      ipProtocol: '-1',
      description: 'EFA and vLLM between GPU nodes',
    });

    // direct mode: SSH from the operator network only. Never from 0.0.0.0/0 (validated above).
    if (operatorCidr) {
      sg.addIngressRule(ec2.Peer.ipv4(operatorCidr), ec2.Port.tcp(22), 'SSH from the operator network (VPN or Direct Connect)');
    }

    // ssm mode: only what Session Manager (shell, port forwarding) and Run Command (push.sh)
    // need: no ssm:GetParameter*, no S3, no other service. The model weights come from Hugging
    // Face. The vLLM, NCCL and benchmark containers use host networking, so they can reach the
    // instance metadata service and this role's credentials: keep the role this small.
    // direct mode: no instance role at all, nothing on the node needs AWS APIs.
    let profile: iam.CfnInstanceProfile | undefined;
    if (accessMode === 'ssm') {
      // Both statements only apply to EC2 role credentials of an instance in this account and
      // Region whose credentials were delivered into this VPC: copied credentials used from
      // anything else (another instance role, another VPC) are denied.
      const nodeOnly = {
        ArnLike: { 'ec2:SourceInstanceARN': `arn:${this.partition}:ec2:${this.region}:${this.account}:instance/*` },
        StringEquals: { 'aws:Ec2InstanceSourceVpc': vpc.vpcId },
      };
      const role = new iam.Role(this, 'NodeRole', {
        assumedBy: new iam.ServicePrincipal('ec2.amazonaws.com'),
        inlinePolicies: {
          SystemsManagerSessionsAndRunCommand: new iam.PolicyDocument({
            statements: [
              new iam.PolicyStatement({
                sid: 'SessionManager',
                // Same actions as the minimal Session Manager instance policy in the
                // AWS Systems Manager User Guide ("Create a custom IAM role for Session Manager").
                actions: [
                  'ssm:UpdateInstanceInformation',
                  'ssmmessages:CreateControlChannel',
                  'ssmmessages:CreateDataChannel',
                  'ssmmessages:OpenControlChannel',
                  'ssmmessages:OpenDataChannel',
                ],
                resources: ['*'],
                conditions: nodeOnly,
              }),
              new iam.PolicyStatement({
                sid: 'RunCommand',
                // The ec2messages actions of AmazonSSMManagedInstanceCore: SSM Agent receives
                // and answers Run Command (AWS-RunShellScript from scripts/push.sh) with them.
                actions: [
                  'ec2messages:AcknowledgeMessage',
                  'ec2messages:DeleteMessage',
                  'ec2messages:FailMessage',
                  'ec2messages:GetEndpoint',
                  'ec2messages:GetMessages',
                  'ec2messages:SendReply',
                ],
                resources: ['*'],
                conditions: nodeOnly,
              }),
            ],
          }),
        },
      });
      NagSuppressions.addResourceSuppressions(role, [
        {
          id: 'AwsSolutions-IAM5',
          reason:
            'Resource "*" as in the minimal Session Manager instance policy of the AWS Systems Manager User Guide: 9 of the 11 ec2messages/ssmmessages actions support no resource types (Service Authorization Reference). Constrained instead by conditions (ec2:SourceInstanceARN in this account and Region, aws:Ec2InstanceSourceVpc = this VPC). Only Session Manager and Run Command message actions, no ssm:GetParameter*, no data access.',
          appliesTo: ['Resource::*'],
        },
      ]);
      profile = new iam.CfnInstanceProfile(this, 'NodeProfile', { roles: [role.roleName] });
    }

    const placement = props.capacityReservationId
      ? undefined
      : new ec2.CfnPlacementGroup(this, 'PlacementGroup', { strategy: 'cluster' });

    const userData = ec2.UserData.forLinux();
    userData.addCommands(
      'set -euo pipefail',
      // Instance store NVMe as one RAID0 at /opt/dlami/nvme, unless the AMI already mounted it.
      'if ! mountpoint -q /opt/dlami/nvme; then',
      '  mapfile -t DISKS < <(lsblk -dpno NAME,MODEL | awk \'/Instance Storage/ {print $1}\')',
      '  if (( ${#DISKS[@]} > 0 )); then',
      // The Amazon Linux 2023 AMI ships without mdadm; install it from the distribution repository.
      '    command -v mdadm >/dev/null || dnf -y -q install mdadm || apt-get -y -q install mdadm',
      '    mdadm --create /dev/md0 --level=0 --force --raid-devices=${#DISKS[@]} "${DISKS[@]}"',
      '    mkfs.xfs -f /dev/md0 && mkdir -p /opt/dlami/nvme && mount /dev/md0 /opt/dlami/nvme',
      '  fi',
      'fi',
      'mkdir -p /opt/dlami/nvme/models /opt/dlami/nvme/results',
      // Docker's data root on the NVMe as well (images are tens of GB), before any image pull.
      // Runs as its own process so a failure only leaves Docker on the root volume.
      `cat > ${DOCKER_ON_NVME} <<'VLLM_G6_EOF'`,
      dockerOnNvme.trimEnd(),
      'VLLM_G6_EOF',
      `chmod 755 ${DOCKER_ON_NVME}`,
      `${DOCKER_ON_NVME} || echo "WARNING: ${DOCKER_ON_NVME} failed; Docker data may be on the root volume" >&2`,
      // The repository's node/ scripts and config/ are copied in by scripts/push.sh
      // (SSM Run Command in ssm mode, SSH in direct mode).
    );

    const template = new ec2.CfnLaunchTemplate(this, 'LaunchTemplate', {
      launchTemplateData: {
        imageId: amiId,
        instanceType: props.instanceType,
        ...(profile ? { iamInstanceProfile: { arn: profile.attrArn } } : {}),
        ...(keyName ? { keyName } : {}),
        // Hop limit 1: containers on the Docker bridge (fetch.sh) cannot reach the instance credentials.
        metadataOptions: { httpTokens: 'required', httpPutResponseHopLimit: 1, httpEndpoint: 'enabled' },
        blockDeviceMappings: [
          {
            deviceName: rootDevice,
            ebs: { volumeSize: props.rootVolumeGiB, volumeType: 'gp3', encrypted: true, deleteOnTermination: true },
          },
        ],
        networkInterfaces: networkInterfaces(props.instanceType, vpc.privateSubnets[0].subnetId, sg.securityGroupId),
        userData: Fn.base64(userData.render()),
        ...(props.capacityReservationId
          ? {
              capacityReservationSpecification: {
                capacityReservationTarget: { capacityReservationId: props.capacityReservationId },
              },
            }
          : {}),
        // A Capacity Block for ML is launched with market type capacity-block plus the reservation target.
        ...(props.capacityBlock ? { instanceMarketOptions: { marketType: 'capacity-block' } } : {}),
        tagSpecifications: [{ resourceType: 'instance', tags: [{ key: 'project', value: 'vllm-multinode' }] }],
      },
    });

    for (let i = 0; i < props.nodes; i++) {
      const instance = new ec2.CfnInstance(this, `Node${i}`, {
        launchTemplate: { launchTemplateId: template.ref, version: template.attrLatestVersionNumber },
        placementGroupName: placement?.ref,
        monitoring: true,
      });
      NagSuppressions.addResourceSuppressions(instance, [
        {
          id: 'AwsSolutions-EC29',
          reason: 'Disposable GPU nodes: destroy.sh must be able to terminate them so they stop billing.',
        },
      ]);
      Tags.of(instance).add('Name', `vllm-g6-${i}`);
      Tags.of(instance).add('vllm-node-rank', String(i));
      new CfnOutput(this, `Node${i}Id`, { value: instance.ref });
      new CfnOutput(this, `Node${i}PrivateIp`, { value: instance.attrPrivateIp });
    }
    new CfnOutput(this, 'Nodes', { value: String(props.nodes) });
    new CfnOutput(this, 'AccessMode', { value: accessMode });
    // Login user of the AMI; connect.sh and push.sh read it in direct mode.
    new CfnOutput(this, 'SshUser', { value: sshUser });
    // direct mode: attach your virtual private gateway or transit gateway to this VPC and
    // route the operator CIDR from this route table (see the README).
    new CfnOutput(this, 'VpcId', { value: vpc.vpcId });
    new CfnOutput(this, 'PrivateRouteTableId', { value: vpc.privateSubnets[0].routeTable.routeTableId });
  }
}

/**
 * Network interfaces per instance type. G6 has one network card: one EFA (with ENA) interface.
 * p5.48xlarge has 32 network cards; the EC2 user guide ("EFA configuration for P5 and P5e
 * instances", use case 1) uses ENA on card 0 device 0, EFA-only on card 0 device 1 and EFA-only
 * on cards 1-31 device 0: up to 3,200 Gbps EFA with one private IP address.
 */
export function networkInterfaces(instanceType: string, subnetId: string, sgId: string) {
  const nic = (networkCardIndex: number, deviceIndex: number, interfaceType: string) => ({
    networkCardIndex, deviceIndex, interfaceType, subnetId, groups: [sgId],
    associatePublicIpAddress: false, deleteOnTermination: true,
  });
  if (instanceType === 'p5.48xlarge') {
    return [nic(0, 0, 'interface'), nic(0, 1, 'efa-only'), ...Array.from({ length: 31 }, (_, i) => nic(i + 1, 0, 'efa-only'))];
  }
  return [nic(0, 0, 'efa')];
}
