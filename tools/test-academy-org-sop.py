#!/usr/bin/env python3
"""Unit and mocked-provisioning tests for ACADEMY_ORG_SOP_FILE read-only SOP mounts."""

from __future__ import annotations

import importlib.util
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

REPO_ROOT = pathlib.Path(__file__).resolve().parents[1]
AGENT_PATH = REPO_ROOT / "dist" / "release" / "oscar-academy-agent.py"


def _load_agent_module():
    spec = importlib.util.spec_from_file_location("oscar_academy_agent_sop_test", str(AGENT_PATH))
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules["oscar_academy_agent_sop_test"] = mod
    spec.loader.exec_module(mod)
    return mod


AGENT = _load_agent_module()


def _make_sample_sop() -> dict:
    return {
        "schema": "org.oscar.sop-pack",
        "version": 1,
        "packId": "site-academy-sop",
        "organizationName": "Port Alpha Radiation Screening Unit",
        "scenarios": [
            {
                "id": "gamma-point-source",
                "title": "Primary Gamma Alarm",
                "severity": "high",
                "steps": ["Review all 5 camera frames and confirm vehicle identity."],
            }
        ],
        "trainingFlow": {
            "autoHideDisabledFeatures": True,
            "hiddenLabIds": ["op-5"],
            "promotedSpecialtyLabIds": ["op-4", "adm-5"],
            "siteNotesByLabId": {"op-2": "Call Gatehouse Desk Ext. 4410 before diversion."},
        },
    }


class AcademyOrgSopMountTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="oscar-academy-sop-test-")
        self.tmp_dir = pathlib.Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _write_file(self, name: str, data: bytes) -> pathlib.Path:
        p = self.tmp_dir / name
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(data)
        return p

    def test_empty_and_whitespace_return_none(self) -> None:
        self.assertIsNone(AGENT.resolve_org_sop_mount(""))
        self.assertIsNone(AGENT.resolve_org_sop_mount("   \t\n  "))
        self.assertIsNone(AGENT.resolve_org_sop_mount(None))

    def test_valid_json_uppercase_and_exact_256kib_limit(self) -> None:
        valid_path = self._write_file(
            "organization-sop.json",
            json.dumps(_make_sample_sop()).encode("utf-8"),
        )
        self.assertEqual(
            AGENT.resolve_org_sop_mount(str(valid_path)),
            os.path.realpath(str(valid_path)),
        )

        upper_path = self._write_file(
            "SITE_SOP.JSON",
            json.dumps(_make_sample_sop()).encode("utf-8"),
        )
        self.assertEqual(
            AGENT.resolve_org_sop_mount(str(upper_path)),
            os.path.realpath(str(upper_path)),
        )

        # Exact 256 KiB boundary (262144 bytes) must be accepted.
        prefix = '{"organizationName":"Boundary","pad":"'
        suffix = '"}'
        pad_len = AGENT.MAX_ORG_SOP_BYTES - len(prefix) - len(suffix)
        exact_payload = (prefix + ("a" * pad_len) + suffix).encode("utf-8")
        self.assertEqual(len(exact_payload), 262144)
        exact_path = self._write_file("exact-256kib.json", exact_payload)
        self.assertEqual(
            AGENT.resolve_org_sop_mount(str(exact_path)),
            os.path.realpath(str(exact_path)),
        )

    def test_rejects_oversized_over_256kib(self) -> None:
        prefix = '{"organizationName":"TooBig","pad":"'
        suffix = '"}'
        pad_len = (AGENT.MAX_ORG_SOP_BYTES + 1) - len(prefix) - len(suffix)
        oversized = (prefix + ("a" * pad_len) + suffix).encode("utf-8")
        self.assertEqual(len(oversized), 262145)
        p = self._write_file("oversized.json", oversized)
        self.assertIsNone(AGENT.resolve_org_sop_mount(str(p), log_warnings=False))

    def test_rejects_non_json_and_symlink_to_non_json(self) -> None:
        txt = self._write_file("sop.txt", json.dumps(_make_sample_sop()).encode("utf-8"))
        self.assertIsNone(AGENT.resolve_org_sop_mount(str(txt), log_warnings=False))

        sym = self.tmp_dir / "tricky.json"
        sym.symlink_to(txt)
        self.assertIsNone(AGENT.resolve_org_sop_mount(str(sym), log_warnings=False))

    def test_rejects_malformed_empty_non_object_utf8_and_nul(self) -> None:
        cases = {
            "empty.json": b"",
            "malformed.json": b'{"organizationName": "Broken", ',
            "array.json": b'["not", "an", "object"]',
            "scalar.json": b'"just a string"',
            "bad-utf8.json": b"\xff\xfe\xfd",
            "nul-byte.json": b'{"organizationName":"Null\x00Byte"}',
        }
        for name, data in cases.items():
            p = self._write_file(name, data)
            self.assertIsNone(
                AGENT.resolve_org_sop_mount(str(p), log_warnings=False),
                f"Expected rejection for {name}",
            )

    def test_rejects_missing_directory_fifo_and_colon_path(self) -> None:
        self.assertIsNone(
            AGENT.resolve_org_sop_mount(str(self.tmp_dir / "does-not-exist.json"), log_warnings=False)
        )

        dir_json = self.tmp_dir / "folder.json"
        dir_json.mkdir()
        self.assertIsNone(AGENT.resolve_org_sop_mount(str(dir_json), log_warnings=False))

        fifo_json = self.tmp_dir / "pipe.json"
        os.mkfifo(fifo_json)
        self.assertIsNone(AGENT.resolve_org_sop_mount(str(fifo_json), log_warnings=False))

        colon_json = self._write_file("bad:opt.json", json.dumps(_make_sample_sop()).encode("utf-8"))
        self.assertIsNone(AGENT.resolve_org_sop_mount(str(colon_json), log_warnings=False))

    def test_parse_args_reads_env_and_cli_flag(self) -> None:
        with mock.patch.dict(os.environ, {"ACADEMY_ORG_SOP_FILE": "/etc/oscar/site-sop.json"}, clear=False):
            cfg, _ = AGENT.parse_args([])
            self.assertEqual(cfg.org_sop_file, "/etc/oscar/site-sop.json")

            cfg_override, _ = AGENT.parse_args(["--org-sop-file", "/srv/sop/override.json"])
            self.assertEqual(cfg_override.org_sop_file, "/srv/sop/override.json")

        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("ACADEMY_ORG_SOP_FILE", None)
            cfg_empty, _ = AGENT.parse_args([])
            self.assertEqual(cfg_empty.org_sop_file, "")

    def _run_mocked_provision(self, org_sop_file: str) -> tuple[list[list[str]], dict, dict, pathlib.Path]:
        runtime_dir = self.tmp_dir / "runtime"
        meminfo = self._write_file("meminfo", b"MemTotal: 16777216 kB\nMemAvailable: 10485760 kB\n")
        arcstats = self.tmp_dir / "missing-arcstats"
        cfg = AGENT.AgentConfig(
            runtime_dir=str(runtime_dir),
            oscar_version="4.3.8",
            meminfo_file=str(meminfo),
            zfs_arcstats_file=str(arcstats),
            boot_poll_interval_seconds=0.01,
            boot_timeout_seconds=5.0,
            pg_timeout_seconds=5.0,
            org_sop_file=org_sop_file,
        )
        mgr = AGENT.AcademyManager(cfg)
        recorded_cmds: list[list[str]] = []

        def fake_docker(args: list[str], *, check: bool = True, timeout: float = 30.0):
            recorded_cmds.append(list(args))
            stdout = ""
            if args[:1] == ["inspect"] and any("IPAddress" in a for a in args):
                stdout = "198.51.100.55\n"
            elif args[:1] == ["inspect"] and any("State.Running" in a for a in args):
                stdout = "true\n"
            return subprocess.CompletedProcess(args=["docker", *args], returncode=0, stdout=stdout, stderr="")

        mgr._docker = fake_docker  # type: ignore[method-assign]

        user_hash = "cafe12345678"
        rec = AGENT.SessionRecord(
            user_hash=user_hash,
            username="trainee1",
            groups="",
            auth_mode="standalone",
            generation=1,
            status="starting",
            phase="queued",
            started_at=1800000000.0,
            last_touch=1800000000.0,
            tunnel_secret="a" * 64,
        )
        mgr.sessions[user_hash] = rec
        mgr._provision_session_locked(user_hash, 1)

        status_resp = mgr.op_status(user_hash)
        pool_resp = mgr.op_pool_status()
        snap_path = runtime_dir / "sessions.json"
        return recorded_cmds, status_resp, pool_resp, snap_path

    def test_provision_without_org_sop_omits_mount(self) -> None:
        cmds, status_resp, pool_resp, snap_path = self._run_mocked_provision("")
        self.assertEqual(status_resp["status"], "ready")
        self.assertFalse(status_resp["orgSopConfigured"])
        self.assertFalse(pool_resp["orgSopConfigured"])

        oscar_runs = [c for c in cmds if c[:1] == ["run"] and "oscar-academy-oscar-cafe12345678" in c]
        self.assertEqual(len(oscar_runs), 1)
        joined = " ".join(oscar_runs[0])
        self.assertNotIn("organization-sop.json", joined)
        self.assertNotIn("/var/lib/oscar/extensions/sop", joined)

        snap = json.loads(snap_path.read_text(encoding="utf-8"))
        self.assertFalse(snap["orgSopConfigured"])

    def test_provision_with_valid_org_sop_mounts_ro_at_verified_extensions_path(self) -> None:
        sop_file = self._write_file(
            "site-organization-sop.json",
            json.dumps(_make_sample_sop()).encode("utf-8"),
        )
        resolved = os.path.realpath(str(sop_file))
        cmds, status_resp, pool_resp, snap_path = self._run_mocked_provision(str(sop_file))

        self.assertEqual(status_resp["status"], "ready")
        self.assertTrue(status_resp["orgSopConfigured"])
        self.assertTrue(pool_resp["orgSopConfigured"])

        # Host filesystem path must never leak in RPC responses or sessions.json.
        self.assertNotIn(resolved, json.dumps(status_resp))
        self.assertNotIn(resolved, json.dumps(pool_resp))
        snap_text = snap_path.read_text(encoding="utf-8")
        self.assertNotIn(resolved, snap_text)
        self.assertTrue(json.loads(snap_text)["orgSopConfigured"])

        # Dockerfile pre-creates /var/lib/oscar/extensions/sop owned by 10001:10001 (mode 0700),
        # eliminating the throwaway root chown init container on every trainee cold start.
        vol_inits = [c for c in cmds if c[:1] == ["run"] and "--entrypoint" in c and "/bin/sh" in c]
        self.assertEqual(len(vol_inits), 0, f"Unexpected throwaway chown init container: {vol_inits}")
        dockerfile_text = (REPO_ROOT / "dist" / "release" / "docker" / "oscar" / "Dockerfile").read_text(encoding="utf-8")
        self.assertIn("/var/lib/oscar/extensions/sop", dockerfile_text)

        # Exact read-only bind mount target verified against Dockerfile WORKDIR=/var/lib/oscar
        # + RuntimeExtensionsManager ("extensions") + SopPackManager ("sop/organization-sop.json").
        oscar_runs = [c for c in cmds if c[:1] == ["run"] and "oscar-academy-oscar-cafe12345678" in c]
        self.assertEqual(len(oscar_runs), 1)
        expected_mount = f"{resolved}:/var/lib/oscar/extensions/sop/organization-sop.json:ro"
        args = oscar_runs[0]
        mount_indices = [i for i, val in enumerate(args) if val == expected_mount]
        self.assertEqual(len(mount_indices), 1, f"Missing expected SOP bind mount {expected_mount} in {args}")
        self.assertEqual(args[mount_indices[0] - 1], "-v")

    def test_provision_with_invalid_org_sop_fails_safe_without_crashing(self) -> None:
        bad_files = [
            str(self.tmp_dir / "missing.json"),
            str(self._write_file("broken.json", b"{not valid json")),
            str(self._write_file("wrong.txt", b'{"organizationName":"WrongExt"}')),
            str(self._write_file("huge.json", b'{"organizationName":"Big","p":"' + (b"x" * 262200) + b'"}')),
        ]
        for bad in bad_files:
            cmds, status_resp, pool_resp, _ = self._run_mocked_provision(bad)
            self.assertEqual(status_resp["status"], "ready", f"Invalid SOP {bad} should not crash trainee boot")
            self.assertFalse(status_resp["orgSopConfigured"])
            self.assertFalse(pool_resp["orgSopConfigured"])
            oscar_runs = [c for c in cmds if c[:1] == ["run"] and "oscar-academy-oscar-cafe12345678" in c]
            self.assertEqual(len(oscar_runs), 1)
            self.assertNotIn("organization-sop.json", " ".join(oscar_runs[0]))


if __name__ == "__main__":
    unittest.main(verbosity=2)
