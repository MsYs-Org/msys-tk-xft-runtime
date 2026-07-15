from __future__ import annotations

import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / "scripts"


class RepositoryTests(unittest.TestCase):
    def test_lock_rows_are_strict_unique_and_complete(self) -> None:
        names: set[str] = set()
        rows = 0
        for raw in (ROOT / "sources.lock").read_text(encoding="utf-8").splitlines():
            if not raw or raw.startswith("#"):
                continue
            digest, size, name, url = raw.split()
            self.assertRegex(digest, r"^[0-9a-f]{64}$")
            self.assertGreater(int(size), 0)
            self.assertNotIn("/", name)
            self.assertTrue(url.startswith("https://"))
            self.assertNotIn(name, names)
            names.add(name)
            rows += 1
        self.assertEqual(rows, 6)

    def test_the_public_surface_is_one_entry_and_two_internal_scripts(self) -> None:
        self.assertEqual(
            {path.name for path in SCRIPTS.glob("*.sh")},
            {"install-target.sh", "build-target.sh", "pointer-target.sh"},
        )
        self.assertFalse((ROOT / "probe").exists())
        self.assertFalse((ROOT / "docs").exists())
        readme = (ROOT / "README.md").read_text(encoding="utf-8")
        self.assertIn("./scripts/install-target.sh root@192.168.1.215", readme)
        self.assertNotIn("scripts/fetch.sh", readme)
        self.assertNotIn("scripts/push-target.sh", readme)

    def test_scripts_do_not_use_package_or_external_service_managers(self) -> None:
        forbidden = re.compile(
            r"\b(?:apt|apt-get|apk|dnf|yum|pacman|pip|systemctl|dbus-send|dbus-daemon)\b"
        )
        for path in SCRIPTS.glob("*.sh"):
            text = path.read_text(encoding="utf-8")
            self.assertIsNone(forbidden.search(text), path)

    def test_locked_names_are_safe_tar_operands(self) -> None:
        for script_name in ("install-target.sh", "build-target.sh"):
            text = (SCRIPTS / script_name).read_text(encoding="utf-8")
            self.assertIn("*[!A-Za-z0-9._+-]*|*..*", text)
        install = (SCRIPTS / "install-target.sh").read_text(encoding="utf-8")
        self.assertIn('-cf "$cache_archive" -- "$@"', install)

    def test_build_is_isolated_and_has_no_duplicate_gui_probe(self) -> None:
        text = (SCRIPTS / "build-target.sh").read_text(encoding="utf-8")
        self.assertIn("$root/candidates/$candidate_id", text)
        self.assertIn("$root/evidence/$candidate_id", text)
        self.assertIn("--enable-xft=yes", text)
        self.assertIn("--reflink=auto", text)
        self.assertIn("test ! \"$base/bin/python3\" -ef", text)
        self.assertNotIn("cp -al", text)
        self.assertNotIn("tk_xft_probe", text)
        self.assertNotIn("font-doctor", text)
        self.assertNotIn("/opt/msys/current <-", text)
        self.assertIn('mv -T "$evidence_stage" "$evidence"', text)
        self.assertIn('mv -T "$candidate_stage" "$candidate"', text)
        self.assertIn("commit_complete=1", text)

    def test_build_never_writes_bytecode_and_rejects_cached_candidates(self) -> None:
        text = (SCRIPTS / "build-target.sh").read_text(encoding="utf-8")
        self.assertIn(
            'PYTHONDONTWRITEBYTECODE=1 "$base/bin/python3" -B -',
            text,
        )
        self.assertEqual(text.count('"$base/bin/python3"'), 3)
        self.assertIn("assert_no_python_cache \"$candidate_stage\"", text)
        self.assertIn("-type d -name __pycache__", text)
        self.assertIn("-name '*.pyc'", text)
        self.assertIn("-name '*.pyo'", text)
        self.assertLess(
            text.index('assert_no_python_cache "$candidate_stage"'),
            text.index('mv -T "$candidate_stage" "$candidate"'),
        )

    def test_stage_runs_the_maintained_doctor_once_and_does_not_activate(self) -> None:
        text = (SCRIPTS / "install-target.sh").read_text(encoding="utf-8")
        self.assertEqual(text.count("msys_tools.dev font-doctor"), 1)
        stage_tail = text.split('test "$#" -le 1', 1)[-1]
        self.assertIn("msys_tools.dev font-doctor", stage_tail)
        self.assertNotRegex(stage_tail, r"pointer-target\.sh['\"]?\s+activate")
        self.assertIn('echo "not activated;', stage_tail)
        self.assertIn("font-doctor.ok", stage_tail)
        self.assertIn(".msys-tk-xft-runtime.json", stage_tail)
        self.assertIn("msys.tk-xft-runtime.v1", stage_tail)
        self.assertIn('\\"font_doctor\\":\\"passed\\"', stage_tail)
        self.assertIn('MSYS_DEV_SSH_KEY="$identity"', stage_tail)

    def test_pointer_uses_one_active_generation_for_both_stable_links(self) -> None:
        text = (SCRIPTS / "pointer-target.sh").read_text(encoding="utf-8")
        self.assertIn("state/active/current", text)
        self.assertIn("state/active/previous", text)
        self.assertIn('mv -T "$active_new" "$state/active"', text)
        self.assertIn('../../../candidates/$next', text)
        self.assertIn("verified_candidate", text)
        self.assertIn("font-doctor.ok", text)
        self.assertNotIn("ln -sfn", text)

    @unittest.skipUnless(os.name == "posix", "requires POSIX symlink semantics")
    def test_activate_and_rollback_resolve_atomically_in_a_temp_root(self) -> None:
        with tempfile.TemporaryDirectory(prefix="msys-tk-xft-") as temporary:
            root = Path(temporary)
            for candidate in ("one", "two"):
                python = root / "candidates" / candidate / "bin" / "python3"
                python.parent.mkdir(parents=True)
                python.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
                python.chmod(0o755)
                build = root / "evidence" / candidate / "build.json"
                build.parent.mkdir(parents=True)
                build.write_text("{}\n", encoding="utf-8")
                marker = build.parent / "font-doctor.ok"
                marker.write_text("accepted\n", encoding="ascii")

            unverified_python = root / "candidates" / "unverified" / "bin" / "python3"
            unverified_python.parent.mkdir(parents=True)
            unverified_python.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            unverified_python.chmod(0o755)
            unverified_build = root / "evidence" / "unverified" / "build.json"
            unverified_build.parent.mkdir(parents=True)
            unverified_build.write_text("{}\n", encoding="utf-8")

            env = os.environ.copy()
            env.update(
                MSYS_TK_XFT_TEST_MODE="1",
                MSYS_TK_XFT_ROOT=str(root),
            )
            script = str(SCRIPTS / "pointer-target.sh")

            rejected = subprocess.run(
                ["sh", script, "activate", "unverified"],
                env=env,
                check=False,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            self.assertNotEqual(rejected.returncode, 0)
            self.assertIn("has not passed font-doctor", rejected.stderr)
            self.assertFalse((root / "current").exists())

            subprocess.run(["sh", script, "activate", "one"], env=env, check=True)
            subprocess.run(["sh", script, "activate", "two"], env=env, check=True)
            active_before = os.readlink(root / "state" / "active")
            self.assertEqual((root / "current").resolve(), root / "candidates" / "two")
            self.assertEqual((root / "previous").resolve(), root / "candidates" / "one")

            (root / "current").unlink()
            subprocess.run(["sh", script, "activate", "two"], env=env, check=True)
            self.assertEqual((root / "current").resolve(), root / "candidates" / "two")

            subprocess.run(["sh", script, "rollback"], env=env, check=True)
            active_after = os.readlink(root / "state" / "active")
            self.assertNotEqual(active_before, active_after)
            self.assertEqual((root / "current").resolve(), root / "candidates" / "one")
            self.assertEqual((root / "previous").resolve(), root / "candidates" / "two")


if __name__ == "__main__":
    unittest.main()
