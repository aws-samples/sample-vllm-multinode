#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Move Docker's data from the root volume to the instance store NVMe (/opt/dlami/nvme).
# The user data (gpu-nodes-stack.ts) installs this as /usr/local/sbin/vllm-g6-docker-on-nvme
# and runs it on first boot, before any image is pulled. Safe to run again: it changes
# nothing when the settings are already in place.
#
# - /etc/docker/daemon.json gets "data-root": "/opt/dlami/nvme/docker"; every other key
#   (for example the nvidia runtime) is kept.
# - With the containerd image store (the default for fresh installs of Docker Engine 29 and
#   later) image layers live in containerd's root, not in Docker's data-root, so containerd's
#   root in /etc/containerd/config.toml moves to /opt/dlami/nvme/containerd as well.
# - Without a mounted instance store (other instance types) Docker stays on the root volume
#   and the script prints a warning.
# Images that already exist under the old location are not copied; they stay on the root
# volume and no longer show up in `docker images`.
set -euo pipefail
NVME="${NVME:-/opt/dlami/nvme}"
DOCKER_ROOT="$NVME/docker"
CONTAINERD_ROOT="$NVME/containerd"
DAEMON_JSON="${DAEMON_JSON:-/etc/docker/daemon.json}"
CONTAINERD_TOML="${CONTAINERD_TOML:-/etc/containerd/config.toml}"
warn() { echo "WARNING: $*; Docker data stays on the root volume" >&2; }

if ! mountpoint -q "$NVME"; then warn "$NVME is not a mount point (no instance store?)"; exit 0; fi
if ! command -v dockerd >/dev/null; then warn "dockerd not found"; exit 0; fi
mkdir -p "$DOCKER_ROOT"

# Set "data-root" and keep the rest of daemon.json. Prints "changed" or "unchanged".
changed="$(python3 - "$DAEMON_JSON" "$DOCKER_ROOT" <<'PY'
import json, os, shutil, sys
path, root = sys.argv[1], sys.argv[2]
cfg = {}
if os.path.exists(path) and os.path.getsize(path) > 0:
    with open(path) as f:
        cfg = json.load(f)
if cfg.get("data-root") == root:
    print("unchanged")
    sys.exit(0)
if os.path.exists(path) and not os.path.exists(path + ".orig"):
    shutil.copy2(path, path + ".orig")
cfg["data-root"] = root
os.makedirs(os.path.dirname(path), exist_ok=True)
# The replacement keeps the mode and owner of the original file (0644 root for a new file).
st = os.stat(path) if os.path.exists(path) else None
fd = os.open(path + ".tmp", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, st.st_mode & 0o7777 if st else 0o644)
if st:
    os.fchmod(fd, st.st_mode & 0o7777)
    os.fchown(fd, st.st_uid, st.st_gid)
with os.fdopen(fd, "w") as f:
    json.dump(cfg, f, indent=2)
    f.write("\n")
os.replace(path + ".tmp", path)
print("changed")
PY
)"
if [[ "$changed" == changed ]]; then
  if [[ -n "$(docker images -q 2>/dev/null || true)" ]]; then
    echo "note: existing images stay under the old data root and are hidden after the switch" >&2
  fi
  systemctl restart docker
else
  systemctl is-active --quiet docker || systemctl start docker
fi

# Containerd image store: image layers and snapshots live in containerd's root.
driver_status="$(docker info -f '{{.DriverStatus}}')"
if [[ "$driver_status" == *io.containerd.snapshotter* ]]; then
  mkdir -p "$CONTAINERD_ROOT"
  # Set the top-level "root" key and keep the rest of config.toml. Top-level keys must come
  # before the first [table], so it goes right after "version = N" (or at the top).
  changed="$(python3 - "$CONTAINERD_TOML" "$CONTAINERD_ROOT" <<'PY'
import os, re, shutil, sys
path, root = sys.argv[1], sys.argv[2]
want = f'root = "{root}"'
lines = open(path).read().splitlines() if os.path.exists(path) else []
first_table = next((i for i, l in enumerate(lines) if re.match(r"\s*\[", l)), len(lines))
top = range(first_table)
at = next((i for i in top if re.match(r"\s*root\s*=", lines[i])), None)
if at is not None and lines[at].strip() == want:
    print("unchanged")
    sys.exit(0)
if os.path.exists(path) and not os.path.exists(path + ".orig"):
    shutil.copy2(path, path + ".orig")
if at is not None:
    lines[at] = want
else:
    version = next((i for i in top if re.match(r"\s*version\s*=", lines[i])), None)
    lines.insert(0 if version is None else version + 1, want)
os.makedirs(os.path.dirname(path), exist_ok=True)
# The replacement keeps the mode and owner of the original file (0644 root for a new file).
st = os.stat(path) if os.path.exists(path) else None
fd = os.open(path + ".tmp", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, st.st_mode & 0o7777 if st else 0o644)
if st:
    os.fchmod(fd, st.st_mode & 0o7777)
    os.fchown(fd, st.st_uid, st.st_gid)
with os.fdopen(fd, "w") as f:
    f.write("\n".join(lines) + "\n")
os.replace(path + ".tmp", path)
print("changed")
PY
)"
  if [[ "$changed" == changed ]]; then
    systemctl stop docker
    systemctl restart containerd
    systemctl start docker
  fi
fi

actual="$(docker info -f '{{.DockerRootDir}}')"
if [[ "$actual" != "$DOCKER_ROOT" ]]; then warn "Docker reports data root $actual"; exit 1; fi
echo "Docker data root: $actual ($(docker info -f '{{.Driver}} {{.DriverStatus}}'))"
