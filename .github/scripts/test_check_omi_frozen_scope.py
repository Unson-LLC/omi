#!/usr/bin/env python3
"""Regression tests for the fail-closed frozen mobile scope gate."""
from __future__ import annotations

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import check_omi_frozen_scope as gate  # noqa: E402

SCRIPT = Path(gate.__file__).resolve()


def run_gate(paths: list[str]) -> tuple[int, str]:
    with tempfile.TemporaryDirectory() as td:
        f = Path(td) / "changed.txt"
        f.write_text("\n".join(paths) + ("\n" if paths else ""), encoding="utf-8")
        p = subprocess.run([sys.executable, str(SCRIPT), "--changed-files", str(f)], capture_output=True, text=True)
    return p.returncode, p.stdout


class ScopeGateTests(unittest.TestCase):
    def assertPass(self, paths):
        rc, out = run_gate(paths)
        self.assertEqual(rc, 0, out)
        self.assertIn("PASS", out)

    def assertFail(self, paths, text=None):
        rc, out = run_gate(paths)
        self.assertEqual(rc, 1, out)
        self.assertIn("FAIL", out)
        if text:
            self.assertIn(text, out)

    def test_pr20_mobile(self):
        self.assertPass(["app/lib/services/wals/ring_storage_sync.dart", "app/test/unit/ring_storage_sync_test.dart"])

    def test_pr21_mobile(self):
        self.assertPass(["app/test/services/brainbase_ingest/brainbase_r2_ingest_service_test.dart"])

    def test_gate_files(self):
        self.assertPass(sorted(gate.GATE_FILES))

    def test_backend_alone(self):
        self.assertFail(["backend/main.py"], "backend")

    def test_mixed_mobile_backend(self):
        self.assertFail(["app/lib/a.dart", "backend/main.py"], "backend")

    def test_backend_related_files(self):
        for p in [
            "package.json", "package-lock.json",
            ".github/workflows/backend-hermetic-e2e.yml",
            ".github/workflows/backend-x.yaml",
            ".github/workflows/gcp_backend.yml",
            ".github/workflows/desktop_backend_auto_dev.yml",
            ".github/workflows/jit_qa_x.yaml",
            ".github/actions/deploy-backend-stack/action.yml",
            ".github/actions/sync-backfill-lifecycle/action.yml",
        ]:
            with self.subTest(p=p):
                self.assertFail([p], "backend")

    def test_other_workflows_out_of_scope(self):
        self.assertFail([".github/workflows/mobile-app-checks.yml"], "out-of-scope")

    def test_non_mobile(self):
        for p in ["web/app/index.ts", "desktop/main.swift", "plugins/x.py", "README.md", "unknown.bin",
                  "docs/a.md", ".github/scripts/other.py", "application/x.dart", "app"]:
            with self.subTest(p=p):
                self.assertFail([p], "out-of-scope")

    def test_undetermined(self):
        self.assertFail([], "undetermined")
        for p in ["app/../backend/x.py", "/etc/passwd", "app/a\x01.dart", '"app/x.dart"',
                  "app\\x.dart", "   ", "app/./x.dart"]:
            with self.subTest(p=p):
                self.assertFail([p], "undetermined")

    def test_missing_file(self):
        p = subprocess.run([sys.executable, str(SCRIPT), "--changed-files", "/nonexistent/x"], capture_output=True, text=True)
        self.assertEqual(p.returncode, 1)

    def test_bad_utf8(self):
        with tempfile.TemporaryDirectory() as td:
            f = Path(td) / "c.txt"
            f.write_bytes(b"app/\xff.dart\n")
            p = subprocess.run([sys.executable, str(SCRIPT), "--changed-files", str(f)], capture_output=True, text=True)
        self.assertEqual(p.returncode, 1)

    def test_git_failure_and_empty_refs(self):
        with tempfile.TemporaryDirectory() as td:
            for args in (["--base", "nope", "--head", "HEAD"], []):
                p = subprocess.run([sys.executable, str(SCRIPT), *args], capture_output=True, text=True, cwd=td)
                self.assertEqual(p.returncode, 1, p.stdout)


class GitIntegrationTests(unittest.TestCase):
    def git(self, cwd, *a):
        subprocess.run(["git", *a], cwd=cwd, check=True, capture_output=True, text=True)

    def run_diff(self, cwd, base):
        return subprocess.run([sys.executable, str(SCRIPT), "--base", base, "--head", "HEAD"],
                              cwd=cwd, capture_output=True, text=True)

    def test_rename_backend_to_app_detected(self):
        with tempfile.TemporaryDirectory() as td:
            g = lambda *a: self.git(td, *a)
            g("init", "-q", "-b", "main")
            g("config", "user.email", "t@example.com")
            g("config", "user.name", "t")
            (Path(td) / "backend").mkdir()
            (Path(td) / "backend/foo.py").write_text("print(1)\n" * 20)
            g("add", "-A"); g("commit", "-qm", "base")
            g("checkout", "-qb", "feat")
            (Path(td) / "app").mkdir()
            g("mv", "backend/foo.py", "app/foo.py")
            g("commit", "-qam", "rename")
            p = self.run_diff(td, "main")
            self.assertEqual(p.returncode, 1, p.stdout)
            self.assertIn("backend/foo.py", p.stdout)

    def test_mobile_only_diff_passes(self):
        with tempfile.TemporaryDirectory() as td:
            g = lambda *a: self.git(td, *a)
            g("init", "-q", "-b", "main")
            g("config", "user.email", "t@example.com")
            g("config", "user.name", "t")
            g("commit", "-q", "--allow-empty", "-m", "base")
            g("checkout", "-qb", "feat")
            (Path(td) / "app").mkdir()
            (Path(td) / "app/a.dart").write_text("x\n")
            g("add", "-A"); g("commit", "-qm", "m")
            p = self.run_diff(td, "main")
            self.assertEqual(p.returncode, 0, p.stdout)


if __name__ == "__main__":
    unittest.main()
