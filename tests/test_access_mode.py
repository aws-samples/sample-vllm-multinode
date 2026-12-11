# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""scripts/connect.sh, push.sh and deploy.sh in both access modes, with stub aws, ssh, scp
and npm on PATH: no AWS call, no network. Run: python3 -m unittest discover -s tests"""
import os
import pathlib
import stat
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
LEADER_IP = "10.41.16.10"

# Answers describe-stacks queries for the outputs common.sh reads; logs every call.
AWS_STUB = r"""#!/usr/bin/env bash
echo "aws $*" >> "$STUB_LOG"
case "$*" in
  *"get-caller-identity"*) echo 111122223333 ;;
  *"OutputKey=='AccessMode'"*) echo "$STUB_MODE" ;;
  *"OutputKey=='SshUser'"*) echo "${STUB_SSH_USER:-ubuntu}" ;;
  *"OutputKey=='Nodes'"*) echo 2 ;;
  *"OutputKey=='Node0PrivateIp'"*) echo 10.41.16.10 ;;
  *"OutputKey=='Node1PrivateIp'"*) echo 10.41.16.11 ;;
  *"OutputKey=='Node"*"Id'"*) echo i-0123456789abcdef0 ;;
  *"describe-instance-information"*) echo Online ;;
  *"get-console-output"*) printf '%s\n' "boot noise" "-----BEGIN SSH HOST KEY KEYS-----" \
      "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAI root@ip-10-41-16-10" \
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIStub root@ip-10-41-16-10" \
      "-----END SSH HOST KEY KEYS-----" "more noise ssh-rsa AAAAevil" ;;
  *) echo stub ;;
