# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""Unit tests for node/model_args.py (speculative decoding defaults). Run: python3 -m unittest discover tests"""
import json
import pathlib
import sys
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "node"))
from model_args import draft_ids, effective_args, speculative_enabled  # noqa: E402

BASE = {"id": "m", "args": ["--tensor-parallel-size=4", "--max-model-len=524288", "--hf-overrides={}"]}
MTP = dict(BASE, speculative={"default": True, "config": {"method": "mtp", "num_speculative_tokens": 3}, "maxModelLen": 262144})
DRAFT = dict(BASE, speculative={"default": False, "config": {"method": "mtp", "num_speculative_tokens": 4}, "draft": "m-assistant"})


class ModelArgs(unittest.TestCase):
    def test_no_block_is_unchanged(self):
        for mode in ("auto", "on", "off"):
            self.assertEqual(effective_args(BASE, mode), BASE["args"])

    def test_auto_follows_default(self):
        a = effective_args(MTP, "auto")
        self.assertIn('--speculative-config={"method":"mtp","num_speculative_tokens":3}', a)
        self.assertIn("--max-model-len=262144", a)
        self.assertFalse(any(x.startswith("--hf-overrides=") for x in a))
        self.assertEqual(sum(x.startswith("--max-model-len=") for x in a), 1)

    def test_off_keeps_long_window(self):
        self.assertEqual(effective_args(MTP, "off"), BASE["args"])

    def test_on_forces_and_resolves_draft(self):
        self.assertFalse(speculative_enabled(DRAFT, "auto"))
        a = effective_args(DRAFT, "on")
        cfg = json.loads(a[-1].split("=", 1)[1])
        self.assertEqual(cfg["model"], "/models/m-assistant")
        self.assertEqual(draft_ids(DRAFT, "on"), ["m-assistant"])
        self.assertEqual(draft_ids(DRAFT, "auto"), [])

    def test_bad_mode(self):
        with self.assertRaises(SystemExit):
            speculative_enabled(MTP, "yes")

    def test_models_json_defaults(self):
        cfg = json.loads((ROOT / "config" / "models.json").read_text())
        self.assertIn(cfg["defaults"].get("speculative", "auto"), ("auto", "on", "off"))
        for m in cfg["models"]:
            spec = m.get("speculative")
            if spec:
                self.assertIn("config", spec, m["id"])
                self.assertIn("measured", spec, m["id"])


if __name__ == "__main__":
    unittest.main()
