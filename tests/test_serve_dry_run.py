# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""node/serve.sh with DRY_RUN=1: the vLLM command line per node rank, without Docker or GPUs.
Run: python3 -m unittest discover -s tests"""
import json
import os
import pathlib
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
SERVE = ROOT / "node" / "serve.sh"
MODEL = "mistral-large-3-nvfp4"


def configured_revision(model: str = MODEL) -> str:
    m = next(x for x in json.loads((ROOT / "config" / "models.json").read_text())["models"] if x["id"] == model)
    return f"{m['huggingfaceId']}@{m['revision']}"


def stage(data: str, marker: str | None) -> None:
    """Weights as fetch.sh leaves them: a per-revision directory and the model-id symlink."""
    models = pathlib.Path(data) / "models"
    rev = models / ".revisions" / f"{MODEL}@x"
    rev.mkdir(parents=True)
    if marker is not None:
        (rev / ".revision").write_text(marker + "\n")
    (models / MODEL).symlink_to(f".revisions/{MODEL}@x")


def serve(*args: str, marker: str | None = "", path: str | None = None, **env: str):
    with tempfile.TemporaryDirectory() as data:
        stage(data, configured_revision() if marker == "" else marker)
        return subprocess.run(
            ["bash", str(SERVE), *args],
            env={**os.environ, "DATA": data, "NODE_IP": "10.41.16.11",
                 **({"PATH": path} if path else {}), **env},
            capture_output=True, text=True,
        )


def dry_run(*args: str, **env: str) -> list[str]:
    res = serve(*args, DRY_RUN="1", **env)
    if res.returncode != 0:
        raise subprocess.CalledProcessError(res.returncode, args, res.stdout, res.stderr)
    return res.stdout.splitlines()


class ServeDryRun(unittest.TestCase):
    def test_leader_serves_api_on_loopback(self):
        a = dry_run(MODEL, "0", "10.41.16.10")
        self.assertIn("--nnodes=4", a)
        self.assertIn("--node-rank=0", a)
        self.assertIn("--master-addr=10.41.16.10", a)
        self.assertIn("--host=127.0.0.1", a)
        self.assertNotIn("--headless", a)

    def test_worker_is_headless_without_api(self):
        a = dry_run(MODEL, "3", "10.41.16.10")
        self.assertIn("--node-rank=3", a)
        self.assertIn("--headless", a)
        self.assertFalse(any(x.startswith(("--host=", "--port=")) for x in a))

    def test_tp8_pp4_and_nccl_env(self):
        a = dry_run(MODEL, "0", "10.41.16.10")
        self.assertIn("--tensor-parallel-size=8", a)
        self.assertIn("--pipeline-parallel-size=4", a)
        self.assertIn("NCCL_ALGO=Ring", a)
        self.assertIn("NCCL_PROTO=LL,Simple", a)
        self.assertNotIn("VLLM_ALLOW_LONG_MAX_MODEL_LEN=1", a)  # no YaRN override in this variant

    def test_nccl_override_auto_removes_model_value(self):
        a = dry_run(MODEL, "0", "10.41.16.10", NCCL_ALGO="auto")
        self.assertNotIn("NCCL_ALGO=Ring", a)
        self.assertIn("NCCL_PROTO=LL,Simple", a)

    def test_no_usage_stats_and_host_ip(self):
        for rank in ("0", "3"):
            a = dry_run(MODEL, rank, "10.41.16.10")
            for e in ("VLLM_NO_USAGE_STATS=1", "DO_NOT_TRACK=1", "HF_HUB_DISABLE_TELEMETRY=1", "VLLM_HOST_IP=10.41.16.11"):
                self.assertIn(e, a)

    def test_invalid_node_ip_fails(self):
        with self.assertRaises(subprocess.CalledProcessError):
            dry_run(MODEL, "0", "10.41.16.10", NODE_IP="0.0.0.0; rm -rf /")

    def test_multi_node_needs_leader(self):
        with self.assertRaises(subprocess.CalledProcessError):
            dry_run(MODEL)

    def test_rank_out_of_range(self):
        with self.assertRaises(subprocess.CalledProcessError):
            dry_run(MODEL, "4", "10.41.16.10")


def bash_version():
    out = subprocess.run(["bash", "-c", 'echo "${BASH_VERSINFO[0]} ${BASH_VERSINFO[1]}"'],
                         capture_output=True, text=True, check=True).stdout.split()
    return tuple(int(x) for x in out)


class Guards(unittest.TestCase):
    """Checks that must stop serve.sh before it touches Docker (a stub docker records calls)."""

    def run_with_stub_docker(self, *args, **kw):
        with tempfile.TemporaryDirectory() as tmp:
            calls = pathlib.Path(tmp) / "calls"
            stub = pathlib.Path(tmp) / "docker"
            stub.write_text(f'#!/usr/bin/env bash\necho "$*" >> {calls}\n')
            stub.chmod(0o755)
            res = serve(*args, path=f"{tmp}:{os.environ['PATH']}", **kw)
            return res, calls.read_text() if calls.exists() else ""

    def test_rejected_configuration_never_reaches_docker(self):
        res, calls = self.run_with_stub_docker(MODEL, "0", "10.41.16.10", SPECULATIVE="bogus")
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("rejected the configuration", res.stderr)
        self.assertEqual(calls, "")

    def test_wrong_revision_marker_never_reaches_docker(self):
        res, calls = self.run_with_stub_docker(MODEL, "0", "10.41.16.10", marker="mistralai/other@0000")
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("config/models.json wants", res.stderr)
        self.assertEqual(calls, "")

    def test_missing_marker_never_reaches_docker(self):
        res, calls = self.run_with_stub_docker(MODEL, "0", "10.41.16.10", marker=None)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("run fetch.sh", res.stderr)
        self.assertEqual(calls, "")

    # The real docker run line expands the empty EFA_DEVICES array (no /dev/infiniband here),
    # which bash before 4.4 treats as unset under set -u; the node runs bash 5, CI too.
    @unittest.skipIf(bash_version() < (4, 4), "node/ scripts need bash 4.4 or later (macOS /bin/bash is 3.2)")
    def test_matching_marker_starts_the_container(self):
        res, calls = self.run_with_stub_docker(MODEL, "0", "10.41.16.10")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("run -d --name vllm", calls)


class EfaSettings(unittest.TestCase):
    def test_env_sh_efa_settings(self):
        env = (ROOT / "node" / "env.sh").read_text()
        for needed in ("NCCL_NET_PLUGIN=ofi", "/opt/amazon/ofi-nccl/lib:/opt/amazon/efa/lib", "FI_PROVIDER=efa"):
            self.assertIn(needed, env)
        active = [l for l in env.splitlines() if not l.lstrip().startswith("#")]
        self.assertFalse(any("FI_EFA_USE_DEVICE_RDMA" in l for l in active), "FI_EFA_USE_DEVICE_RDMA must not be set")

    def test_image_pinned_by_digest(self):
        img = json.loads((ROOT / "config" / "models.json").read_text())["defaults"]["vllmImage"]
        self.assertRegex(img, r"^vllm/vllm-openai:v0\.35\.0-x86_64@sha256:[0-9a-f]{64}$")


class StockImage(unittest.TestCase):
    """The sample runs the stock vLLM image: no extra mounts, no vLLM plugins, whatever the caller sets."""

    def test_no_plugin_mounts_or_plugin_env(self):
        a = dry_run(MODEL, "0", "10.41.16.10", PLUGINS="example", PLUGINS_DIR="/tmp")
        self.assertFalse(any("/plugins" in x for x in a))
        self.assertFalse(any(x.startswith(("VLLM_PLUGINS=", "PYTHONPATH=")) for x in a))

    def test_no_plugins_directory(self):
        self.assertFalse((ROOT / "plugins").exists())


if __name__ == "__main__":
    unittest.main()
