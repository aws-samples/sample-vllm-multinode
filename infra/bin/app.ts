#!/usr/bin/env node
// Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
// SPDX-License-Identifier: MIT-0
// CDK app: N Amazon EC2 G6 instances with EFA in one cluster placement group, for one vLLM
// model served across all of them. Works in the AWS European Sovereign Cloud (partition
// aws-eusc, Region eusc-de-east-1) and in commercial Regions that offer g6.48xlarge.
//
//   VllmMultinode   VPC (private subnet + NAT), security group, IAM role, launch template, N instances
//
// Context (pass with -c key=value; scripts/deploy.sh sets them for you):
//   nodes            default 1 (1 to 4)
//   amiId            Deep Learning Base OSS Nvidia Driver GPU AMI (scripts/find-ami.sh).
//                    Without it the template takes the AMI from the AmiId stack parameter.
//   instanceType     default g6.48xlarge
//   az               Availability Zone (EFA and the cluster placement group are single-AZ)
//   capacityReservationId  optional targeted On-Demand Capacity Reservation (cr-...)
//   accessMode       ssm | direct. Default: direct in the AWS European Sovereign Cloud
//                    (Region eusc-*, no Session Manager), ssm elsewhere. See lib/access.ts.
//   keyPairName      direct: existing EC2 key pair for SSH
//   operatorCidr     direct: private operator CIDR allowed to SSH (TCP 22), /16 or narrower
//   vpcCidr          default 10.41.0.0/16
//   rootDevice       root device name of the AMI, default /dev/sda1 (Ubuntu); /dev/xvda on Amazon Linux
//   sshUser          login user of the AMI for direct mode, default ubuntu; ec2-user on Amazon Linux

import { App, Aspects } from 'aws-cdk-lib';
import { AwsSolutionsChecks } from 'cdk-nag';
import { parseAccessMode } from '../lib/access.js';
import { GpuNodesStack } from '../lib/gpu-nodes-stack.js';

const app = new App();
const ctx = (key: string): string | undefined => {
  const v = app.node.tryGetContext(key);
  return v === undefined || v === '' ? undefined : String(v);
};

const env = {
  account: process.env.CDK_DEFAULT_ACCOUNT,
  region: process.env.CDK_DEFAULT_REGION ?? 'eusc-de-east-1',
};

const nodes = Number(ctx('nodes') ?? 1);
if (!Number.isInteger(nodes) || nodes < 1 || nodes > 4) throw new Error('nodes must be 1 to 4');

new GpuNodesStack(app, 'VllmMultinode', {
  env,
  description: 'vLLM across several Amazon EC2 G6 instances: GPU nodes with EFA in one cluster placement group',
  nodes,
  amiId: ctx('amiId'),
  instanceType: ctx('instanceType') ?? 'g6.48xlarge',
  rootVolumeGiB: 300,
  availabilityZone: ctx('az'),
  capacityReservationId: ctx('capacityReservationId'),
  capacityBlock: ctx('capacityBlock') === 'true',
  accessMode: parseAccessMode(ctx('accessMode'), env.region),
  keyPairName: ctx('keyPairName'),
  operatorCidr: ctx('operatorCidr'),
  vpcCidr: ctx('vpcCidr'),
  rootDevice: ctx('rootDevice'),
  sshUser: ctx('sshUser'),
});

Aspects.of(app).add(new AwsSolutionsChecks({ verbose: true }));
