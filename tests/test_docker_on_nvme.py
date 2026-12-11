# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""infra/lib/docker-on-nvme.sh (node bootstrap) with stub mountpoint/docker/systemctl commands:
data-root on the NVMe, other daemon.json keys kept, containerd root for the containerd image
store, idempotent, fallback without the NVMe mount.
Run: python3 -m unittest discover -s tests"""
import json
import os
import pathlib
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "infra" / "lib" / "docker-on-nvme.sh"

STUBS = {
    # mountpoint -q <dir>: mounted unless STUB_NOT_MOUNTED is set
    "mountpoint": '[ -z "${STUB_NOT_MOUNTED:-}" ]',
    "dockerd": "exit 0",
    "systemctl": 'echo "$*" >> "$STUB_LOG"',
    # docker info -f <template>: answers from daemon.json, like dockerd after a restart
    "docker": """case "$*" in
  *DriverStatus*Driver*|*Driver*DriverStatus*) echo "overlayfs $STUB_DRIVER_STATUS" ;;
  *DriverStatus*) echo "$STUB_DRIVER_STATUS" ;;
  *DockerRootDir*) python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("data-root","/var/lib/docker"))' "$DAEMON_JSON" ;;
  images*) ;;
esac""",
}


class DockerOnNvme(unittest.TestCase):
    def setUp(self):
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        for name, body in STUBS.items():
            p = self.bin / name
            p.write_text("#!/usr/bin/env bash\n" + body + "\n")
            p.chmod(0o755)
        self.nvme = self.tmp / "nvme"
        self.nvme.mkdir()
        self.daemon = self.tmp / "etc/docker/daemon.json"
        self.daemon.parent.mkdir(parents=True)
        self.toml = self.tmp / "etc/containerd/config.toml"
        self.toml.parent.mkdir(parents=True)
        self.log = self.tmp / "systemctl.log"

    def run_script(self, driver_status="[[Backing Filesystem extfs]]", **env):
        return subprocess.run(
            ["bash", str(SCRIPT)],
            env={**os.environ, "PATH": f"{self.bin}:{os.environ['PATH']}", "NVME": str(self.nvme),
                 "DAEMON_JSON": str(self.daemon), "CONTAINERD_TOML": str(self.toml),
                 "STUB_LOG": str(self.log), "STUB_DRIVER_STATUS": driver_status, **env},
            check=True, capture_output=True, text=True,
        )

    def calls(self):
        return self.log.read_text().splitlines() if self.log.exists() else []

    def test_sets_data_root_and_keeps_nvidia_runtime(self):
        runtime = {"nvidia": {"path": "nvidia-container-runtime", "args": []}}
        self.daemon.write_text(json.dumps({"runtimes": runtime, "default-runtime": "nvidia"}))
        out = self.run_script()
        cfg = json.loads(self.daemon.read_text())
        self.assertEqual(cfg["data-root"], f"{self.nvme}/docker")
        self.assertEqual(cfg["runtimes"], runtime)
        self.assertEqual(cfg["default-runtime"], "nvidia")
        self.assertTrue((self.nvme / "docker").is_dir())
        self.assertEqual(self.calls(), ["restart docker"])
        self.assertIn(f"Docker data root: {self.nvme}/docker", out.stdout)
        self.assertFalse(self.toml.exists(), "classic storage driver: containerd untouched")

    def test_idempotent(self):
        self.daemon.write_text('{"runtimes": {"nvidia": {"path": "nvidia-container-runtime"}}}')
        self.run_script()
        first = self.daemon.read_text()
        self.log.unlink()
        self.run_script()
        self.assertEqual(self.daemon.read_text(), first)
        self.assertEqual(self.calls(), ["is-active --quiet docker"])

    def test_missing_daemon_json_is_created(self):
        self.run_script()
        self.assertEqual(json.loads(self.daemon.read_text()), {"data-root": f"{self.nvme}/docker"})

    def test_rewrites_keep_the_file_mode(self):
        self.daemon.write_text("{}")
        self.daemon.chmod(0o600)
        self.toml.write_text("version = 2\n")
        self.toml.chmod(0o600)
        self.run_script(driver_status="[[driver-type io.containerd.snapshotter.v1]]")
        self.assertIn("data-root", self.daemon.read_text())
        self.assertIn("containerd", self.toml.read_text())
        self.assertEqual(self.daemon.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.toml.stat().st_mode & 0o777, 0o600)

    def test_new_daemon_json_is_0644(self):
        self.run_script()
        self.assertEqual(self.daemon.stat().st_mode & 0o777, 0o644)

    def test_containerd_image_store_moves_containerd_root(self):
        self.daemon.write_text("{}")
        self.toml.write_text('# comment\nversion = 2\ndisabled_plugins = ["cri"]\n\n[plugins]\n  root = "keep-me"\n')
        status = "[[driver-type io.containerd.snapshotter.v1]]"
        self.run_script(driver_status=status)
        lines = self.toml.read_text().splitlines()
        self.assertEqual(lines[:3], ["# comment", "version = 2", f'root = "{self.nvme}/containerd"'])
        self.assertIn('  root = "keep-me"', lines, "keys inside tables are not touched")
        self.assertEqual(self.calls(), ["restart docker", "stop docker", "restart containerd", "start docker"])
        before = self.toml.read_text()
        self.log.unlink()
        self.run_script(driver_status=status)
        self.assertEqual(self.toml.read_text(), before)
        self.assertEqual(self.calls(), ["is-active --quiet docker"])

    def test_no_nvme_mount_leaves_docker_on_root(self):
        self.daemon.write_text('{"default-runtime": "nvidia"}')
        r = self.run_script(STUB_NOT_MOUNTED="1")
        self.assertIn("Docker data stays on the root volume", r.stderr)
        self.assertEqual(json.loads(self.daemon.read_text()), {"default-runtime": "nvidia"})
        self.assertEqual(self.calls(), [])


if __name__ == "__main__":
    unittest.main()
