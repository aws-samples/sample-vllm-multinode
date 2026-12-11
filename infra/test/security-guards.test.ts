// Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
// SPDX-License-Identifier: MIT-0
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { App, Stack } from 'aws-cdk-lib';
import { Template } from 'aws-cdk-lib/assertions';
import { GpuNodesStack, type GpuNodesStackProps } from '../lib/gpu-nodes-stack.js';

// Guards for common findings: world-accessible Lambda functions, open ingress, IMDSv1,
// unencrypted volumes, public IPs. A regression here fails before anyone deploys.
// Every guard runs for both access modes; direct mode with the SSH rule is the widest shape.

const MODES: Record<string, Partial<GpuNodesStackProps>> = {
  ssm: { accessMode: 'ssm' },
  direct: { accessMode: 'direct', keyPairName: 'operator', operatorCidr: '10.200.0.0/24' },
};

function stack(extra: Partial<GpuNodesStackProps> = MODES.ssm): Stack {
  const app = new App();
  return new GpuNodesStack(app, 'GpuNodes', {
    env: { account: '111122223333', region: 'eusc-de-east-1' },
    nodes: 2,
    amiId: 'ami-0123456789abcdef0',
    instanceType: 'g6.48xlarge',
    rootVolumeGiB: 300,
    ...extra,
  });
}

type Resources = Record<string, { Type: string; Properties?: Record<string, unknown> }>;
const resources = (s: Stack): Resources => Template.fromStack(s).toJSON().Resources as Resources;
const ofType = (s: Stack, type: string) => Object.values(resources(s)).filter((r) => r.Type === type);

for (const [mode, extra] of Object.entries(MODES)) {
test(`${mode}: no Lambda function URL and no Lambda permission for everyone`, () => {
  const s = stack(extra);
  assert.equal(ofType(s, 'AWS::Lambda::Url').length, 0, 'Lambda function URL');
  for (const p of ofType(s, 'AWS::Lambda::Permission')) {
    assert.notEqual(p.Properties?.Principal, '*', 'Lambda permission for Principal *');
  }
});

test(`${mode}: no ingress from the internet; CIDR ingress only SSH from the operator CIDR`, () => {
  const s = stack(extra);
  const rules = [
    ...ofType(s, 'AWS::EC2::SecurityGroupIngress').map((r) => r.Properties ?? {}),
    ...ofType(s, 'AWS::EC2::SecurityGroup').flatMap(
      (r) => ((r.Properties?.SecurityGroupIngress as Record<string, unknown>[] | undefined) ?? []),
    ),
  ];
  for (const rule of rules) {
    assert.equal(rule.CidrIpv6, undefined, `ingress from CIDR ${String(rule.CidrIpv6)}`);
    if (rule.CidrIp === undefined) continue;
    assert.equal(rule.CidrIp, extra.operatorCidr, `ingress from CIDR ${String(rule.CidrIp)}`);
    assert.deepEqual([rule.IpProtocol, rule.FromPort, rule.ToPort], ['tcp', 22, 22], 'CIDR ingress other than SSH');
  }
});

test(`${mode}: instances use IMDSv2, have no public IP and encrypted volumes`, () => {
  const s = stack(extra);
  const json = JSON.stringify(resources(s));
  assert.ok(!/"AssociatePublicIpAddress":true/.test(json), 'public IP');
  assert.ok(!/"Encrypted":false/.test(json), 'unencrypted volume');
  for (const lt of ofType(s, 'AWS::EC2::LaunchTemplate')) {
    const md = (lt.Properties?.LaunchTemplateData as { MetadataOptions?: { HttpTokens?: string; HttpPutResponseHopLimit?: number } })
      ?.MetadataOptions;
    assert.equal(md?.HttpTokens, 'required', 'IMDSv2 not required');
    const hop = md?.HttpPutResponseHopLimit;
    assert.ok(hop === undefined || hop === 1, `IMDS hop limit ${hop} lets containers reach instance credentials`);
  }
  for (const i of ofType(s, 'AWS::EC2::Instance')) {
    if (i.Properties?.LaunchTemplate) continue; // covered by the launch template check
    assert.fail('instance without a launch template cannot be checked for IMDSv2');
  }
});
}

for (const [mode, extra] of Object.entries(MODES)) {
  test(`${mode}: no subnet assigns public IPs on launch`, () => {
    const subnets = ofType(stack(extra), 'AWS::EC2::Subnet');
    assert.ok(subnets.length >= 2);
    for (const sn of subnets) assert.equal(sn.Properties?.MapPublicIpOnLaunch, false);
  });
}

test('ssm: the node role only gets Session Manager and Run Command actions', () => {
  const s = stack(MODES.ssm);
  const roles = ofType(s, 'AWS::IAM::Role').filter((r) =>
    JSON.stringify(r.Properties?.AssumeRolePolicyDocument).includes('ec2.amazonaws.com'),
  );
  assert.equal(roles.length, 1);
  assert.equal(roles[0].Properties?.ManagedPolicyArns, undefined, 'no managed policies (AmazonSSMManagedInstanceCore allows ssm:GetParameter*)');
  const actions = new Set<string>();
  const policies = (roles[0].Properties?.Policies ?? []) as { PolicyDocument: { Statement: { Effect: string; Action: string | string[] }[] } }[];
  for (const p of policies) {
    for (const st of p.PolicyDocument.Statement) {
      assert.equal(st.Effect, 'Allow');
      const cond = JSON.stringify((st as { Condition?: unknown }).Condition ?? {});
      assert.match(cond, /ec2:SourceInstanceARN/, 'every statement is limited to EC2 instance credentials');
      assert.match(cond, /aws:Ec2InstanceSourceVpc/, 'every statement is limited to credentials delivered into this VPC');
      for (const a of [st.Action].flat()) actions.add(a);
    }
  }
  assert.deepEqual([...actions].sort(), [
    'ec2messages:AcknowledgeMessage',
    'ec2messages:DeleteMessage',
    'ec2messages:FailMessage',
    'ec2messages:GetEndpoint',
    'ec2messages:GetMessages',
    'ec2messages:SendReply',
    'ssm:UpdateInstanceInformation',
    'ssmmessages:CreateControlChannel',
    'ssmmessages:CreateDataChannel',
    'ssmmessages:OpenControlChannel',
    'ssmmessages:OpenDataChannel',
  ]);
  // No other policy may attach to the node role either.
  for (const pol of ofType(s, 'AWS::IAM::Policy')) {
    assert.ok(!JSON.stringify(pol.Properties?.Roles ?? []).includes('NodeRole'), 'no extra policy on the node role');
  }
});

test('direct: no instance role and no instance profile', () => {
  const s = stack(MODES.direct);
  assert.equal(ofType(s, 'AWS::IAM::InstanceProfile').length, 0);
  const ec2Roles = ofType(s, 'AWS::IAM::Role').filter((r) =>
    JSON.stringify(r.Properties?.AssumeRolePolicyDocument).includes('ec2.amazonaws.com'),
  );
  assert.equal(ec2Roles.length, 0);
});
