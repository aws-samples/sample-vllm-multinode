# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""NCCL over the fabric, printed by rank 0. Started by nccl-check.sh via torchrun.

1. All-reduce bus bandwidth over all ranks (inside the node: PCIe; across nodes: EFA).
2. GPU-to-GPU point-to-point latency between global rank 0 and the first GPU of the
   last node (across nodes this is the EFA path; G6 has no GPUDirect RDMA, so each
   message is staged through host memory on both sides).
"""
import os
import time

import torch
import torch.distributed as dist

dist.init_process_group("nccl")
rank, world = dist.get_rank(), dist.get_world_size()
local = int(os.environ["LOCAL_RANK"])
per_node = int(os.environ["LOCAL_WORLD_SIZE"])
torch.cuda.set_device(local)

for mib in (1, 16, 64, 256, 1024):
    x = torch.ones(mib * 2**20 // 2, dtype=torch.bfloat16, device="cuda")
    for _ in range(3):
        dist.all_reduce(x)
    torch.cuda.synchronize()
    t = time.perf_counter()
    iters = 10
    for _ in range(iters):
        dist.all_reduce(x)
    torch.cuda.synchronize()
    dt = (time.perf_counter() - t) / iters
    busbw = 2 * (world - 1) / world * x.numel() * x.element_size() / dt / 1e9
    if rank == 0:
        print(f"size {mib:5d} MiB  time {dt * 1e3:8.2f} ms  busbw {busbw:7.2f} GB/s  world {world}")

peer = world - per_node if world > per_node else min(1, world - 1)
if peer > 0 and rank in (0, peer):
    other = peer if rank == 0 else 0
    where = "across nodes (EFA)" if world > per_node else "inside the node (PCIe)"
    for size in (8, 1024, 65536, 1048576):
        buf = torch.ones(max(1, size // 2), dtype=torch.bfloat16, device="cuda")
        def pingpong(n: int) -> float:
            torch.cuda.synchronize()
            t0 = time.perf_counter()
            for _ in range(n):
                if rank == 0:
                    dist.send(buf, other)
                    dist.recv(buf, other)
                else:
                    dist.recv(buf, other)
                    dist.send(buf, other)
            torch.cuda.synchronize()
            return (time.perf_counter() - t0) / n / 2
        pingpong(20)
        one_way = pingpong(200)
        if rank == 0:
            print(f"latency {size:8d} B  one-way {one_way * 1e6:9.1f} us  rank 0 <-> rank {peer} {where}")
dist.barrier()
dist.destroy_process_group()
