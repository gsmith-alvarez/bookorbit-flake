"""Offline tests for update.py hash parsing and fallback logic."""

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
if (ROOT / "scripts").is_dir():
    sys.path.insert(0, str(ROOT / "scripts"))

import update  # noqa: E402

SAMPLE_HASH = "sha256-5J3axHZsGDFgnaJ31Nw50bW/byM92DkUZOGdkd6nAIM="
OTHER_HASH = "sha256-FTniqwipCsim+AF0cT5dPvKsUFPldui66FW6X4Oh1S0="


class TestPnpmHashParsing(unittest.TestCase):
    def test_classic_single_line(self):
        stderr = (
            "error: hash mismatch in fixed-output derivation '/nix/store/foo.drv': "
            f"specified: {update.SENTINEL_HASH} got: {SAMPLE_HASH}"
        )
        self.assertEqual(update.parse_pnpm_hash(stderr), SAMPLE_HASH)

    def test_multiline_specified_and_got_with_different_fake_hash(self):
        stderr = (
            "error: hash mismatch in fixed-output derivation '/nix/store/foo.drv':\n"
            "  specified: sha256-0000000000000000000000000000000000000000000000000000\n"
            f"        got:    {SAMPLE_HASH}\n"
        )
        self.assertEqual(update.parse_pnpm_hash(stderr), SAMPLE_HASH)

    def test_newline_after_got_and_actual_label(self):
        stderr_got = f"hash mismatch:\n  got:\n    {SAMPLE_HASH}\n"
        stderr_actual = f"specified: sha256-fake\nactual: {OTHER_HASH}\n"
        self.assertEqual(update.parse_pnpm_hash(stderr_got), SAMPLE_HASH)
        self.assertEqual(update.parse_pnpm_hash(stderr_actual), OTHER_HASH)

    def test_internal_json_with_ansi_and_split_records(self):
        lines = [
            json.dumps({"action": "start", "id": 1, "text": "building pnpmDeps"}),
            json.dumps({
                "action": "result",
                "id": 1,
                "type": 101,
                "fields": [f"noisy log line got: {OTHER_HASH}"],
            }),
            json.dumps({
                "action": "msg",
                "level": 0,
                "msg": "\x1b[31;1merror:\x1b[0m hash mismatch in fixed-output derivation:",
            }),
            json.dumps({
                "action": "msg",
                "level": 0,
                "msg": f"  specified: sha256-short",
            }),
            json.dumps({
                "action": "msg",
                "level": 0,
                "msg": f"        got: \x1b[1m{SAMPLE_HASH}\x1b[0m",
            }),
        ]
        stderr = "\n".join(f"@nix {line}" for line in lines)
        self.assertEqual(update.parse_pnpm_hash(stderr), SAMPLE_HASH)

    def test_malformed_nix_json_falls_back_to_plain_text(self):
        stderr = f"@nix {{not-json got: {SAMPLE_HASH}\n"
        self.assertEqual(update.parse_pnpm_hash(stderr), SAMPLE_HASH)

    def test_rejects_missing_hash(self):
        with self.assertRaises(ValueError):
            update.parse_pnpm_hash("error: build failed with no hash info\n")

    def test_rejects_invalid_hashes(self):
        cases = [
            f"got: sha256-not-valid-base64!!!",
            f"got: sha256-AAAA=",  # too short
            f"got: {SAMPLE_HASH}EXTRA",  # trailing garbage
            f"got: {SAMPLE_HASH}=",  # extra padding
            f"got: sha256-5J3axHZsGDFgnaJ31Nw50bW/byM92DkUZOGdkd6nAIN=",  # non-zero pad bits
            f"got: sha256-{'B' * 44}",  # 33 bytes decoded
        ]
        for stderr in cases:
            with self.subTest(stderr=stderr):
                with self.assertRaises(ValueError):
                    update.parse_pnpm_hash(stderr)

    def test_rejects_dummy_sentinel(self):
        stderr = f"specified: sha256-fake\ngot: {update.SENTINEL_HASH}\n"
        with self.assertRaises(ValueError):
            update.parse_pnpm_hash(stderr)

    def test_rejects_ambiguous_distinct_hashes(self):
        stderr = f"got: {SAMPLE_HASH}\nactual: {OTHER_HASH}\n"
        with self.assertRaises(ValueError):
            update.parse_pnpm_hash(stderr)

    def test_pnpm_hash_invokes_internal_json_and_verify(self):
        fake_stderr = "@nix " + json.dumps({
            "action": "msg",
            "level": 0,
            "msg": f"error: hash mismatch\n  got: {SAMPLE_HASH}",
        })
        completed = subprocess.CompletedProcess(
            args=["nix"], returncode=1, stdout="", stderr=fake_stderr
        )
        with mock.patch.object(update.subprocess, "run", return_value=completed) as run_mock:
            self.assertEqual(update.pnpm_hash(cwd=ROOT), SAMPLE_HASH)
        args = run_mock.call_args.args[0]
        self.assertIn("--log-format", args)
        self.assertIn("internal-json", args)

        ok = subprocess.CompletedProcess(args=["nix"], returncode=0, stdout="", stderr="")
        with mock.patch.object(update.subprocess, "run", return_value=ok):
            with self.assertRaises(SystemExit):
                update.pnpm_hash(cwd=ROOT)

    def test_main_restores_pins_and_lock_when_verify_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            pins_path = tmp_path / "pins.json"
            lock_path = tmp_path / "flake.lock"
            initial_pins = json.dumps({
                "bookorbit": {
                    "version": "3.13.0",
                    "hash": OTHER_HASH,
                    "pnpmHash": OTHER_HASH,
                    "fallback": {
                        "pullRequest": 600080,
                        "untilVersion": "3.13.0",
                        "rev": "1088aff1903802173a67f563223231948604cb89",
                        "hash": OTHER_HASH,
                    },
                },
                "plugins": {},
            }, indent=2) + "\n"
            initial_lock = '{"nodes": {"v": 1}}\n'
            pins_path.write_text(initial_pins)
            lock_path.write_text(initial_lock)

            def fake_run(cmd, cwd=None, check=False, stderr=None, text=False):
                if cmd[:3] == ["nix", "flake", "update"]:
                    lock_path.write_text('{"nodes": {"v": 2}}\n')
                    return subprocess.CompletedProcess(cmd, 0, "", "")
                raise AssertionError(f"Unexpected subprocess call: {cmd}")

            with (
                mock.patch.object(update, "ROOT", tmp_path),
                mock.patch.object(update, "PINS", pins_path),
                mock.patch.object(update, "LOCK", lock_path),
                mock.patch.object(update, "get_json", side_effect=AssertionError("Must not query BookOrbit releases")),
                mock.patch.object(update, "update_fallback", return_value=False),
                mock.patch.object(update, "native_recipe", return_value={
                    "version": "3.10.0",
                    "pnpmHash": OTHER_HASH,
                }),
                mock.patch.object(update, "pnpm_hash", return_value=SAMPLE_HASH),
                mock.patch.object(update, "verify_pnpm_deps", side_effect=SystemExit("bad hash")),
                mock.patch.object(update.subprocess, "run", side_effect=fake_run),
            ):
                with self.assertRaises(SystemExit):
                    update.main()

            self.assertEqual(pins_path.read_text(), initial_pins)
            self.assertEqual(lock_path.read_text(), initial_lock)

    def test_main_skips_bookorbit_when_absent_from_pins(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            pins_path = tmp_path / "pins.json"
            lock_path = tmp_path / "flake.lock"
            initial_pins = json.dumps({"plugins": {}}, indent=2) + "\n"
            pins_path.write_text(initial_pins)
            lock_path.write_text('{"nodes": {"v": 1}}\n')

            def fake_run(cmd, cwd=None, check=False, stderr=None, text=False):
                if cmd[:3] == ["nix", "flake", "update"]:
                    lock_path.write_text('{"nodes": {"v": 2}}\n')
                    return subprocess.CompletedProcess(cmd, 0, "", "")
                raise AssertionError(f"Unexpected subprocess call: {cmd}")

            with (
                mock.patch.object(update, "ROOT", tmp_path),
                mock.patch.object(update, "PINS", pins_path),
                mock.patch.object(update, "LOCK", lock_path),
                mock.patch.object(update, "native_recipe", side_effect=AssertionError("Should not probe native_recipe")),
                mock.patch.object(update, "pnpm_hash", side_effect=AssertionError("Should not probe pnpm_hash")),
                mock.patch.object(update, "verify_pnpm_deps", side_effect=AssertionError("Should not verify pnpmDeps")),
                mock.patch.object(update.subprocess, "run", side_effect=fake_run),
            ):
                update.main()

            self.assertEqual(pins_path.read_text(), initial_pins)
            self.assertEqual(lock_path.read_text(), '{"nodes": {"v": 2}}\n')


class TestUpdateFallback(unittest.TestCase):
    def test_removes_bookorbit_pin_when_native_catches_up(self):
        pins = {
            "bookorbit": {
                "version": "3.13.0",
                "fallback": {
                    "pullRequest": 600080,
                    "untilVersion": "3.13.0",
                    "rev": "1088aff1903802173a67f563223231948604cb89",
                    "hash": OTHER_HASH,
                },
            },
            "plugins": {},
        }
        changed = update.update_fallback(pins, {"version": "3.13.0", "pnpmHash": SAMPLE_HASH})
        self.assertTrue(changed)
        self.assertNotIn("bookorbit", pins)

    def test_removes_bookorbit_pin_when_native_exceeds_until_version(self):
        pins = {
            "bookorbit": {
                "version": "3.13.0",
                "fallback": {
                    "pullRequest": 600080,
                    "untilVersion": "3.13.0",
                    "rev": "1088aff1903802173a67f563223231948604cb89",
                    "hash": OTHER_HASH,
                },
            },
            "plugins": {},
        }
        changed = update.update_fallback(pins, {"version": "3.14.0", "pnpmHash": SAMPLE_HASH})
        self.assertTrue(changed)
        self.assertNotIn("bookorbit", pins)

    def test_removes_bookorbit_pin_without_fallback(self):
        pins = {"bookorbit": {"version": "3.13.0"}, "plugins": {}}
        self.assertTrue(update.update_fallback(pins, {"version": "3.10.0"}))
        self.assertNotIn("bookorbit", pins)

    def test_noop_without_bookorbit_pin(self):
        pins = {"plugins": {}}
        self.assertFalse(update.update_fallback(pins, {"version": "3.13.0"}))


if __name__ == "__main__":
    unittest.main()
