// Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
// SPDX-License-Identifier: MIT-0
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { App } from 'aws-cdk-lib';
import { Template } from 'aws-cdk-lib/assertions';
import { GpuNodesStack } from '../lib/gpu-nodes-stack.js';

// Every CloudFormation resource type the stack creates, checked as available in
// eusc-de-east-1 with the AWS regional availability data on 2026-11-26. Adding a type
// here needs the same check first.
const VERIFIED_IN_EUSC_DE_EAST_1 = new Set([
  'AWS::EC2::EIP',
  'AWS::EC2::FlowLog',
  'AWS::EC2::Instance',
  'AWS::EC2::InternetGateway',
  'AWS::EC2::LaunchTemplate',
  'AWS::EC2::NatGateway',
  'AWS::EC2::PlacementGroup',
  'AWS::EC2::Route',
  'AWS::EC2::RouteTable',
  'AWS::EC2::SecurityGroup',
  'AWS::EC2::SecurityGroupEgress',
  'AWS::EC2::SecurityGroupIngress',
  'AWS::EC2::Subnet',
  'AWS::EC2::SubnetRouteTableAssociation',
  'AWS::EC2::VPC',
  'AWS::EC2::VPCGatewayAttachment',
  'AWS::IAM::InstanceProfile',
  'AWS::IAM::Policy',
  'AWS::IAM::Role',
  'AWS::Lambda::Function',
  'AWS::Logs::LogGroup',
  // CDK bookkeeping and the custom resource behind restrictDefaultSecurityGroup (a Lambda).
  'AWS::CDK::Metadata',
  'Custom::VpcRestrictDefaultSG',
]);

for (const accessMode of ['ssm', 'direct'] as const) {
test(`${accessMode}: the stack only creates resource types verified in the AWS European Sovereign Cloud (eusc-de-east-1)`, () => {
  const app = new App();
  const stack = new GpuNodesStack(app, 'GpuNodes', {
    env: { account: '111122223333', region: 'eusc-de-east-1' },
    nodes: 2,
    amiId: 'ami-0123456789abcdef0',
    instanceType: 'g6.48xlarge',
    rootVolumeGiB: 300,
    accessMode,
    ...(accessMode === 'direct' ? { keyPairName: 'operator', operatorCidr: '10.200.0.0/24' } : {}),
  });
  const resources = Template.fromStack(stack).toJSON().Resources as Record<string, { Type: string }>;
  const types = [...new Set(Object.values(resources).map((r) => r.Type))].sort();
  const unverified = types.filter((t) => !VERIFIED_IN_EUSC_DE_EAST_1.has(t));
  assert.deepEqual(unverified, [], `not verified for eusc-de-east-1: ${unverified.join(', ')}`);
});
}
