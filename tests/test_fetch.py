# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""node/fetch.sh with a stub docker on PATH: per-revision directory, marker only after a
complete download, never a download without the file allowlist. No Docker or network.
Run: python3 -m unittest discover -s tests"""
import json
import os
import pathlib
import shutil
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
MODEL = "mistral-large-3-nvfp4"


def fetch(docker_body: str, models_json: dict | None = None, pre=None):
    """Run fetch.sh from a copy of node/ and config/ (so a test can change models.json)."""
    with tempfile.TemporaryDirectory() as tmp:
        t = pathlib.Path(tmp)
        shutil.copytree(ROOT / "node", t / "repo" / "node")
        (t / "repo" / "config").mkdir()
        cfg = models_json or json.loads((ROOT / "config" / "models.json").read_text())
        (t / "repo" / "config" / "models.json").write_text(json.dumps(cfg))
        (t / "bin").mkdir()
        calls = t / "calls"
        stub = t / "bin" / "docker"
        stub.write_text(f'#!/usr/bin/env bash\necho "$*" >> {calls}\n{docker_body}\n')
        stub.chmod(0o755)
        data = t / "data"
        if pre:
            pre(data)
        res = subprocess.run(["bash", str(t / "repo" / "node" / "fetch.sh"), MODEL], capture_output=True, text=True,
                             env={**os.environ, "DATA": str(data), "PATH": f"{t / 'bin'}:{os.environ['PATH']}"})
        models = data / "models"
        link = models / MODEL
        state = {
            "calls": calls.read_text() if calls.exists() else "",
            "is_link": link.is_symlink(),
            "target": os.readlink(link) if link.is_symlink() else None,
            "markers": {str(p.relative_to(models)): p.read_text().strip() for p in models.glob(".revisions/*/.revision")},
        }
        return res, state


def model(cfg):
    return next(m for m in cfg["models"] if m["id"] == MODEL)


class Fetch(unittest.TestCase):
    def setUp(self):
        self.cfg = json.loads((ROOT / "config" / "models.json").read_text())
        m = model(self.cfg)
        self.want = f"{m['huggingfaceId']}@{m['revision']}"
        self.revdir = f".revisions/{MODEL}@{m['revision']}"

    def test_complete_download_writes_marker_and_switches_the_link(self):
        res, st = fetch("exit 0")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("--include", st["calls"])
        self.assertIn(f"--local-dir /models/{self.revdir}", st["calls"])
        self.assertTrue(st["is_link"])
        self.assertEqual(st["target"], self.revdir)
        self.assertEqual(st["markers"], {f"{self.revdir}/.revision": self.want})

    def test_failed_download_leaves_no_marker_and_no_link(self):
        res, st = fetch("exit 3")
        self.assertNotEqual(res.returncode, 0)
        self.assertEqual(st["markers"], {})
        self.assertFalse(st["is_link"])

    def test_empty_file_list_never_downloads(self):
        model(self.cfg)["files"] = []
        res, st = fetch("exit 0", self.cfg)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("empty file list", res.stderr)
        self.assertEqual(st["calls"], "")

    def test_short_revision_is_refused(self):
        model(self.cfg)["revision"] = "main"
        res, st = fetch("exit 0", self.cfg)
        self.assertNotEqual(res.returncode, 0)
        self.assertEqual(st["calls"], "")

    def test_old_directory_layout_is_refused(self):
        res, st = fetch("exit 0", pre=lambda d: (d / "models" / MODEL).mkdir(parents=True))
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("older version of this sample", res.stderr)
        self.assertEqual(st["calls"], "")


if __name__ == "__main__":
    unittest.main()