esac
"""
SSH_STUB = r"""#!/usr/bin/env bash
echo "ssh $*" >> "$STUB_LOG"
case "${*: -1}" in mktemp*) echo /tmp/vllm-push.AbC123 ;; esac
"""
LOG_STUB = '#!/usr/bin/env bash\necho "{name} $*" >> "$STUB_LOG"\n'


class Scripts(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.bin = pathlib.Path(self.tmp.name) / "bin"
        self.bin.mkdir()
        self.log = pathlib.Path(self.tmp.name) / "calls.log"
        self.known_hosts = pathlib.Path(self.tmp.name) / "kh" / "known_hosts"
        for name, body in {"aws": AWS_STUB, "ssh": SSH_STUB, "scp": LOG_STUB.format(name="scp"),
                           "npm": LOG_STUB.format(name="npm"), "sleep": "#!/bin/sh\n"}.items():
            p = self.bin / name
            p.write_text(body)
            p.chmod(p.stat().st_mode | stat.S_IEXEC)

    def tearDown(self):
        self.tmp.cleanup()

    def run_script(self, script, *args, mode="direct", check=True, **env):
        base = {k: v for k, v in os.environ.items() if k not in ("ACCESS_MODE", "KEY_PAIR", "OPERATOR_CIDR", "SSH_KEY", "SSH_USER")}
        res = subprocess.run(
            ["bash", str(ROOT / "scripts" / script), *args],
            env={**base, "PATH": f"{self.bin}:{os.environ['PATH']}", "STUB_LOG": str(self.log),
                 "STUB_MODE": mode, "AWS_REGION": "eusc-de-east-1",
                 "KNOWN_HOSTS": str(self.known_hosts), **env},
            capture_output=True, text=True,
        )
        if check:
            self.assertEqual(res.returncode, 0, res.stderr)
        return res

    def calls(self):
        return self.log.read_text().splitlines() if self.log.exists() else []

    def test_default_mode_follows_the_region(self):
        for region, mode in (("eusc-de-east-1", "direct"), ("eu-central-1", "ssm")):
            out = subprocess.run(
                ["bash", "-c", 'source "$SAMPLE_ROOT/scripts/common.sh"; echo "$ACCESS_MODE"'],
                env={**{k: v for k, v in os.environ.items() if k != "ACCESS_MODE"}, "AWS_REGION": region,
                     "SAMPLE_ROOT": str(ROOT)},
                capture_output=True, text=True, check=True,
            ).stdout.strip()
            self.assertEqual(out, mode, region)

    def test_direct_login_user_comes_from_the_stack(self):
        self.run_script("connect.sh", "shell", "0", STUB_SSH_USER="ec2-user")
        ssh = [c for c in self.calls() if c.startswith("ssh ")]
        self.assertTrue(ssh[-1].endswith(f"ec2-user@{LEADER_IP}"), ssh)

    def test_ssh_user_overrides_the_stack(self):
        self.run_script("connect.sh", "shell", "0", STUB_SSH_USER="ec2-user", SSH_USER="admin")
        ssh = [c for c in self.calls() if c.startswith("ssh ")]
        self.assertTrue(ssh[-1].endswith(f"admin@{LEADER_IP}"), ssh)

    def test_invalid_mode_is_refused(self):
        res = self.run_script("connect.sh", "api", check=False, ACCESS_MODE="public")
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("ACCESS_MODE must be ssm or direct", res.stderr)

    def test_direct_api_forward_binds_loopback_on_both_ends(self):
        self.run_script("connect.sh", "api", "0", "8000", "8001")
        ssh = [c for c in self.calls() if c.startswith("ssh ")]
        self.assertEqual(len(ssh), 1)
        self.assertIn("-N", ssh[0].split())
        self.assertIn("-L 127.0.0.1:8001:127.0.0.1:8000", ssh[0])
        self.assertTrue(ssh[0].endswith(f"ubuntu@{LEADER_IP}"))
        self.assertFalse(any("ssm start-session" in c for c in self.calls()))

    def test_direct_ssh_pins_host_keys_from_the_console_output(self):
        # An old entry for the same IP (an earlier stack) must be replaced, not trusted.
        self.known_hosts.parent.mkdir()
        self.known_hosts.write_text(f"{LEADER_IP} ssh-ed25519 AAAAold\n10.9.9.9 ssh-ed25519 AAAAkeep\n")
        self.run_script("connect.sh", "shell", "0")
        ssh = [c for c in self.calls() if c.startswith("ssh ")]
        self.assertEqual(len(ssh), 1)
        self.assertIn("-o StrictHostKeyChecking=yes", ssh[0])
        self.assertIn(f"-o UserKnownHostsFile={self.known_hosts}", ssh[0])
        self.assertNotIn("accept-new", ssh[0])
        self.assertTrue(any("ec2 get-console-output --instance-id i-0123456789abcdef0 --latest" in c for c in self.calls()))
        self.assertEqual(self.known_hosts.read_text().splitlines(), [
            "10.9.9.9 ssh-ed25519 AAAAkeep",
            f"{LEADER_IP} ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAI",
            f"{LEADER_IP} ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIStub",
        ])  # the ssh-rsa key outside the BEGIN/END block is ignored
        self.assertEqual(self.known_hosts.stat().st_mode & 0o777, 0o600)

    def test_direct_push_pins_host_keys_before_the_first_ssh(self):
        self.run_script("push.sh", CONFIRM_ACCOUNT="111122223333")
        calls = self.calls()
        first_ssh = next(i for i, c in enumerate(calls) if c.startswith("ssh "))
        self.assertTrue(any("get-console-output" in c for c in calls[:first_ssh]))
        for c in calls:
            if c.startswith(("ssh ", "scp ")):
                self.assertIn("StrictHostKeyChecking=yes", c)

    def test_direct_shell_uses_the_key_file(self):
        self.run_script("connect.sh", "shell", "1", SSH_KEY="/keys/op.pem", SSH_USER="admin")
        ssh = [c for c in self.calls() if c.startswith("ssh ")][0]
        self.assertIn("-i /keys/op.pem -o IdentitiesOnly=yes", ssh)
        self.assertTrue(ssh.endswith("admin@10.41.16.11"))

    def test_rank_outside_the_stack_is_refused(self):
        res = self.run_script("connect.sh", "shell", "2", check=False)  # the stub stack has 2 nodes
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("rank must be 0 to 1", res.stderr)
        self.assertFalse(any(c.startswith("ssh ") for c in self.calls()))

    def test_ssm_api_uses_port_forwarding_session(self):
        self.run_script("connect.sh", "api", mode="ssm", AWS_REGION="eu-central-1")
        self.assertTrue(any("ssm start-session" in c and "AWS-StartPortForwardingSession" in c for c in self.calls()))
        self.assertFalse(any(c.startswith("ssh ") for c in self.calls()))

    def test_explicit_mode_must_match_the_stack(self):
        res = self.run_script("connect.sh", "api", mode="ssm", check=False, ACCESS_MODE="direct")
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("was deployed with ssm", res.stderr)

    def test_direct_push_copies_with_scp_not_run_command(self):
        self.run_script("push.sh", CONFIRM_ACCOUNT="111122223333")
        calls = self.calls()
        scp = [c for c in calls if c.startswith("scp ")]
        self.assertEqual(len(scp), 2)
        self.assertTrue(scp[0].endswith(f"ubuntu@{LEADER_IP}:/tmp/vllm-push.AbC123"))
        extract = [c for c in calls if c.startswith("ssh ")
                   and "tar --no-same-owner -xzf /tmp/vllm-push.AbC123 -C /opt/vllm-g6" in c]
        self.assertEqual(len(extract), 2)
        self.assertFalse(any("send-command" in c for c in calls))

    def test_push_refuses_without_confirm_account(self):
        for mode, region in (("direct", "eusc-de-east-1"), ("ssm", "eu-central-1")):
            self.log.unlink(missing_ok=True)
            res = self.run_script("push.sh", mode=mode, AWS_REGION=region, check=False)
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("set CONFIRM_ACCOUNT=111122223333", res.stderr)
            self.assertFalse(any(c.startswith(("ssh ", "scp ")) or "send-command" in c for c in self.calls()))

    def test_ssm_push_uses_run_command(self):
        self.run_script("push.sh", CONFIRM_ACCOUNT="111122223333", mode="ssm", AWS_REGION="eu-central-1")
        calls = self.calls()
        self.assertEqual(sum("ssm send-command" in c for c in calls), 4)  # 2 nodes x 2 payload groups
        self.assertTrue(all("tar --no-same-owner -xzf -" in c for c in calls if "ssm send-command" in c))
        # Run Command is asynchronous; every command's result is waited for.
        self.assertEqual(sum("ssm wait command-executed --command-id stub" in c for c in calls), 4)
        self.assertFalse(any(c.startswith(("ssh ", "scp ")) for c in calls))

    def test_ssm_push_fails_when_a_command_fails(self):
        fail = self.bin / "aws"
        fail.write_text(AWS_STUB.replace('  *) echo stub ;;', '  *"wait command-executed"*) exit 255 ;;\n  *) echo stub ;;'))
        res = self.run_script("push.sh", CONFIRM_ACCOUNT="111122223333", check=False, mode="ssm", AWS_REGION="eu-central-1")
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("push to node 0", res.stderr)
        self.assertNotIn("Pushed to", res.stdout)

    def test_direct_deploy_needs_key_pair_and_operator_cidr_before_any_aws_call(self):
        for env, missing in (({}, "KEY_PAIR"), ({"KEY_PAIR": "op"}, "OPERATOR_CIDR")):
            self.log.unlink(missing_ok=True)
            res = self.run_script("deploy.sh", check=False, CONFIRM_ACCOUNT="111122223333", **env)
            self.assertNotEqual(res.returncode, 0)
            self.assertIn(f"needs {missing}", res.stderr)
            self.assertEqual(self.calls(), [])

    def test_ssm_in_the_european_sovereign_cloud_warns(self):
        # Stops at confirm_account (CONFIRM_ACCOUNT unset), after the warning.
        res = self.run_script("deploy.sh", check=False, ACCESS_MODE="ssm")
        self.assertIn("Session Manager is not available in the AWS European Sovereign Cloud", res.stderr)
        res = self.run_script("deploy.sh", check=False, ACCESS_MODE="ssm", AWS_REGION="eu-central-1")
        self.assertNotIn("Session Manager is not available", res.stderr)

    def test_ssm_deploy_refuses_direct_settings(self):
        res = self.run_script("deploy.sh", check=False, AWS_REGION="eu-central-1", CONFIRM_ACCOUNT="111122223333",
                              OPERATOR_CIDR="10.200.0.0/24")
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("are for ACCESS_MODE=direct", res.stderr)


if __name__ == "__main__":
    unittest.main()
