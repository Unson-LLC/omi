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

    def test_gate_files_fixed_set(self):
        self.assertEqual(len(gate.GATE_FILES), 5)
        self.assertIn(".github/workflows/omi-frozen-mobile-scope-gate.yml", gate.GATE_FILES)

    def test_pure_app_many(self):
        self.assertPass(["app/lib/foo.dart", "app/pubspec.yaml", "app/ios/Runner/Info.plist"])

    def test_gate_four_files_and_workflow(self):
        four = [f for f in sorted(gate.GATE_FILES) if not f.startswith(".github/workflows/")]
        self.assertEqual(len(four), 4)
        self.assertPass(four)
        self.assertPass([".github/workflows/omi-frozen-mobile-scope-gate.yml"])
        self.assertPass(four + [".github/workflows/omi-frozen-mobile-scope-gate.yml"])

    def test_gate_mixed_with_app_denied(self):
        for g in sorted(gate.GATE_FILES):
            with self.subTest(g=g):
                self.assertFail([g, "app/lib/foo.dart"], "gate-file-mixed-denied")

    def test_gate_mixed_with_backend_and_others_denied(self):
        for other in ["backend/foo.py", "README.md", "app/../x", ".github/workflows/other.yml"]:
            with self.subTest(other=other):
                self.assertFail(["UNSON_FORK_FREEZE.md", other], "gate-file-mixed-denied")
        self.assertFail(sorted(gate.GATE_FILES) + ["app/lib/foo.dart"], "gate-file-mixed-denied")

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


class BaseRecheckTests(unittest.TestCase):
    """--base re-runs the base ref's copy of the script, so a PR cannot weaken its own judge."""

    REL = ".github/scripts/check_omi_frozen_scope.py"
    WEAKEN = "\nclassify = lambda p: (MOBILE_ONLY, 'weakened')\n"

    def weakened_text(self):
        text = SCRIPT.read_text(encoding="utf-8")
        marker = 'if __name__ == "__main__":'
        return text.replace(marker, self.WEAKEN + marker)

    def git(self, cwd, *a):
        return subprocess.run(["git", *a], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()

    def init_repo(self, td, base_has_script=True):
        td = Path(td)
        self.git(td, "init", "-q", "-b", "main")
        self.git(td, "config", "user.email", "t@example.com")
        self.git(td, "config", "user.name", "t")
        (td / ".github/scripts").mkdir(parents=True)
        if base_has_script:
            (td / self.REL).write_text(SCRIPT.read_text(encoding="utf-8"), encoding="utf-8")
        else:
            (td / "README.md").write_text("x\n")
        self.git(td, "add", "-A")
        self.git(td, "commit", "-qm", "base")
        self.git(td, "checkout", "-qb", "feat")
        return td

    def commit(self, td, files: dict[str, str]):
        for rel, text in files.items():
            f = Path(td) / rel
            f.parent.mkdir(parents=True, exist_ok=True)
            f.write_text(text, encoding="utf-8")
        self.git(td, "add", "-A")
        self.git(td, "commit", "-qm", "change")

    def run_head(self, td, *args):
        script = Path(td) / self.REL
        return subprocess.run([sys.executable, str(script if script.exists() else SCRIPT), *args],
                              cwd=td, capture_output=True, text=True)

    def test_base_script_catches_weakened_head_with_backend(self):
        with tempfile.TemporaryDirectory() as td:
            self.init_repo(td)
            self.commit(td, {self.REL: self.weakened_text(), "backend/foo.py": "x\n"})
            alone = self.run_head(td, "--base", "main", "--no-base-recheck")
            self.assertEqual(alone.returncode, 0, alone.stdout)  # the hole: head judges itself
            p = self.run_head(td, "--base", "main")
            self.assertEqual(p.returncode, 1, p.stdout)
            self.assertIn("[base-recheck]", p.stdout)
            self.assertIn("backend/foo.py", p.stdout)

    def test_base_script_catches_weakened_head_gate_plus_app(self):
        with tempfile.TemporaryDirectory() as td:
            self.init_repo(td)
            self.commit(td, {self.REL: self.weakened_text(), "app/lib/foo.dart": "x\n"})
            p = self.run_head(td, "--base", "main")
            self.assertEqual(p.returncode, 1, p.stdout)
            self.assertIn("gate-file-mixed-denied", p.stdout)
            self.assertIn("[base-recheck]", p.stdout)

    def test_base_recheck_pass_for_pure_app(self):
        with tempfile.TemporaryDirectory() as td:
            self.init_repo(td)
            self.commit(td, {"app/lib/foo.dart": "x\n"})
            p = self.run_head(td, "--base", "main")
            self.assertEqual(p.returncode, 0, p.stdout)
            self.assertIn("[base-recheck] base-script evaluation passed", p.stdout)

    def test_base_script_absent_passes_with_note(self):
        with tempfile.TemporaryDirectory() as td:
            self.init_repo(td, base_has_script=False)
            self.commit(td, {self.REL: SCRIPT.read_text(encoding="utf-8")})
            p = self.run_head(td, "--base", "main")
            self.assertEqual(p.returncode, 0, p.stdout)
            self.assertIn("base-script-absent", p.stdout)
            self.assertIn("evaluated with head script", p.stdout)

    def test_base_script_absent_still_fails_on_backend(self):
        with tempfile.TemporaryDirectory() as td:
            self.init_repo(td, base_has_script=False)
            self.commit(td, {"backend/foo.py": "x\n"})
            p = self.run_head(td, "--base", "main", "--head", "HEAD")
            self.assertEqual(p.returncode, 1, p.stdout)

    def test_invalid_base_ref_fails_closed(self):
        with tempfile.TemporaryDirectory() as td:
            self.init_repo(td)
            self.commit(td, {"app/lib/foo.dart": "x\n"})
            p = self.run_head(td, "--base", "no-such-ref")
            self.assertEqual(p.returncode, 1, p.stdout)
            listing = Path(td) / "c.txt"
            listing.write_text("app/lib/foo.dart\n")
            p = self.run_head(td, "--base", "no-such-ref", "--changed-files", str(listing))
            self.assertEqual(p.returncode, 1, p.stdout)
            self.assertIn("undetermined", p.stdout)

    def test_base_with_changed_files_uses_base_script(self):
        with tempfile.TemporaryDirectory() as td:
            self.init_repo(td)
            self.commit(td, {self.REL: self.weakened_text()})
            listing = Path(td) / "c.txt"
            listing.write_text("backend/foo.py\n")
            ok = self.run_head(td, "--changed-files", str(listing))
            self.assertEqual(ok.returncode, 0, ok.stdout)  # weakened head alone passes
            p = self.run_head(td, "--base", "main", "--changed-files", str(listing))
            self.assertEqual(p.returncode, 1, p.stdout)
            self.assertIn("[base-recheck]", p.stdout)
            listing.write_text("app/lib/foo.dart\n")
            p = self.run_head(td, "--base", "main", "--changed-files", str(listing))
            self.assertEqual(p.returncode, 0, p.stdout)

    def test_no_base_recheck_skips_base(self):
        with tempfile.TemporaryDirectory() as td:
            self.init_repo(td)
            listing = Path(td) / "c.txt"
            listing.write_text("app/lib/foo.dart\n")
            p = self.run_head(td, "--base", "no-such-ref", "--no-base-recheck", "--changed-files", str(listing))
            self.assertEqual(p.returncode, 0, p.stdout)
            self.assertNotIn("[base-recheck]", p.stdout)


if __name__ == "__main__":
    unittest.main()
