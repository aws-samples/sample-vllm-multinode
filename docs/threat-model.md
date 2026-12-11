# Threat model: sample-vllm-multinode

Scope: this repository, its two access modes (`ssm`, `direct`) and what it starts at run
time. The sample serves one open-weight model (Mistral Large 3 675B, Apache-2.0) across up to
four Amazon EC2 `g6.48xlarge` instances with the stock `vllm/vllm-openai:v0.35.0` image,
pinned by digest. It is an educational sample for a single operator in their own account. It
is not a multi-tenant or production service and processes no customer data of its own.

Out of scope: authentication or a public endpoint in front of the API (the sample has none,
see T1), model quality and safety (the reader evaluates the model), and the reader's own
network path into the VPC in direct mode (VPN, AWS Direct Connect, transit gateway).

## Components

| Component | Where | Notes |
|---|---|---|
| Operator machine | Reader's laptop or jump host | Runs `scripts/*.sh` with the reader's AWS credentials |
| CDK stack `VllmMultinode` | Reader's account, one Region, one AZ | VPC, private subnet (nodes), public subnet (NAT gateway only), security group, launch template, 1-4 instances, flow logs |
| GPU nodes | Private subnet, cluster placement group | No public IP. Docker, the vLLM container (host network), EFA |
| Instance role | ssm mode only | Inline policy: `ssm:UpdateInstanceInformation`, `ssmmessages:*Channel` (4), `ec2messages:*` (6), conditioned on instance credentials delivered into this VPC. No `ssm:GetParameter*`, no data access. No role in direct mode |
| vLLM API | Leader, `127.0.0.1:8000` | OpenAI-compatible, no authentication |
| External sources | Docker Hub, Hugging Face | Image by sha256 digest; model by 40-character commit hash |

## Data flows and trust boundaries

| # | Flow | Path | Controls |
|---|---|---|---|
| F1 | Operator → node shell (ssm) | Session Manager | IAM-authenticated, TLS; no inbound rule; `CONFIRM_ACCOUNT` guard in every script |
| F2 | Operator → node shell (direct) | SSH over the reader's private path (VPN, Direct Connect, TGW) to the private IP | Inbound TCP 22 only from `OPERATOR_CIDR` (private, `/16` or narrower, validated by the stack); EC2 key pair; host keys pinned from the EC2 console output, `StrictHostKeyChecking=yes` |
| F3 | Operator → API | `connect.sh api`: Session Manager port forwarding (ssm) or `ssh -L` (direct) | Both ends on `127.0.0.1`; vLLM bound to `127.0.0.1` on the leader |
| F4 | Operator → nodes, files | `push.sh`: SSM Run Command (ssm) or `scp` + `tar` (direct) | Same as F1/F2; payload is `node/` and `config/models.json` from the repository |
| F5 | Node ↔ node | NCCL over EFA, vLLM multi-node control (TCPStore, ZMQ), torchrun rendezvous | Security group admits only its own members; private subnet; `VLLM_HOST_IP` and torchrun `--local-addr` on the private IP. Not encrypted (T6) |
| F6 | Node → Docker Hub | NAT gateway | Image pinned by sha256 digest |
| F7 | Node → Hugging Face | NAT gateway | Commit hash pinned; file allowlist; per-revision directory and marker (T5) |
| F8 | Node → Systems Manager (ssm) | NAT gateway | Scoped instance role |
| F9 | Container → instance metadata | Host network, IMDSv2 | Hop limit 1 blocks bridge containers; host-network containers can reach IMDS (T3) |

Trust boundaries: B1 operator machine ↔ AWS account (IAM), B2 operator network ↔ VPC
(direct mode), B3 private subnet ↔ internet (NAT, outbound only), B4 container ↔ instance.

## Threats and mitigations (STRIDE)

| ID | STRIDE | Threat | Mitigation | Residual risk |
|---|---|---|---|---|
| T1 | S, E | Someone calls the unauthenticated API | No public IP; API on `127.0.0.1`; no ingress from outside the security group except SSH from `OPERATOR_CIDR` in direct mode; forwards bind `127.0.0.1` | Any local process on the leader, or on the operator machine while the tunnel is open, can call the API. Stated in the README |
| T2 | S | Man in the middle on the first SSH connection (direct) | Host keys read from `ec2:GetConsoleOutput` into a sample-specific known_hosts file; `StrictHostKeyChecking=yes`; old entries for a reused IP replaced | Trusts the EC2 API and cloud-init's console output |
| T3 | I, E | A container (vLLM, NCCL test, benchmark client use host networking) reads the instance role credentials | ssm mode: role scoped to the Session Manager and Run Command message actions, no `ssm:GetParameter*`, no data; every statement conditioned on `ec2:SourceInstanceARN` (this account and Region) and `aws:Ec2InstanceSourceVpc` (this VPC); direct mode: no role | Credentials could be used to register with SSM as this instance; no data access |
| T4 | T | Tampered container image | Image pinned by sha256 digest; Trivy scan attached; v0.35.0 fixes the vLLM advisories that affect v0.34.0 | Upstream OS packages carry unfixed CVEs (mostly `linux-libc-dev` kernel headers, not executed); reader re-scans when updating |
| T5 | T | Tampered, changed or partial model weights | Commit hash, not a branch; file allowlist; each revision in its own directory; `.revision` written only after a complete download; `serve.sh` refuses a marker that does not match `huggingfaceId@revision` | Trusts Hugging Face and the publisher for the content of that commit |
| T6 | I, T | Sniffing or injection on node-to-node traffic | Private subnet; security group self-reference only; no other instance may join the group (README); `VLLM_HOST_IP` | Traffic is not encrypted at the application layer |
| T7 | I | Telemetry leaves the account | `VLLM_NO_USAGE_STATS=1`, `DO_NOT_TRACK=1`, `HF_HUB_DISABLE_TELEMETRY=1` on every container | None known |
| T8 | I | Prompts and outputs persisted | vLLM request logging is not enabled; results and weights on the instance store, gone with the instance | Benchmark results include generated text until teardown |
| T9 | I | Data at rest on the root volume | EBS root volume encrypted | AWS managed key |
| T10 | E | Lateral movement from a compromised node | No SSH keys in ssm mode; scoped role (ssm) or no role (direct) | All nodes share one group (EFA needs it) |
| T11 | R | Unattributed admin actions | CloudTrail for Session Manager, Run Command and EC2 APIs; VPC flow logs (30 days) | SSH sessions in direct mode are not logged by the sample |
| T12 | T | Scripts run against the wrong account | `CONFIRM_ACCOUNT` must match the caller in `deploy.sh`, `destroy.sh` and `push.sh` | — |
| T13 | T | A rejected configuration starts vLLM without its limits, or downloads a whole repository | `serve.sh` and `fetch.sh` check every helper's exit status and stop before Docker; tests cover it | — |
| T14 | T | Docker/containerd config made world-readable | Rewrites keep mode and owner of the original file | — |
| T15 | D | Cost or capacity exhaustion | Cost section and `destroy.sh`; up to 4 nodes | Reader cancels any capacity reservation |
| T16 | — | Generative AI output | Out of scope; reader evaluates the model and adds guardrails for production | — |

## Verification

- `npm test`: CDK assertions (no public IPs, no open ingress, IMDSv2, encrypted volumes, scoped
  role in ssm mode, no role in direct mode, no public-IP subnets) and Python tests (serve.sh,
  fetch.sh, bench.sh, nccl-check.sh, access modes, docker-on-nvme).
- `npm run synth`: cdk-nag AwsSolutions in both access modes.
- `npm run lint:sh`: ShellCheck.
