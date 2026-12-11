# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""node/bench.sh: the vllm bench serve command line (DRY_RUN=1), and the server log saved per
run (stub docker on PATH). No Docker or GPUs. Run: python3 -m unittest discover -s tests"""
import os
import pathlib
import stat
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
BENCH = ROOT / "node" / "bench.sh"
MODEL = "mistral-large-3-nvfp4"


def bench(*args, check=True, path=None, data=None, **env):
    with tempfile.TemporaryDirectory() as tmp:
        res = subprocess.run(
            ["bash", str(BENCH), MODEL, *args],
            env={**{k: v for k, v in os.environ.items() if k != "BENCH_ENDPOINT"},
                 "DATA": data or tmp, **({"PATH": path} if path else {}), **env},
            capture_output=True, text=True,
        )
    if check:
        assert res.returncode == 0, res.stderr
    return res


def runs(stdout):
    """Split the DRY_RUN output into one argument list per docker run."""
    out, cur = [], None
    for line in stdout.splitlines():
        if line == "docker":
            cur = []
            out.append(cur)
        cur.append(line)
    return out


class BenchDryRun(unittest.TestCase):
    def test_random_prompts_go_to_the_completions_endpoint(self):
        for profile in ("chat", "agent", "long", "table"):
            for r in runs(bench(profile, DRY_RUN="1").stdout):
                self.assertIn("--backend", r)
                self.assertEqual(r[r.index("--backend") + 1], "openai", profile)
                self.assertEqual(r[r.index("--endpoint") + 1], "/v1/completions", profile)
                self.assertIn("--ignore-eos", r)
                self.assertEqual(r[r.index("--dataset-name") + 1], "random")
                self.assertEqual(r[r.index("--base-url") + 1], "http://127.0.0.1:8000")

    def test_client_container_sends_no_usage_stats(self):
        for r in runs(bench("chat", DRY_RUN="1").stdout):
            for e in ("VLLM_NO_USAGE_STATS=1", "DO_NOT_TRACK=1"):
                self.assertIn(e, r)

    def test_table_has_four_rows_and_the_32k_row_with_a_fresh_seed(self):
        rs = runs(bench("table", DRY_RUN="1").stdout)
        self.assertEqual(len(rs), 5)
        last = rs[-1]
        self.assertEqual(last[last.index("--random-input-len") + 1], "32768")
        self.assertEqual(last[last.index("--num-prompts") + 1], "4")
        seeds = {r[r.index("--seed") + 1] for r in rs}
        self.assertEqual(len(seeds), 5, "every run gets its own seed")
        self.assertIn(f"seed={last[last.index('--seed') + 1]}", last)
        self.assertIn("endpoint=/v1/completions", last)

    def test_chat_endpoint_on_request(self):
        r = runs(bench("long", DRY_RUN="1", BENCH_ENDPOINT="chat").stdout)[0]
        self.assertEqual(r[r.index("--backend") + 1], "openai-chat")
        self.assertEqual(r[r.index("--endpoint") + 1], "/v1/chat/completions")

    def test_unknown_endpoint_is_refused(self):
        res = bench("long", check=False, DRY_RUN="1", BENCH_ENDPOINT="responses")
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("BENCH_ENDPOINT must be", res.stderr)

    def test_unknown_model_is_refused(self):
        with tempfile.TemporaryDirectory() as tmp:
            res = subprocess.run(["bash", str(BENCH), "../not-a-model", "long"], env={**os.environ, "DATA": tmp,
                                 "DRY_RUN": "1"}, capture_output=True, text=True)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("unknown model '../not-a-model'", res.stderr)
        self.assertNotIn("docker", res.stdout)


class BenchServerLog(unittest.TestCase):
    def test_server_log_is_saved_next_to_the_result_even_when_the_client_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            bindir = pathlib.Path(tmp) / "bin"
            bindir.mkdir()
            docker = bindir / "docker"
            # "docker run" fails (client error); "docker logs" prints a server line.
            docker.write_text('#!/usr/bin/env bash\n'
                              'case "$1" in run) echo client-output; exit 3 ;; '
                              'logs) echo "server-line $*" ;; esac\n')
            docker.chmod(docker.stat().st_mode | stat.S_IEXEC)
            data = pathlib.Path(tmp) / "data"
            res = bench("long", check=False, data=str(data), path=f"{bindir}:{os.environ['PATH']}")
            self.assertNotEqual(res.returncode, 0, "client failure is reported")
            log = (data / "results" / f"bench-{MODEL}-long-c1.server.log").read_text()
            self.assertIn("server-line logs --since", log)
            self.assertIn(" vllm", log)
            self.assertIn("client-output", (data / "results" / f"bench-{MODEL}-long-c1.txt").read_text())


if __name__ == "__main__":
    unittest.main()
