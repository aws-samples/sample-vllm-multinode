# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""node/nccl-check.sh with stub docker and nvidia-smi on PATH: a failed test run must fail the
script, a run whose log has no matching line must not. No Docker or GPUs.
Run: python3 -m unittest discover -s tests"""
import os
import pathlib
import stat
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
NCCL = ROOT / "node" / "nccl-check.sh"


def run(docker_body, args=()):
    with tempfile.TemporaryDirectory() as tmp:
        bindir = pathlib.Path(tmp) / "bin"
        bindir.mkdir()
        for name, body in {"docker": docker_body,
                           "nvidia-smi": 'echo "GPU 0: NVIDIA L4"; echo "GPU 1: NVIDIA L4"'}.items():
            p = bindir / name
            p.write_text("#!/usr/bin/env bash\n" + body + "\n")
            p.chmod(p.stat().st_mode | stat.S_IEXEC)
        res = subprocess.run(["bash", str(NCCL), *args], capture_output=True, text=True,
                             env={**os.environ, "DATA": str(pathlib.Path(tmp) / "data"), "NODE_IP": "10.41.16.12",
                                  "PATH": f"{bindir}:{os.environ['PATH']}"})
        log = pathlib.Path(tmp) / "data" / "results" / "nccl-1n-rank0.log"
        logs = sorted((pathlib.Path(tmp) / "data" / "results").glob("nccl-*.log"))
        if not log.exists() and logs:
            log = logs[0]
        return res, log.read_text() if log.exists() else ""


def bash_version():
    out = subprocess.run(["bash", "-c", 'echo "${BASH_VERSINFO[0]} ${BASH_VERSINFO[1]}"'],
                         capture_output=True, text=True, check=True).stdout.split()
    return tuple(int(x) for x in out)


# node/ scripts run on the node's Ubuntu bash 5; bash before 4.4 treats the empty EFA_DEVICES
# array (no /dev/infiniband here) as unset under set -u. CI (ubuntu-24.04) runs these tests.
@unittest.skipIf(bash_version() < (4, 4), "node/ scripts need bash 4.4 or later (macOS /bin/bash is 3.2)")
class NcclCheck(unittest.TestCase):
    def test_failed_test_run_fails_the_script(self):
        res, log = run('echo "NET/Socket : fallback"; exit 7')
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("NCCL test failed (exit 7)", res.stderr)
        self.assertIn("NET/Socket", log)

    def test_successful_run_without_matching_lines_passes(self):
        res, _ = run("echo nothing to see")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("full log:", res.stdout)

    def test_container_gets_host_ip_and_no_usage_stats(self):
        # The stub prints its own arguments, so they land in the log.
        res, log = run('printf "%s\\n" "$@"', args=("2", "1", "10.41.16.10"))
        self.assertEqual(res.returncode, 0, res.stderr)
        args = log.splitlines()
        for e in ("VLLM_NO_USAGE_STATS=1", "DO_NOT_TRACK=1", "VLLM_HOST_IP=10.41.16.12"):
            self.assertIn(e, args)
        self.assertIn("--local-addr=10.41.16.12", args)
        self.assertIn("--master-addr=10.41.16.10", args)

    def test_successful_run_prints_the_filtered_lines(self):
        res, _ = run('echo "NET/OFI Selected provider is efa"; echo noise')
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("NET/OFI Selected provider is efa", res.stdout)
        self.assertNotIn("noise", res.stdout)


if __name__ == "__main__":
    unittest.main()
