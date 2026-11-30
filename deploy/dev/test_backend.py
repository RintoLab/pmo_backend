import json
from pathlib import Path
import tempfile
import unittest

from backend import locked_tidewave_version, mapped_port, read_json, update_binding, validate_identity


class PortTest(unittest.TestCase):
    def test_only_one_loopback_mapping_is_valid(self):
        self.assertEqual(mapped_port("127.0.0.1:32769"), 32769)
        for address in ("", "127.0.0.1:0", "127.0.0.1:65536", "0.0.0.0:32769",
                        "[::1]:32769", "127.0.0.1:32769\n127.0.0.1:32770"):
            with self.subTest(address=address), self.assertRaises(ValueError):
                mapped_port(address)


class BindingTest(unittest.TestCase):
    def test_update_and_revoke_one_role_preserve_other_roles(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "bindings.json"
            update_binding(path, "a", {"port": 32769})
            update_binding(path, "b", {"port": 32770})
            update_binding(path, "a", {"port": 32771})
            self.assertEqual(read_json(path), {"roles": {"a": {"port": 32771}, "b": {"port": 32770}}})
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            update_binding(path, "a", None)
            self.assertEqual(read_json(path), {"roles": {"b": {"port": 32770}}})

    def test_rejects_unsafe_or_malformed_file_without_replacing_it(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "bindings.json"
            path.write_text('{"roles":[]}')
            path.chmod(0o644)
            with self.assertRaisesRegex(ValueError, "Not a private file"):
                update_binding(path, "a", {})
            path.chmod(0o600)
            with self.assertRaisesRegex(ValueError, "Invalid roles"):
                update_binding(path, "a", {})
            self.assertEqual(path.read_text(), '{"roles":[]}')
            symlink = path.with_suffix(".link")
            symlink.symlink_to(path)
            with self.assertRaises(OSError):
                update_binding(symlink, "a", {})


class IdentityTest(unittest.TestCase):
    def test_reads_version_from_the_selected_lock(self):
        for version in ("0.8.0", "0.9.2"):
            line = f'  "tidewave": {{:hex, :tidewave, "{version}", "hash"}},'
            with self.subTest(version=version):
                self.assertEqual(locked_tidewave_version("%{\n" + line + "\n}"), version)
        for invalid in ("", line + "\n" + line):
            with self.assertRaisesRegex(ValueError, "Expected one Hex Tidewave"):
                locked_tidewave_version(invalid)

    def test_requires_matching_instance_sha_container_and_version(self):
        record = {"sha": "9" * 40, "container_id": "e" * 64, "instance_id": "a"}
        identity = {"sha": "9" * 40, "hostname": "e" * 12, "instance_id": "a", "tidewave": "0.8.0"}

        def reply(value, success=True):
            return {"jsonrpc": "2.0", "id": 1, "result": {"content": [
                {"type": "text", "text": json.dumps({"result": value, "success": success})}
            ]}}

        validate_identity(reply(identity), record, "0.8.0")
        upgraded = identity | {"tidewave": "0.9.2"}
        validate_identity(reply(upgraded), record, "0.9.2")
        for key, wrong in (("instance_id", "b"), ("sha", "a" * 40), ("hostname", "a" * 12),
                           ("tidewave", "0.8.0")):
            with self.subTest(field=key), self.assertRaisesRegex(ValueError, f"snapshot: {key}"):
                validate_identity(reply(upgraded | {key: wrong}), record, "0.9.2")
        with self.assertRaisesRegex(ValueError, "Unexpected Tidewave"):
            validate_identity(reply(upgraded, success=False), record, "0.9.2")
        with self.assertRaisesRegex(ValueError, "Unexpected Tidewave"):
            validate_identity({"error": "tool missing"}, record, "0.9.2")


if __name__ == "__main__":
    unittest.main()
