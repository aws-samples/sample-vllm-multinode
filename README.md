# Multi-node LLM inference with vLLM on Amazon EC2 G6

Some open-weight large language models need more GPU memory than one `g6.48xlarge` instance
(8 × NVIDIA L4, 24 GB each) offers. This sample shows you how to serve one such model across up
to four `g6.48xlarge` instances with stock [vLLM](https://github.com/vllm-project/vllm). Tensor
parallelism splits each layer over the 8 GPUs inside a host. Pipeline parallelism splits the
layers over the hosts, which talk over Elastic Fabric Adapter (EFA). There is no Kubernetes and
no Ray: every node runs the same `vllm serve` command on the stock vLLM container image. The
example model, Mistral Large 3 with about 403 GB of weights, runs on 4 hosts and 32 GPUs.

> [!NOTE]
> This sample is for educational purposes and is not ready for production use. Work with your
> security and legal teams to meet your organization's security, regulatory and compliance
> requirements before you deploy it. Deploying this sample incurs cost (see [Costs](#costs)).

## What it deploys

![Architecture: four g6.48xlarge nodes in a private subnet, connected over EFA, reached over SSH through the operator's private network path or through Session Manager](docs/architecture.png)

The source of the diagram is [`docs/architecture.svg`](docs/architecture.svg).

- One AWS CDK stack (`VllmMultinode`) in one Availability Zone: a VPC with a private and a
  public subnet, a NAT gateway, VPC flow logs, one security group, an IAM instance role (ssm
  mode), a launch template and 1 to 4 GPU instances in a cluster placement group.
- Each instance has one EFA interface, an encrypted 300 GiB gp3 root volume and the instance
  store NVMe for container images and model weights.
- The example model is [Mistral Large 3 675B Instruct NVFP4](https://huggingface.co/mistralai/Mistral-Large-3-675B-Instruct-2512-NVFP4)
  (Apache-2.0, about 403 GB of weights) on 4 hosts: TP8 inside each host × PP4 across hosts,
  32 GPUs in total.
- Node 0 (the leader) runs the OpenAI-compatible API on `127.0.0.1:8000`. Nodes 1 to 3 run
  with `--headless` (engine workers without an API server). You reach the API through a
  port forward to `127.0.0.1` on your machine: over SSH through your own private network path
  to the VPC (`ACCESS_MODE=direct`, the default in the AWS European Sovereign Cloud), or
  through AWS Systems Manager Session Manager (`ACCESS_MODE=ssm`, the default elsewhere). See
  [Access modes](#access-modes).

The stack is written for the AWS European Sovereign Cloud (partition `aws-eusc`, Region
`eusc-de-east-1`) and for commercial AWS Regions that offer `g6.48xlarge`. We tested it in the
AWS European Sovereign Cloud; all G6 measurements in this README come from
there (see the AWS European Sovereign Cloud notes under [Prerequisites](#prerequisites)).

| Path | Runs on | What it does |
|---|---|---|
| `infra/` | your machine | AWS CDK app (TypeScript) with cdk-nag |
| `scripts/deploy.sh`, `destroy.sh` | your machine | Create or delete the stack; in ssm mode `deploy.sh` then calls `push.sh` |
| `scripts/push.sh` | your machine | Copy `node/` and `config/models.json` to `/opt/vllm-g6` on every node, with `scp` (direct) or SSM Run Command (ssm) |
| `scripts/connect.sh`, `find-ami.sh` | your machine | Shell on a node or API port forwarding (SSH or Session Manager); newest Deep Learning Base GPU AMI (Ubuntu 24.04, or Amazon Linux 2023 where Ubuntu is not offered) |
| `node/check-node.sh`, `fetch.sh` | node | GPU topology and EFA devices; download the pinned model revision |
| `node/nccl-check.sh`, `serve.sh`, `wait-ready.sh`, `bench.sh` | node | NCCL test over EFA, start vLLM, wait for `/health`, benchmark |
| `config/models.json` | both | Model repository, pinned revision, node count, vLLM arguments, NCCL settings, vLLM image |
| `tests/`, `infra/test/`, `.github/workflows/ci.yml` | CI | Python and CDK unit tests, cdk-nag synth, shellcheck; no AWS credentials |

## Prerequisites

- A clone of this repository:
  `git clone https://github.com/aws-samples/sample-vllm-multinode.git && cd sample-vllm-multinode`.
- An AWS account and short-term credentials in your shell, for example from AWS IAM Identity
  Center (`aws sts get-caller-identity` works). `deploy.sh` and `destroy.sh` refuse to run
  unless `CONFIRM_ACCOUNT` matches the account of the credentials.
- AWS CLI v2. Node.js 22 or later and npm. Bash and `tar`.
- For `ACCESS_MODE=direct` (see [Access modes](#access-modes)): OpenSSH (`ssh`, `scp`), an
  EC2 key pair in the Region, and a private network path from your machine to the VPC.
- For `ACCESS_MODE=ssm`: the [Session Manager plugin](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html)
  for the AWS CLI, and `base64`.
- The AWS CDK bootstrapped once in the account and Region:
  `npm ci && (cd infra && npx cdk bootstrap aws://<account-id>/<region>)`.
- **G6 quota.** The Service Quotas quota *Running On-Demand G and VT instances*
  (code `L-DB2E81BA`) counts vCPUs. One `g6.48xlarge` has 192 vCPUs, so four nodes need at
  least 768:

  ```bash
  aws service-quotas get-service-quota --service-code ec2 --quota-code L-DB2E81BA
  aws service-quotas request-service-quota-increase --service-code ec2 --quota-code L-DB2E81BA --desired-value 768
  ```

- **Capacity.** `deploy.sh` tries every Availability Zone that offers `g6.48xlarge` until all
  nodes launch in one zone. If no zone has four free instances, create a targeted On-Demand
  Capacity Reservation and pass it with `CAPACITY_RESERVATION=cr-... AZS=<its zone>`. The stack
  then skips the cluster placement group, because a reservation created outside a placement
  group cannot serve placement-group launches. EFA still works inside the zone.

**AWS European Sovereign Cloud.** Use an account and credentials in the `aws-eusc` partition
and `AWS_REGION=eusc-de-east-1`. Check that `g6.48xlarge` is offered in
your zones with `aws ec2 describe-instance-type-offerings --location-type availability-zone --filters Name=instance-type,Values=g6.48xlarge`.
According to the [Amazon EC2 page of the AWS European Sovereign Cloud User Guide](https://docs.aws.eu/esc/latest/userguide/ec2.html),
Capacity Blocks for ML, Reserved Instances, EC2 Instance Connect and the EC2 Serial Console
are not available in the AWS European Sovereign Cloud at the time of writing. This sample uses
On-Demand Instances. The [Systems Manager page of the same guide](https://docs.aws.eu/esc/latest/userguide/systems-manager.html)
lists Session Manager as not available at the time of writing, so the scripts default to
`ACCESS_MODE=direct` when `AWS_REGION` starts with `eusc-`. All ARNs use the `AWS::Partition`
pseudo parameter, and a unit test checks that no literal `arn:aws:` is left.

## Access modes

The nodes have no public IP in either mode, and the vLLM API listens on `127.0.0.1` on the
leader only. `ACCESS_MODE` selects how you reach them. The scripts pick the default from
`AWS_REGION`; after the deployment they read the mode from the stack output `AccessMode`.

| | `ACCESS_MODE=ssm` | `ACCESS_MODE=direct` |
|---|---|---|
| Default in | Regions with Session Manager | the AWS European Sovereign Cloud (`eusc-*`) |
| Shell (`connect.sh shell`) | Session Manager | `ssh <login user>@<private IP>` (`ec2-user` on Amazon Linux 2023, `ubuntu` on Ubuntu; stack output `SshUser`) |
| API (`connect.sh api`) | Session Manager port forwarding | `ssh -N -L 127.0.0.1:8000:127.0.0.1:8000` |
| Copy scripts (`push.sh`) | SSM Run Command | `scp`, then `tar` with `sudo` on the node |
| Ingress from outside the GPU security group | none | SSH (TCP 22) from `OPERATOR_CIDR` only |
| Instance role | Session Manager and Run Command actions only (inline policy, no `ssm:GetParameter*`) | none |
| Network path | outbound through the NAT gateway | yours: AWS Site-to-Site VPN, AWS Direct Connect or a transit gateway |

**Direct mode** keeps the deployment private: you reach the private subnet over a path you
operate and connect to the sample's VPC, and nothing is exposed to the internet.

- `KEY_PAIR`: an EC2 key pair in the Region. Import your own public key, for example
  `aws ec2 import-key-pair --key-name vllm-operator --public-key-material fileb://~/.ssh/id_ed25519.pub`.
  EC2 Instance Connect is not available in the AWS European Sovereign Cloud (see the EC2 page
  linked above), so the sample uses a key pair. Set `SSH_KEY=<private key file>` if the key is
  not in your SSH agent. The login user comes from the stack output `SshUser` (`ec2-user` on the
  Amazon Linux 2023 AMI that the AWS European Sovereign Cloud offers at the time of writing,
  `ubuntu` on the Ubuntu 24.04 AMI); `SSH_USER` overrides it.
- `OPERATOR_CIDR`: the private IPv4 range your SSH connections come from, for example your VPN
  client pool. The stack refuses `0.0.0.0/0`, public ranges, prefixes wider than `/16` and
  ranges that overlap the VPC. `deploy.sh` requires it in direct mode.
- `VPC_CIDR`: optional, default `10.41.0.0/16`; a private range, `/16` to `/19`. Pick a range
  that does not overlap your network.
- After `deploy.sh`, connect your network to the VPC and route `OPERATOR_CIDR` from the private
  subnet. The stack outputs `VpcId` and `PrivateRouteTableId`. With a virtual private gateway
  for Site-to-Site VPN or Direct Connect (a virtual private gateway attaches to one VPC at a
  time, so use one that is not attached to another VPC):

  ```bash
  aws ec2 attach-vpn-gateway --vpn-gateway-id <vgw-id> --vpc-id <VpcId>
  aws ec2 enable-vgw-route-propagation --gateway-id <vgw-id> --route-table-id <PrivateRouteTableId>
  ```

  With a transit gateway, attach the VPC (subnet of the nodes) and add a route for
  `OPERATOR_CIDR` to the transit gateway in `PrivateRouteTableId`. Then run `./scripts/push.sh`.
  Your side of the VPN or Direct Connect link must route the VPC CIDR back.
- `ssh` and `scp` never trust a host key on first contact. Before connecting, `connect.sh` and
  `push.sh` read the node's public host keys from its EC2 console output (cloud-init prints them
  there, `aws ec2 get-console-output --instance-id <id> --latest`), write them to
  `.ssh/known_hosts.VllmMultinode.<region>` in the repository (ignored by git), and run with
  `StrictHostKeyChecking=yes` against that file only. Your credentials need
  `ec2:GetConsoleOutput`; the console output appears a few minutes after launch.

In the AWS European Sovereign Cloud, [AWS Site-to-Site VPN](https://docs.aws.eu/esc/latest/userguide/vpn.html),
[AWS Direct Connect](https://docs.aws.eu/esc/latest/userguide/directconnect.html) and
[AWS Transit Gateway](https://docs.aws.eu/esc/latest/userguide/transit-gateway.html) are
available with the differences listed on those pages. The Systems Manager page lists Session
Manager, not Run Command, as unavailable; direct mode does not depend on either.

## Deploy

In the AWS European Sovereign Cloud (`ACCESS_MODE=direct`):

```bash
export AWS_REGION=eusc-de-east-1
export CONFIRM_ACCOUNT=<account-id>            # must match your credentials
export KEY_PAIR=<key-pair-name>                # see Access modes
export OPERATOR_CIDR=<private-cidr>            # for example your VPN client pool, /16 or narrower
./scripts/find-ami.sh                          # the AMI deploy.sh will use (override with AMI_ID)
NODES=4 ./scripts/deploy.sh                    # stack, then prints the routing step
# route OPERATOR_CIDR to the VPC (see Access modes), then:
./scripts/push.sh                              # node/ and config/ to every node
```

In a Region with Session Manager (`ACCESS_MODE=ssm`):

```bash
export AWS_REGION=<region>                     # a Region that offers g6.48xlarge
export CONFIRM_ACCOUNT=<account-id>
NODES=4 ./scripts/deploy.sh                    # stack, then node/ and config/ to every node
```

`deploy.sh` runs `cdk deploy --require-approval broadening`, so you confirm the IAM and
security group changes interactively. The stack outputs list the instance IDs and private IPs.
`NODES=1` or `NODES=2` deploys fewer nodes for an NCCL test; the example model needs four.
To change `NODES` on an existing stack, pass the same zone and AMI again, for example
`AZS=<zone> AMI_ID=<ami-id> NODES=4 ./scripts/deploy.sh`; a different zone or a newer AMI
replaces the instances and the weights on their instance store.

On first boot the user data (`infra/lib/docker-on-nvme.sh`) moves Docker's data root, and
containerd's root when Docker uses the containerd image store, to the instance store before
any image pull.

## Use

Open one shell per node, each in its own terminal, and become root:

```bash
./scripts/connect.sh shell 0        # then 1, 2, 3 in the other terminals
sudo -i
cd /opt/vllm-g6/node
./check-node.sh                     # 8 × L4, no GPU peer-to-peer ("NS"), one EFA device
```

Read the leader's private IP on your machine:

```bash
aws cloudformation describe-stacks --stack-name VllmMultinode \
  --query "Stacks[0].Outputs[?OutputKey=='Node0PrivateIp'].OutputValue" --output text
```

On every node `i` (0 to 3), with `LEADER` set to that IP:

```bash
LEADER=<Node0PrivateIp>
./fetch.sh mistral-large-3-nvfp4                       # about 403 GB to /opt/dlami/nvme/models
./nccl-check.sh 4 <i> "$LEADER"                        # start on all four nodes at about the same time
./serve.sh mistral-large-3-nvfp4 <i> "$LEADER"         # rank 0 = leader with the API, 1-3 headless
```

`fetch.sh` downloads the revision pinned in `config/models.json` into its own directory and
writes a `.revision` marker only after the download is complete. `serve.sh` refuses to start
unless that marker matches the configured repository and revision.

On node 0, wait until the model is loaded. In our test run, the first answer came about 24
minutes after a fresh clone, 15 of them for the model download; in direct mode, add the time to
connect your network to the VPC:

```bash
./wait-ready.sh
docker logs -f vllm                 # Ctrl-C to stop following
```

On your machine, forward the API and send a request:

```bash
./scripts/connect.sh api            # keeps running; use a second terminal for curl
curl -s http://127.0.0.1:8000/v1/chat/completions -H 'Content-Type: application/json' -d '{
  "model": "mistral-large-3-nvfp4",
  "messages": [{"role": "user", "content": "Explain pipeline parallelism in two sentences."}],
  "max_tokens": 200}'
```

Stop vLLM with `./serve.sh stop` on every node. `DRY_RUN=1 ./serve.sh mistral-large-3-nvfp4 0 "$LEADER"`
prints the vLLM arguments without starting anything. `DROP_ARGS` (a regular expression of flags
to remove) and `EXTRA_ARGS` change the arguments for a single run.

`config/models.json` also holds reference variants of the same model for NVLink instances
(`p5.48xlarge`, `p5en.48xlarge`) in commercial AWS Regions. Deploy them with
`INSTANCE_TYPE=p5.48xlarge NODES=1` (or `NODES=2` for the `-pp2` variants). For a Capacity
Block for ML, add `CAPACITY_BLOCK=true CAPACITY_RESERVATION=cr-... AZS=<its zone>`.

## Verify

1. **Stack and access.** `aws cloudformation describe-stacks --stack-name VllmMultinode` shows
   `CREATE_COMPLETE`, the `AccessMode` you expect and one `Node<i>PrivateIp` per node.
   `./scripts/connect.sh shell 0` opens a shell.
2. **Nodes.** `./check-node.sh` on every node lists 8 × L4, no GPU peer-to-peer and one EFA
   device. `./nccl-check.sh 4 <i> "$LEADER"` prints the all-reduce bandwidth across all nodes.
3. **NCCL uses EFA.** If NCCL cannot load the EFA plugin, it falls back to TCP sockets without
   an error. On node 0, look for `NET/OFI Selected provider is efa` and channels
   `via NET/Libfabric`:

   ```bash
   docker logs vllm 2>&1 | grep -oE 'NET/OFI Selected provider is [a-z-]+|via NET/(Libfabric|Socket)' | sort | uniq -c
   ```

   Channels `via NET/Socket`, or no `NET/OFI` line, mean the plugin did not load (see
   `NCCL_NET_PLUGIN` under [Known limitations](#known-limitations-and-upstream-issues)) or the
   security group lacks its self-referencing egress rule (libfabric reports "Unreachable remote").
4. **API.** With `./scripts/connect.sh api` running, `curl -s http://127.0.0.1:8000/v1/models`
   on your machine lists `mistral-large-3-nvfp4`.
5. **Not exposed.** The API answers on the leader's loopback only:
   `ss -ltnp | grep 8000` on node 0 shows `127.0.0.1:8000`.

## Benchmark

On node 0, with vLLM running:

```bash
./bench.sh mistral-large-3-nvfp4 chat      # 2,048 in / 512 out at concurrency 1 and 8
./bench.sh mistral-large-3-nvfp4 agent     # 32,768 in / 1,024 out at concurrency 4
./bench.sh mistral-large-3-nvfp4 long      # 60,000 in / 512 out, 4 requests one after another
./bench.sh mistral-large-3-nvfp4 table     # 2,048 in / 512 out at 1, 8, 32, 64 users, then a 32,768-token row (4 requests, 256 out)
```

`bench.sh` runs `vllm bench serve` from the same image with random prompts and `--ignore-eos`
against the completions endpoint (`/v1/completions`); the profile names describe the prompt
shape. `BENCH_ENDPOINT=chat` sends the same prompts to `/v1/chat/completions` instead (see
[Known limitations](#known-limitations-and-upstream-issues) for why that is not the default).
Results (text and JSON with per-request details) and the vLLM server log of each run
(`*.server.log`) go to `/opt/dlami/nvme/results/` on the instance store and are deleted with
the instance, so copy them off first.

## Clean up

```bash
AWS_REGION=<region> CONFIRM_ACCOUNT=<account-id> ./scripts/destroy.sh
aws cloudformation describe-stacks --stack-name VllmMultinode   # expect "does not exist"
```

Replace the placeholders with your own values. This deletes the instances, VPC, NAT gateway,
security group, IAM roles, launch template and the flow-log log group. The log group of the
stack's custom-resource AWS Lambda function (it removes the rules of the VPC's default security
group) stays; find it with
`aws logs describe-log-groups --log-group-name-prefix /aws/lambda/VllmMultinode` and delete it
with `aws logs delete-log-group --log-group-name <name>`. In direct mode, detach your
virtual private gateway or delete the transit gateway attachment first, or the VPC deletion
fails; the EC2 key pair stays. Model weights and results on the instance store are deleted with the instances. Check in
the Amazon EC2 console that no `vllm-g6-*` instance is still running, and cancel any On-Demand
Capacity Reservation you created. The CDK bootstrap stack (`CDKToolkit`) stays; delete it if
you do not use the AWS CDK elsewhere in this account and Region.

## Costs

You pay for the resources while the stack exists, whether vLLM serves requests or not. The
main drivers are:

- **GPU instance hours:** `NODES` × `g6.48xlarge`, billed per second from launch to termination.
  A Capacity Reservation bills for its reserved instances even when none run.
- **NAT gateway:** hourly charge plus data processing. Every node downloads the full model
  repository (about 403 GB) and the vLLM image through it, so four nodes process about 1.6 TB.
- **Amazon EBS:** one 300 GiB gp3 root volume per node.
- **Amazon CloudWatch Logs:** VPC flow logs, kept for one month.
- **Direct mode:** your Site-to-Site VPN, Direct Connect or transit gateway attachment, if you
  create one for this sample.

For the AWS European Sovereign Cloud, see [Amazon EC2 On-Demand pricing](https://www.aws.eu/ec2/pricing/on-demand/)
and [Amazon VPC pricing](https://www.aws.eu/vpc/pricing/) (prices in EUR). For other Regions, see
[Amazon EC2 On-Demand pricing](https://aws.amazon.com/ec2/pricing/on-demand/) and
[Amazon VPC pricing](https://aws.amazon.com/vpc/pricing/). Check the price in your account before
you deploy. Run `./scripts/destroy.sh` as soon as you are done.

## Security

- The instances are in a private subnet and have no public IP address. In ssm mode the only
  route out is the NAT gateway, used for Systems Manager, the vLLM image from Docker Hub and the
  model from Hugging Face. In direct mode the nodes use the NAT gateway for the image and the
  model, and the route to your network is a second way out (see the next item). Every container
  from the vLLM image runs with `VLLM_NO_USAGE_STATS=1`, `DO_NOT_TRACK=1` and
  `HF_HUB_DISABLE_TELEMETRY=1`, so vLLM sends no usage statistics (it does by default) and the
  Hugging Face client no telemetry. If your requirements do not allow downloads from the internet, stage the
  weights and the image in your own storage and registry first; that path is not part of this
  sample.
- The security group accepts inbound traffic only from its own members. Outbound, it allows
  its own members (EFA needs the self-referencing rule in both directions) and all IPv4
  traffic, which leaves the private subnet through the NAT gateway and, in direct mode, through
  your VPN, Direct Connect or transit gateway route. In direct mode the nodes can therefore open
  connections to every range that route reaches, which with route propagation can be more than
  `OPERATOR_CIDR`; restrict this on your side (firewall rules or route filters). In ssm mode the
  security group has no inbound rule for traffic from outside. In direct mode its one extra inbound rule is SSH
  (TCP 22) from `OPERATOR_CIDR`, a private range of `/16` or narrower that the stack validates.
- vLLM's multi-node control traffic between the nodes is not encrypted. The private subnet and
  the self-referencing security group protect it, so do not add other instances to this
  security group. `serve.sh` and `nccl-check.sh` set `VLLM_HOST_IP` (and torchrun's
  `--local-addr`) to the node's private IP, as vLLM's security guide recommends.
- ssm mode: access through Session Manager only, no SSH keys and no inbound rule from outside
  the GPU security group; all traffic is allowed between its members. direct mode: SSH with your
  EC2 key pair (key-based login) over your private network path, and no instance role. The vLLM
  API binds to `127.0.0.1:8000` on the leader in both modes, and both port forwards listen on
  `127.0.0.1` on your machine. The API has no authentication: any local process on the leader,
  and any local process on your machine while `connect.sh api` keeps the tunnel open, can use
  it. Do not bind it to another address or put a load balancer in front of it without adding
  authentication first.
- IMDSv2 is required, with a hop limit of 1, so containers on the Docker bridge cannot read the
  instance credentials. The vLLM, NCCL test and benchmark containers use host networking and can
  reach the instance metadata service and the instance role's credentials. That is why the role
  (ssm mode) has only an inline policy with the Session Manager and Run Command message actions
  (`ssm:UpdateInstanceInformation`, `ssmmessages:*Channel`, `ec2messages:*`): no
  `ssm:GetParameter*`, no access to S3 or any other data. Every statement also requires the
  call to come with EC2 instance credentials of this account and Region
  (`ec2:SourceInstanceARN`) that were delivered into the sample's VPC
  (`aws:Ec2InstanceSourceVpc`). In direct mode there is no role. The
  AWS managed policy `AmazonSSMManagedInstanceCore` is deliberately not used, because it also
  allows `ssm:GetParameter` and `ssm:GetParameters` on every parameter in the account and
  Region.
- The EBS root volumes are encrypted. Model weights live on the instance store, which is
  ephemeral. VPC flow logs go to CloudWatch Logs, and the VPC's default security group has no
  rules.
- cdk-nag (AwsSolutions rules) runs on every synth; each suppression states its reason in the
  code. Unit tests in `infra/test` check both access modes for public IPs, open ingress,
  IMDSv1 and unencrypted volumes; `tests/test_access_mode.py` checks the scripts' SSH and
  Session Manager command lines.

The threat model is in [docs/threat-model.md](docs/threat-model.md). To report a security issue, see [SECURITY.md](SECURITY.md).

## Known limitations and upstream issues

The sample runs the stock `vllm/vllm-openai:v0.35.0` image, pinned by digest, without patches
or plugins. Most of the following limitations come from vLLM or NCCL on GPUs without NVLink,
such as the L4; the last row applies to the chat endpoint on any GPU. Upstream status was
checked on 2026-12-11 against v0.35.0: none of the fixes below is merged. The measurements in
this README were taken with v0.34.0, whose image logs NCCL 2.31.2+cuda13.3 and aws-ofi-nccl
1.22.0. v0.35.0 fixes the vLLM security advisories that affect v0.34.0 (see the
[vLLM security advisories](https://github.com/vllm-project/vllm/security/advisories)).

| Limitation | Affects | What the sample does | Upstream |
|---|---|---|---|
| FP8 KV cache does not start for Mistral Large 3: vLLM's Triton MLA decode kernel needs 102,400 bytes of shared memory for the 576-wide latents, and the L4 has 101,376 (`out of resource: shared memory`). | Mistral Large 3 (MLA models) with FP8 KV on L4 | BF16 KV cache and `--max-model-len=65536`. The [model card](https://huggingface.co/mistralai/Mistral-Large-3-675B-Instruct-2512-NVFP4) reports a performance drop for the NVFP4 weights above 64k context and recommends the FP8 weights there; we did not measure quality above 64k. | PR [#54013](https://github.com/vllm-project/vllm/pull/54013) (open); related [#60173](https://github.com/vllm-project/vllm/pull/60173), [#61068](https://github.com/vllm-project/vllm/pull/61068) |
| Large tensor-parallel all-reduces (2-64 MiB, prefill) are slow, because NCCL stages them through host memory in small steps on GPUs without peer access. This costs speed, not correctness: long-prompt time to first token is higher than it needs to be. | Every model with TP > 1 on G6 | NCCL defaults for large messages | No upstream fix. Related: RFC [#69933](https://github.com/vllm-project/vllm/issues/69933) (small messages on two GPUs) |
| NCCL picks Tree/Simple for the small decode all-reduce on PCIe-only GPUs: about 108 µs per 8 KB call, against about 33 µs with Ring/LL. | Decode latency on G6; no effect with NVLink | `NCCL_ALGO=Ring NCCL_PROTO=LL,Simple` in the model's `env` block. Override per run with `NCCL_ALGO=... NCCL_PROTO=...`, or `auto` for NCCL's own choice. | docs PR [#70871](https://github.com/vllm-project/vllm/pull/70871) (open) |
| MLA prefill can run out of GPU memory and stop the engine on very long prompts at vLLM's default `--gpu-memory-utilization`; we saw it at TP < 8. In a run with FP8 KV cache and a patched MLA kernel (see the first row), Mistral Large 3 at TP8 with a 131,072-token window also failed 100k prompts at the default and ran them at 0.85. | Mistral Large 3 and other MLA models on 24 GB GPUs | `--gpu-memory-utilization=0.85` for headroom | fix PR [#70933](https://github.com/vllm-project/vllm/pull/70933) (open) |
| The image ships the aws-ofi-nccl plugin as `libnccl-net-ofi.so`, but NCCL looks for `libnccl-net.so`, so it falls back to TCP without an error. | Every multi-node run on EFA | `NCCL_NET_PLUGIN=ofi` and `LD_LIBRARY_PATH=/opt/amazon/ofi-nccl/lib:/opt/amazon/efa/lib:...` in `node/env.sh` | no upstream issue yet |
| With `--enable-auto-tool-choice --tool-call-parser=mistral`, the chat endpoint passes every streamed delta through the Mistral tool parser. We saw `vllm bench serve` report "Never received a valid chunk to calculate TTFT" for 32,768-token random prompts on this endpoint, although the server generated a full answer. The most likely cause, not confirmed, is that the model produces tool-call-shaped output and vLLM drops it for a request without tools; a chat request without tools could then get an empty answer the same way. | Mistral models on `/v1/chat/completions` with the Mistral tool parser | Keeps the tool parser in `serve.sh`, because chat clients with tools need it. `bench.sh` sends its random prompts to `/v1/completions`, which runs no tool parser. | Issues [#73520](https://github.com/vllm-project/vllm/issues/73520) and [#55080](https://github.com/vllm-project/vllm/issues/55080) (open); fix PR [#73579](https://github.com/vllm-project/vllm/pull/73579) (open, covers the pre-v11 Mistral tokenizer format only) |

Other settings in `node/env.sh` and `node/serve.sh`:

- `FI_PROVIDER=efa` selects the EFA libfabric provider.
- `FI_EFA_USE_DEVICE_RDMA=0` is deliberately not set. Many EFA examples set it, but G6 supports
  EFA RDMA (not GPUDirect RDMA), and NCCL measured the same with and without it. A unit test
  keeps it out.
- `VLLM_ALLOW_LONG_MAX_MODEL_LEN=1` is set only when a variant stretches its context window with
  `--hf-overrides`. The example model stays inside its native window.

Other limits of the design:

- G6 has no GPU peer-to-peer and no GPUDirect RDMA. Tensor parallelism inside a host goes
  through host memory on every all-reduce. Pipeline parallelism across hosts adds comparatively
  little on top.
- One EFA interface per instance (100 Gbit/s on `g6.48xlarge`).
- All nodes must be up for the model to serve. If one instance fails, stop vLLM on all nodes and
  start it again.
- Do not stop or reboot the instances. A stop erases the instance store (weights, images,
  results). The user data that sets up the instance store and Docker's data root runs on first
  boot only, and the sample does not test a reboot. Run `destroy.sh` and deploy again instead.

## What this sample leaves out

- **Kubernetes.** The sample runs on plain Amazon EC2 instances; it does not cover Amazon EKS.
- **Patches and plugins for vLLM.** FP8 KV cache and context windows above 64k for Mistral
  Large 3 on L4 wait for the upstream fixes listed above.
- **A public or authenticated endpoint.** There is no load balancer, authentication or
  rate limiting. The API has no authentication: any local process on the leader, or on your
  machine while the tunnel is open, can use it.
- **Private model staging.** Weights come from Hugging Face at run time, not from your own
  storage.
- **Automatic recovery and scaling.** No health-based replacement of failed nodes and no
  autoscaling.
- **Prefill/decode disaggregation.**

## Develop and test

```bash
npm ci
npm test                          # CDK unit tests and Python tests (serve.sh and bench.sh dry runs, model_args.py, docker-on-nvme.sh, access modes)
npm run synth                     # synthesizes VllmMultinode in both access modes with cdk-nag; needs no AWS access
npm run lint:sh                   # shellcheck
```

CI (`.github/workflows/ci.yml`) runs the same checks and `npm audit` on every pull request,
without AWS credentials.

Without `-c amiId=...` the synthesized template takes the AMI from a stack parameter `AmiId`.
`deploy.sh` always passes the AMI as context.

## License

This sample is licensed under the MIT-0 License. See [LICENSE](LICENSE).

**Author:** Michel Bosch<br>
**Reviewer:** Ben Freiberg, Ivo Kammerath

The model weights and the container image are not part of this repository; both are
downloaded at run time. Review their licenses before you use them:

- **Model:** Mistral Large 3 is published by Mistral AI under the Apache-2.0 license.
- **Container image:** `vllm/vllm-openai` is published by the vLLM project. vLLM itself is
  Apache-2.0, but the image contains more than vLLM. It is built on
  `nvidia/cuda:<version>-base-ubuntu24.04`, so it carries the NVIDIA CUDA components under
  NVIDIA's license terms (the
  [NVIDIA Deep Learning Container License](https://developer.nvidia.com/ngc/nvidia-deep-learning-container-license)
  for the CUDA images, and NVIDIA's proprietary license for libraries such as NCCL), Ubuntu
  packages under their own licenses (many GPL and LGPL), and Python packages under a range of
  open-source licenses.

See [CONTRIBUTING](CONTRIBUTING.md) for how to contribute and [SECURITY.md](SECURITY.md) for how to report a security issue.
