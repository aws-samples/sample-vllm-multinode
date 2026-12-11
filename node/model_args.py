#!/usr/bin/env python3
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""Effective vLLM arguments of a model variant, including speculative decoding.

    model_args.py <models.json> <model-id> [auto|on|off]   -> one argument per line

Used by node/serve.sh. Without a `speculative` block (as for the example model) the
arguments are passed through unchanged. A variant may carry one in config/models.json:

    "speculative": {
      "default": true,                       # used when the mode is "auto"
      "config": {"method": "mtp", "num_speculative_tokens": 3},
      "draft": "some-draft-model",           # optional: draft model id, served from /models/<id>
      "maxModelLen": 262144,                 # optional: window while speculating (drops --hf-overrides)
      "measured": "..."                      # where the numbers come from
    }

Mode: "auto" (default) follows `default`, "on" forces it, "off" disables it. serve.sh takes
the mode from SPECULATIVE, else `defaults.speculative` in models.json applies.
"""
import json
import sys

MODES = ("auto", "on", "off")


def speculative_enabled(model: dict, mode: str) -> bool:
    if mode not in MODES:
        raise SystemExit(f"speculative mode must be one of {MODES}, got {mode!r}")
    spec = model.get("speculative")
    if not spec:
        return False
    return mode == "on" or (mode == "auto" and bool(spec.get("default")))


def effective_args(model: dict, mode: str = "auto") -> list[str]:
    args = list(model.get("args", []))
    if not speculative_enabled(model, mode):
        return args
    spec = model["speculative"]
    cfg = dict(spec["config"])
    if spec.get("draft"):
        cfg["model"] = f"/models/{spec['draft']}"
    if spec.get("maxModelLen"):
        # MTP drafts ignore dict --hf-overrides (YaRN), so speculation runs at the native window.
        args = [a for a in args if not a.startswith(("--max-model-len=", "--hf-overrides="))]
        args.append(f"--max-model-len={spec['maxModelLen']}")
    args.append("--speculative-config=" + json.dumps(cfg, separators=(",", ":")))
    return args


def draft_ids(model: dict, mode: str = "auto") -> list[str]:
    """Draft models a variant needs staged next to its own weights."""
    if speculative_enabled(model, mode) and model["speculative"].get("draft"):
        return [model["speculative"]["draft"]]
    return []


def main() -> None:
    if len(sys.argv) < 3:
        raise SystemExit(__doc__)
    cfg = json.load(open(sys.argv[1]))
    model = next((m for m in cfg["models"] if m["id"] == sys.argv[2]), None)
    if model is None:
        raise SystemExit(f"unknown model {sys.argv[2]}")
    mode = sys.argv[3] if len(sys.argv) > 3 else cfg.get("defaults", {}).get("speculative", "auto")
    print("\n".join(effective_args(model, mode)))


if __name__ == "__main__":
    main()
