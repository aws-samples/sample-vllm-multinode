// Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
// SPDX-License-Identifier: MIT-0
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { App } from 'aws-cdk-lib';
import { Annotations, Match, Template } from 'aws-cdk-lib/assertions';
import {
  defaultAccessMode,
  parseAccessMode,
  validateKeyPairName,
  validateOperatorCidr,
  validateVpcCidr,
} from '../lib/access.js';
import { GpuNodesStack, type GpuNodesStackProps } from '../lib/gpu-nodes-stack.js';

function stack(region: string, extra: Partial<GpuNodesStackProps> = {}): GpuNodesStack {
  return new GpuNodesStack(new App(), 'GpuNodes', {
    env: { account: '111122223333', region },
    nodes: 2,
    amiId: 'ami-0123456789abcdef0',
    instanceType: 'g6.48xlarge',
    rootVolumeGiB: 300,
    ...extra,
  });
}
const output = (t: Template, key: string) => (t.toJSON().Outputs as Record<string, { Value: unknown }>)[key]?.Value;

test('default access mode follows the partition: direct without Session Manager', () => {
  assert.equal(defaultAccessMode('eusc-de-east-1'), 'direct');
  assert.equal(defaultAccessMode('eu-central-1'), 'ssm');
  assert.equal(defaultAccessMode(undefined), 'ssm');
  assert.equal(parseAccessMode('', 'eusc-de-east-1'), 'direct');
  assert.equal(parseAccessMode('ssm', 'eusc-de-east-1'), 'ssm');
  assert.throws(() => parseAccessMode('ssh', 'eu-central-1'), /accessMode must be one of/);
  assert.equal(output(Template.fromStack(stack('eusc-de-east-1')), 'AccessMode'), 'direct');
  assert.equal(output(Template.fromStack(stack('eu-central-1')), 'AccessMode'), 'ssm');
});

test('operator CIDR: private, /16 or narrower, no overlap with the VPC', () => {
  const vpc = '10.41.0.0/16';
  for (const ok of ['10.200.0.0/24', '172.16.5.0/24', '192.168.1.10/32', '100.64.0.0/16', '10.0.0.0/16']) {
    assert.equal(validateOperatorCidr(ok, vpc), ok);
  }
  for (const [bad, why] of [
    ['0.0.0.0/0', /wider than/],
    ['10.0.0.0/8', /wider than/],
    ['172.16.0.0/12', /wider than/],
    ['203.0.113.0/24', /not a private range/],
    ['8.8.8.8/32', /not a private range/],
    ['10.41.16.0/24', /overlaps the VPC/],
    ['10.0.0.0/15', /wider than/],
    ['10.200.0.1/24', /host bits/],
    ['10.200.0.0', /IPv4 CIDR/],
    ['10.300.0.0/24', /not a valid/],
    ['::/0', /IPv4 CIDR/],
  ] as const) {
    assert.throws(() => validateOperatorCidr(bad, vpc), why, bad);
  }
});

test('VPC CIDR and key pair name validation', () => {
  assert.equal(validateVpcCidr('10.99.0.0/16'), '10.99.0.0/16');
  assert.throws(() => validateVpcCidr('10.99.0.0/20'), /16 to \/19/);
  assert.throws(() => validateVpcCidr('52.0.0.0/16'), /not a private range/);
  assert.equal(validateKeyPairName('my-key_1.pub'), 'my-key_1.pub');
  assert.throws(() => validateKeyPairName('key; rm -rf /'), /may only contain/);
});

test('direct: key pair in the launch template, SSH only from the operator CIDR', () => {
  const t = Template.fromStack(stack('eusc-de-east-1', { keyPairName: 'operator', operatorCidr: '10.200.0.0/24' }));
  t.hasResourceProperties('AWS::EC2::LaunchTemplate', {
    LaunchTemplateData: { KeyName: 'operator', IamInstanceProfile: Match.absent() },
  });
  t.hasResourceProperties('AWS::EC2::SecurityGroup', {
    SecurityGroupIngress: [{ CidrIp: '10.200.0.0/24', IpProtocol: 'tcp', FromPort: 22, ToPort: 22 }],
  });
  assert.ok(output(t, 'PrivateRouteTableId'), 'route table output for the VPN or transit gateway route');
});

test('direct without operator CIDR: no CIDR ingress, a synth warning', () => {
  const s = stack('eusc-de-east-1', { keyPairName: 'operator' });
  const t = Template.fromStack(s);
  for (const sg of Object.values(t.findResources('AWS::EC2::SecurityGroup'))) {
    const ingress = (sg as { Properties: { SecurityGroupIngress?: unknown[] } }).Properties.SecurityGroupIngress ?? [];
    assert.equal(ingress.length, 0, 'CIDR ingress without operatorCidr');
  }
  for (const r of Object.values(t.findResources('AWS::EC2::SecurityGroupIngress'))) {
    assert.ok((r as { Properties: Record<string, unknown> }).Properties.SourceSecurityGroupId, 'ingress only from a security group');
  }
  Annotations.fromStack(s).hasWarning('*', Match.stringLikeRegexp('without operatorCidr'));
});

test('ssm mode refuses direct-only settings', () => {
  assert.throws(() => stack('eu-central-1', { accessMode: 'ssm', operatorCidr: '10.200.0.0/24' }), /for accessMode direct/);
  assert.throws(() => stack('eu-central-1', { accessMode: 'ssm', keyPairName: 'operator' }), /for accessMode direct/);
  const t = Template.fromStack(stack('eu-central-1'));
  t.hasResourceProperties('AWS::EC2::LaunchTemplate', { LaunchTemplateData: { KeyName: Match.absent() } });
});

test('vpcCidr moves the VPC and is validated against the operator CIDR', () => {
  const t = Template.fromStack(stack('eusc-de-east-1', { vpcCidr: '10.99.0.0/16', keyPairName: 'k', operatorCidr: '10.41.0.0/24' }));
  t.hasResourceProperties('AWS::EC2::VPC', { CidrBlock: '10.99.0.0/16' });
  assert.throws(() => stack('eusc-de-east-1', { vpcCidr: '10.99.0.0/16', operatorCidr: '10.99.1.0/24' }), /overlaps/);
});
