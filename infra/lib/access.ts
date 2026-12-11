// Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
// SPDX-License-Identifier: MIT-0

/**
 * How the operator reaches the nodes.
 *
 * - `ssm`: AWS Systems Manager. Session Manager for shells and API port forwarding,
 *   Run Command for scripts/push.sh. No inbound rule, no SSH key.
 * - `direct`: for partitions without Session Manager, such as the AWS European Sovereign
 *   Cloud. The operator reaches the private subnet over their own network path (AWS
 *   Site-to-Site VPN, AWS Direct Connect or a transit gateway) and uses SSH with an EC2 key
 *   pair. The only inbound rule is TCP 22 from one private operator CIDR. The nodes get no
 *   instance role.
 */
export type AccessMode = 'ssm' | 'direct';

export const ACCESS_MODES: readonly AccessMode[] = ['ssm', 'direct'];

/** Session Manager is not available in the AWS European Sovereign Cloud (Region prefix eusc-). */
export function defaultAccessMode(region: string | undefined): AccessMode {
  return region?.startsWith('eusc-') ? 'direct' : 'ssm';
}

export function parseAccessMode(value: string | undefined, region: string | undefined): AccessMode {
  if (value === undefined || value === '') return defaultAccessMode(region);
  if ((ACCESS_MODES as readonly string[]).includes(value)) return value as AccessMode;
  throw new Error(`accessMode must be one of ${ACCESS_MODES.join(', ')}, not '${value}'`);
}

/** Address ranges an operator network reached over VPN or Direct Connect uses (RFC 1918, RFC 6598). */
const PRIVATE_RANGES: readonly string[] = ['10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16', '100.64.0.0/10'];

/** The widest operator CIDR the stack accepts for SSH. */
export const OPERATOR_CIDR_MIN_PREFIX = 16;

interface Cidr {
  base: number;
  prefix: number;
}

function parseCidr(cidr: string, what: string): Cidr {
  const m = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})\/(\d{1,2})$/.exec(cidr);
  if (!m) throw new Error(`${what} must be an IPv4 CIDR such as 10.20.0.0/24, not '${cidr}'`);
  const octets = m.slice(1, 5).map(Number);
  const prefix = Number(m[5]);
  if (octets.some((o) => o > 255) || prefix > 32) throw new Error(`${what} '${cidr}' is not a valid IPv4 CIDR`);
  const base = octets.reduce((acc, o) => acc * 256 + o, 0);
  const mask = prefix === 0 ? 0 : (0xffffffff << (32 - prefix)) >>> 0;
  if ((base & ~mask) >>> 0 !== 0) throw new Error(`${what} '${cidr}' has host bits set`);
  return { base, prefix };
}

function contains(outer: Cidr, inner: Cidr): boolean {
  if (inner.prefix < outer.prefix) return false;
  const mask = outer.prefix === 0 ? 0 : (0xffffffff << (32 - outer.prefix)) >>> 0;
  return ((inner.base & mask) >>> 0) === outer.base;
}

function overlaps(a: Cidr, b: Cidr): boolean {
  return contains(a, b) || contains(b, a);
}

function isPrivate(c: Cidr): boolean {
  return PRIVATE_RANGES.some((r) => contains(parseCidr(r, 'range'), c));
}

/**
 * Source CIDR for the SSH ingress rule in direct mode. Refuses anything that would open SSH
 * wider than the operator's own private network: 0.0.0.0/0, public ranges and prefixes
 * shorter than /16.
 */
export function validateOperatorCidr(cidr: string, vpcCidr: string): string {
  const c = parseCidr(cidr, 'operatorCidr');
  if (c.prefix < OPERATOR_CIDR_MIN_PREFIX) {
    throw new Error(`operatorCidr '${cidr}' is wider than /${OPERATOR_CIDR_MIN_PREFIX}; name your VPN or Direct Connect client range`);
  }
  if (!isPrivate(c)) {
    throw new Error(`operatorCidr '${cidr}' is not a private range (${PRIVATE_RANGES.join(', ')}); the nodes have no public IP`);
  }
  if (overlaps(c, parseCidr(vpcCidr, 'vpcCidr'))) {
    throw new Error(`operatorCidr '${cidr}' overlaps the VPC CIDR ${vpcCidr}; routes back to the operator would not work`);
  }
  return cidr;
}

/** VPC CIDR: private, /16 to /19 (the subnets need a /24 and a /20). */
export function validateVpcCidr(cidr: string): string {
  const c = parseCidr(cidr, 'vpcCidr');
  if (c.prefix < 16 || c.prefix > 19) throw new Error(`vpcCidr '${cidr}' must be /16 to /19`);
  if (!isPrivate(c)) throw new Error(`vpcCidr '${cidr}' is not a private range`);
  return cidr;
}

/** EC2 key pair names this sample accepts (a subset of what EC2 allows, safe in shell and context). */
export function validateKeyPairName(name: string): string {
  if (!/^[A-Za-z0-9._-]{1,255}$/.test(name)) {
    throw new Error(`keyPairName '${name}' may only contain letters, digits, '.', '_' and '-'`);
  }
  return name;
}
