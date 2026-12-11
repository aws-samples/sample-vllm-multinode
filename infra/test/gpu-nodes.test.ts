// Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
// SPDX-License-Identifier: MIT-0
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { App } from 'aws-cdk-lib';
import { Match, Template } from 'aws-cdk-lib/assertions';
import { GpuNodesStack, type GpuNodesStackProps } from '../lib/gpu-nodes-stack.js';

const env = { account: '111122223333', region: 'eusc-de-east-1' };

function synth(nodes = 2, extra: Partial<GpuNodesStackProps> = {}): Template {
  const app = new App();
  return Template.fromStack(
    new GpuNodesStack(app, 'GpuNodes', {
      env,
      nodes,
      amiId: 'ami-0123456789abcdef0',
      instanceType: 'g6.48xlarge',
      rootVolumeGiB: 300,
      ...extra,
    }),
  );
}

test('one instance per node, all in one cluster placement group', () => {
  const t = synth(4);
  t.resourceCountIs('AWS::EC2::Instance', 4);
  t.hasResourceProperties('AWS::EC2::PlacementGroup', { Strategy: 'cluster' });
  for (const [, i] of Object.entries(t.findResources('AWS::EC2::Instance'))) {
    assert.ok((i as { Properties: Record<string, unknown> }).Properties.PlacementGroupName, 'instance in the placement group');
  }
});

test('EFA interface, no public IP, IMDSv2 only, encrypted root volume', () => {
  synth().hasResourceProperties('AWS::EC2::LaunchTemplate', {
    LaunchTemplateData: {
      NetworkInterfaces: [{ InterfaceType: 'efa', AssociatePublicIpAddress: false, DeviceIndex: 0 }],
      MetadataOptions: { HttpTokens: 'required', HttpPutResponseHopLimit: 1 },
      BlockDeviceMappings: [{ Ebs: { Encrypted: true } }],
    },
  });
});

test('no inbound rule from outside the security group', () => {
  const t = synth();
  for (const [, r] of Object.entries(t.findResources('AWS::EC2::SecurityGroupIngress'))) {
    assert.ok((r as { Properties: Record<string, unknown> }).Properties.SourceSecurityGroupId, 'ingress only from a security group');
  }
  t.resourceCountIs('AWS::EC2::EIP', 1); // the NAT gateway's only
});

test('EFA security group allows all traffic to itself in both directions', () => {
  const t = synth();
  t.hasResourceProperties('AWS::EC2::SecurityGroupIngress', { IpProtocol: '-1', SourceSecurityGroupId: { 'Fn::GetAtt': [Match.anyValue(), 'GroupId'] } });
  t.hasResourceProperties('AWS::EC2::SecurityGroupEgress', { IpProtocol: '-1', DestinationSecurityGroupId: { 'Fn::GetAtt': [Match.anyValue(), 'GroupId'] } });
});

test('capacity reservation: launch template targets it, no placement group', () => {
  const t = synth(2, { availabilityZone: 'eusc-de-east-1a', capacityReservationId: 'cr-0123456789abcdef0' });
  t.resourceCountIs('AWS::EC2::PlacementGroup', 0);
  t.hasResourceProperties('AWS::EC2::LaunchTemplate', {
    LaunchTemplateData: {
      CapacityReservationSpecification: { CapacityReservationTarget: { CapacityReservationId: 'cr-0123456789abcdef0' } },
    },
  });
});

test('without amiId the AMI comes from a typed stack parameter', () => {
  const t = synth(1, { amiId: undefined });
  t.hasParameter('AmiId', { Type: 'AWS::EC2::Image::Id' });
  t.hasResourceProperties('AWS::EC2::LaunchTemplate', { LaunchTemplateData: { ImageId: { Ref: 'AmiId' } } });
});

// ssm mode carries the managed-policy ARN, direct mode the key pair; check both.
for (const extra of [
  { accessMode: 'ssm' },
  { accessMode: 'direct', keyPairName: 'operator', operatorCidr: '10.200.0.0/24' },
] as const) {
  test(`${extra.accessMode}: ARNs are partition-aware (no literal aws partition)`, () => {
    const json = JSON.stringify(synth(2, extra).toJSON());
    assert.ok(!json.includes('arn:aws:'), 'literal arn:aws: found; use the AWS::Partition pseudo parameter');
    assert.match(json, /AWS::Partition/);
  });
}

test('user data puts Docker data on the instance store NVMe before any image pull', () => {
  const lt = Object.values(synth().findResources('AWS::EC2::LaunchTemplate'))[0] as {
    Properties: { LaunchTemplateData: { UserData: { 'Fn::Base64': string } } };
  };
  const userData = lt.Properties.LaunchTemplateData.UserData['Fn::Base64'];
  assert.equal(typeof userData, 'string');
  assert.match(userData, /"data-root"/);
  assert.match(userData, /DOCKER_ROOT="\$NVME\/docker"/);
  assert.match(userData, /vllm-g6-docker-on-nvme \|\| echo "WARNING/);
  // Docker moves only after the instance store is mounted.
  assert.ok(userData.indexOf('mountpoint -q /opt/dlami/nvme') < userData.indexOf('vllm-g6-docker-on-nvme'));
});

test('root device and login user follow the AMI (Ubuntu default, Amazon Linux 2023 by context)', () => {
  const ubuntu = synth(1);
  ubuntu.hasResourceProperties('AWS::EC2::LaunchTemplate', {
    LaunchTemplateData: { BlockDeviceMappings: [{ DeviceName: '/dev/sda1' }] },
  });
  ubuntu.hasOutput('SshUser', { Value: 'ubuntu' });
  const al2023 = synth(1, { rootDevice: '/dev/xvda', sshUser: 'ec2-user' });
  al2023.hasResourceProperties('AWS::EC2::LaunchTemplate', {
    LaunchTemplateData: { BlockDeviceMappings: [{ DeviceName: '/dev/xvda' }] },
  });
  al2023.hasOutput('SshUser', { Value: 'ec2-user' });
  assert.throws(() => synth(1, { rootDevice: 'xvda; rm -rf /' }), /rootDevice must look like/);
  assert.throws(() => synth(1, { sshUser: 'root; id' }), /sshUser is not a valid user name/);
});
