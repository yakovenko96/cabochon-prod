import copy
import importlib.util
import tempfile
import unittest
import zipfile
from pathlib import Path

spec = importlib.util.spec_from_file_location("check_upgrade", Path(__file__).parents[1] / "check_upgrade.py")
guard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(guard)


class TestUpgradeGuard(unittest.TestCase):
    def setUp(self):
        self.before = {"tables": {
            "cabochon_stone_lot": {"rows": {"1": "original-stock"}},
            "cabochon_manufacturing_movement": {"rows": {"10": "original-movement"}},
            "cabochon_audit_log": {"rows": {"20": "original-audit"}},
            "cabochon_movement_operation_rel": {"rows": ["original-route"]},
        }, "files": {"ab/file": "original-file"}, "missing_attachments": []}
        self.after = copy.deepcopy(self.before)

    def errors(self):
        return guard.compare(self.before, self.after)[0]

    def test_rejects_lost_original_row(self):
        del self.after["tables"]["cabochon_stone_lot"]["rows"]["1"]
        self.assertTrue(self.errors())

    def test_rejects_changed_original_movement(self):
        self.after["tables"]["cabochon_manufacturing_movement"]["rows"]["10"] = "changed-weight"
        self.assertTrue(self.errors())

    def test_accepts_append_only_audit(self):
        self.after["tables"]["cabochon_audit_log"]["rows"]["21"] = "new-audit"
        self.assertFalse(self.errors())

    def test_rejects_unexplained_new_movements(self):
        self.after["tables"]["cabochon_manufacturing_movement"]["rows"]["11"] = "new-movement"
        self.assertTrue(self.errors())

    def test_rejects_lost_route_relation(self):
        self.after["tables"]["cabochon_movement_operation_rel"]["rows"] = []
        self.assertTrue(self.errors())

    def test_rejects_changed_or_removed_filestore_file(self):
        self.after["files"] = {}
        self.assertTrue(self.errors())
        self.after["files"] = {"ab/file": "corrupted-file"}
        self.assertTrue(self.errors())

    def test_only_exact_approved_stock_change_is_accepted(self):
        self.before["tables"]["cabochon_stone_lot"]["approved_rows"] = {"1": "approved-total"}
        self.after["tables"]["cabochon_stone_lot"]["rows"]["1"] = "approved-total"
        self.assertFalse(self.errors())
        self.after["tables"]["cabochon_stone_lot"]["rows"]["1"] = "arbitrary-total"
        self.assertTrue(self.errors())

    def test_binary_hash_is_independent_of_memory_address(self):
        self.assertEqual(guard.digest(memoryview(b"company-logo")), guard.digest(bytes(b"company-logo")))
        self.assertNotEqual(guard.digest(b"company-logo"), guard.digest(b"another-logo"))

    def test_backup_requires_the_actual_filestore_bytes(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "attachment"
            source.write_bytes(b"customer attachment")
            archive = root / "backup.zip"
            with zipfile.ZipFile(archive, "w") as output:
                output.writestr("dump.sql", "SELECT 1;")
                output.writestr("manifest.json", "{}")
                output.writestr("filestore/ab/file", source.read_bytes())
            guard.check_backup(archive, {"ab/file": guard.file_digest(source)})
            with self.assertRaises(RuntimeError):
                guard.check_backup(archive, {"ab/file": "different hash"})
            with self.assertRaises(KeyError):
                guard.check_backup(archive, {"missing/file": guard.file_digest(source)})


if __name__ == "__main__":
    unittest.main()
