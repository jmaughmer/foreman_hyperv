#!/usr/bin/env python3
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "tools/bootdisk_seam_check.py"


class BootdiskSeamCheckTest(unittest.TestCase):
    def make_tree(self, root: Path, production: str, test: str) -> None:
        production_path = root / "app/models/foreman_hyperv/bootdisk_provisioning.rb"
        production_path.parent.mkdir(parents=True)
        production_path.write_text(production, encoding="utf-8")
        test_path = root / "test/models/example_test.rb"
        test_path.parent.mkdir(parents=True)
        test_path.write_text(test, encoding="utf-8")

    def run_check(self, root: Path) -> subprocess.CompletedProcess:
        return subprocess.run(
            [sys.executable, str(SCRIPT), str(root)],
            check=False,
            capture_output=True,
            text=True,
        )

    def test_accepts_coordinator_seam(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.make_tree(
                root,
                "def refuse_transfer!(vm_id)\n  bootdisk_ride.active?(vm_id)\nend\n",
                "cr.stubs(:bootdisk_ride).returns(stub(active?: nil, abandon: nil))\n",
            )
            result = self.run_check(root)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_rejects_retired_ticket_double(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.make_tree(
                root,
                "def refuse_transfer!(vm_id)\n  bootdisk_ride.active?(vm_id)\nend\n",
                "cr.stubs(:bootdisk_ticket).returns(nil)\n",
            )
            result = self.run_check(root)
            self.assertEqual(result.returncode, 1)
            self.assertIn("stale test doubles of retired methods", result.stdout)

    def test_rejects_every_retired_double(self) -> None:
        for name in ("live_bootdisk_ticket", "abandon_bootdisk_ride", "abandon_bootdisk_ride!",
                     "write_bootdisk_alias", "scvmm_finish_read_ready"):
            with self.subTest(name=name), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                self.make_tree(root, "bootdisk_ride.active?(vm_id)\n", f"cr.expects(:{name}).with(1)\n")
                result = self.run_check(root)
                self.assertEqual(result.returncode, 1)
                self.assertIn("stale test doubles", result.stdout)

    def test_rejects_a_missing_production_file(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            result = self.run_check(Path(directory))
            self.assertEqual(result.returncode, 1)
            self.assertIn("is missing", result.stdout)

    def test_rejects_missing_coordinator_call(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.make_tree(root, "def refuse_transfer!(vm_id)\n  nil\nend\n", "")
            result = self.run_check(root)
            self.assertEqual(result.returncode, 1)
            self.assertIn("must call bootdisk_ride.active?", result.stdout)


if __name__ == "__main__":
    unittest.main()
