"""Offline tests for CI workflows, update.py hash/fallback logic, and cache retention."""

import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))

import cache_retention  # noqa: E402
import update  # noqa: E402

SAMPLE_HASH = "sha256-5J3axHZsGDFgnaJ31Nw50bW/byM92DkUZOGdkd6nAIM="
OTHER_HASH = "sha256-FTniqwipCsim+AF0cT5dPvKsUFPldui66FW6X4Oh1S0="
EXPECTED_SUBSTITUTER = "https://github.com/gsmith-alvarez/bookorbit-flake/releases/download/nix-cache"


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


class TestCacheRetention(unittest.TestCase):
    def test_legacy_adoption_on_first_run(self):
        existing = [
            "nix-cache-info",
            "old1.narinfo",
            "old1.nar.zst",
            "shared.narinfo",
            "shared.nar.zst",
            "unrelated-notes.txt",
        ]
        manifest, delete_order = cache_retention.plan_retention(
            prior_manifest=None,
            existing_assets=existing,
            sha="sha1",
            paths=["/nix/store/new1"],
            current_assets=["new1.narinfo", "new1.nar.zst", "shared.narinfo", "shared.nar.zst"],
            keep=5,
            published_at="2026-12-20T00:00:00Z",
        )
        self.assertEqual([g["sha"] for g in manifest["generations"]], ["legacy", "sha1"])
        self.assertEqual(
            manifest["generations"][0]["assets"],
            ["old1.nar.zst", "old1.narinfo", "shared.nar.zst", "shared.narinfo"],
        )
        self.assertEqual(delete_order, [])

    def test_first_run_empty_release_has_no_legacy_entry(self):
        manifest, delete_order = cache_retention.plan_retention(
            prior_manifest=None,
            existing_assets=[],
            sha="sha1",
            paths=["/nix/store/new1"],
            current_assets=["new1.narinfo", "new1.nar.zst"],
            keep=5,
            published_at="2026-12-20T00:00:00Z",
        )
        self.assertEqual([g["sha"] for g in manifest["generations"]], ["sha1"])
        self.assertEqual(delete_order, [])

    def test_windowing_shared_assets_protected_and_delete_order(self):
        existing = [
            "nix-cache-info",
            "cache-generations.json",
            "extra-user-file.txt",
            "old1.narinfo",
            "old1.nar.zst",
            "old2.narinfo",
            "old2.nar.xz",
            "shared-with-new.narinfo",
            "shared-with-new.nar.zst",
            "g2.narinfo",
            "g2.nar.zst",
            "g3.narinfo",
            "g3.nar.zst",
        ]
        prior = None
        for idx, (sha, assets) in enumerate([
            ("sha1", ["old2.narinfo", "old2.nar.xz", "shared-with-new.narinfo", "shared-with-new.nar.zst"]),
            ("sha2", ["g2.narinfo", "g2.nar.zst"]),
            ("sha3", ["g3.narinfo", "g3.nar.zst"]),
        ]):
            prior, deleted = cache_retention.plan_retention(
                prior_manifest=prior,
                existing_assets=existing,
                sha=sha,
                paths=[f"/nix/store/{sha}"],
                current_assets=assets,
                keep=3,
                published_at=f"2026-12-2{idx}T00:00:00Z",
            )
            if idx == 0:
                self.assertEqual(deleted, [])
            elif idx == 1:
                # [legacy, sha1, sha2] fills keep=3; nothing evicted yet.
                self.assertEqual(deleted, [])
            elif idx == 2:
                # [sha1, sha2, sha3] evicts legacy; old1 is unreferenced,
                # while old2 and shared-with-new are still referenced by sha1.
                self.assertEqual(deleted, ["old1.narinfo", "old1.nar.zst"])

        # sha4 evicts sha1 -> old2 is deleted (.narinfo before .nar.xz),
        # while shared-with-new stays preserved because sha4 uses it.
        updated, deleted = cache_retention.plan_retention(
            prior_manifest=prior,
            existing_assets=existing + ["g4.narinfo", "g4.nar.zst"],
            sha="sha4",
            paths=["/nix/store/sha4"],
            current_assets=[
                "g4.narinfo",
                "g4.nar.zst",
                "shared-with-new.narinfo",
                "shared-with-new.nar.zst",
                "nix-cache-info",
                "cache-generations.json",
            ],
            keep=3,
            published_at="2026-12-24T00:00:00Z",
        )
        self.assertEqual([g["sha"] for g in updated["generations"]], ["sha2", "sha3", "sha4"])
        self.assertEqual(
            deleted,
            ["old1.narinfo", "old2.narinfo", "old1.nar.zst", "old2.nar.xz"],
        )
        self.assertNotIn("shared-with-new.narinfo", deleted)
        self.assertNotIn("shared-with-new.nar.zst", deleted)
        self.assertNotIn("nix-cache-info", deleted)
        self.assertNotIn("cache-generations.json", deleted)
        self.assertNotIn("extra-user-file.txt", deleted)
        # Protected assets must not appear in manifest generation entries either.
        for gen in updated["generations"]:
            self.assertNotIn("nix-cache-info", gen["assets"])
            self.assertNotIn("cache-generations.json", gen["assets"])

    def test_same_sha_replaces_instead_of_evicting(self):
        prior = {
            "version": 1,
            "generations": [
                {"sha": "sha1", "published_at": "t1", "paths": ["/nix/store/a"], "assets": ["a.narinfo", "a.nar.zst"]},
                {"sha": "sha2", "published_at": "t2", "paths": ["/nix/store/b"], "assets": ["b.narinfo", "b.nar.zst"]},
            ],
        }
        updated, deleted = cache_retention.plan_retention(
            prior_manifest=prior,
            existing_assets=["a.narinfo", "a.nar.zst", "b.narinfo", "b.nar.zst"],
            sha="sha2",
            paths=["/nix/store/b"],
            current_assets=["b.narinfo", "b.nar.zst"],
            keep=2,
            published_at="t3",
        )
        self.assertEqual([g["sha"] for g in updated["generations"]], ["sha1", "sha2"])
        self.assertEqual(deleted, [])

    def test_rejects_invalid_keep_and_manifest(self):
        for bad_keep in (0, -2, True, "5"):
            with self.subTest(keep=bad_keep):
                with self.assertRaises(ValueError):
                    cache_retention.plan_retention(
                        prior_manifest=None,
                        existing_assets=[],
                        sha="sha1",
                        paths=[],
                        current_assets=[],
                        keep=bad_keep,
                    )
        with self.assertRaises(ValueError):
            cache_retention.plan_retention(
                prior_manifest={"generations": [{"sha": "x"}]},
                existing_assets=[],
                sha="sha1",
                paths=[],
                current_assets=[],
            )

    def test_cli_outputs_manifest_and_delete_list(self):
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            (d / "existing").write_text("old.narinfo\nold.nar.zst\nnix-cache-info\n")
            (d / "paths").write_text("/nix/store/new\n")
            (d / "current").write_text("new.narinfo\nnew.nar.zst\n")
            (d / "prior.json").write_text(json.dumps({
                "version": 1,
                "generations": [
                    {"sha": "old", "published_at": "t0", "paths": [], "assets": ["old.narinfo", "old.nar.zst"]},
                ],
            }))
            cache_retention.main([
                "--prior-manifest", str(d / "prior.json"),
                "--existing", str(d / "existing"),
                "--paths", str(d / "paths"),
                "--current-assets", str(d / "current"),
                "--sha", "newsha",
                "--keep", "1",
                "--published-at", "2026-12-20T00:00:00Z",
                "--out-manifest", str(d / "manifest.json"),
                "--out-delete", str(d / "delete.txt"),
            ])
            manifest = json.loads((d / "manifest.json").read_text())
            self.assertEqual([g["sha"] for g in manifest["generations"]], ["newsha"])
            self.assertEqual((d / "delete.txt").read_text().splitlines(), ["old.narinfo", "old.nar.zst"])


class TestPublishCacheScript(unittest.TestCase):
    def test_bash_syntax_valid(self):
        res = subprocess.run(
            ["bash", "-n", str(ROOT / "scripts/publish-cache.sh")],
            capture_output=True, text=True,
        )
        self.assertEqual(res.returncode, 0, res.stderr)

    def _run_stubbed_publish(self, *, verify_exit=0, existing=None):
        if existing is None:
            existing = ["nix-cache-info", "cache-generations.json", "old.narinfo", "old.nar.zst"]
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            bin_dir = d / "bin"
            bin_dir.mkdir()
            log_file = d / "calls.log"
            pub_key = (ROOT / "cache-public-key").read_text().strip()
            existing_lines = " ".join(existing)

            nix_stub = bin_dir / "nix"
            nix_stub.write_text(f"""#!/usr/bin/env bash
set -euo pipefail
echo "nix $*" >> "{log_file}"
case "$1 $2" in
  "key convert-secret-to-public")
    cat >/dev/null
    echo "{pub_key}"
    ;;
  "path-info --json")
    echo '{{"/nix/store/new000000000000000000000000000000-pkg":{{"signatures":["bookorbit-flake-1:sig"]}}}}'
    ;;
  "copy --to")
    dest="${{3#file://}}"
    dest="${{dest%%\\?*}}"
    mkdir -p "$dest/nar"
    echo "StoreDir: /nix/store" > "$dest/nix-cache-info"
    echo "archive" > "$dest/nar/new.nar.zst"
    cat > "$dest/new000000000000000000000000000000.narinfo" <<'EOF'
StorePath: /nix/store/new000000000000000000000000000000-pkg
URL: nar/new.nar.zst
EOF
    ;;
  "store verify")
    echo "verify-xdg=$XDG_CACHE_HOME" >> "{log_file}"
    exit {verify_exit}
    ;;
  *)
    echo "unexpected nix call: $*" >&2
    exit 99
    ;;
esac
""")
            gh_stub = bin_dir / "gh"
            gh_stub.write_text(f"""#!/usr/bin/env bash
set -euo pipefail
echo "gh $*" >> "{log_file}"
case "$1 $2 $3" in
  "release view nix-cache")
    if [[ "$*" == *"--json assets"* ]]; then
      for item in {existing_lines}; do
        echo "$item"
      done
    fi
    ;;
  "release download nix-cache")
    out=""
    while (( $# )); do
      if [[ "$1" == "--output" ]]; then out="$2"; shift 2; else shift; fi
    done
    cat > "$out" <<'EOF'
{{"version": 1, "generations": [{{"sha": "oldsha", "published_at": "t0", "paths": [], "assets": ["old.narinfo", "old.nar.zst"]}}]}}
EOF
    ;;
  "release upload nix-cache"|"release delete-asset nix-cache")
    ;;
  *)
    echo "unexpected gh call: $*" >&2
    exit 99
    ;;
esac
""")
            for stub in (nix_stub, gh_stub):
                stub.chmod(stub.stat().st_mode | stat.S_IXUSR)

            caller_xdg = str(d / "caller-cache")
            env = os.environ.copy()
            env.update({
                "PATH": f"{bin_dir}:{env['PATH']}",
                "XDG_CACHE_HOME": caller_xdg,
                "NIX_SIGNING_KEY": "fake-secret-key",
                "GITHUB_REPOSITORY": "gsmith-alvarez/bookorbit-flake",
                "GITHUB_SHA": "newsha",
                "CACHE_KEEP_GENERATIONS": "1",
            })
            res = subprocess.run(
                ["bash", str(ROOT / "scripts/publish-cache.sh"), "/nix/store/new000000000000000000000000000000-pkg"],
                env=env,
                capture_output=True,
                text=True,
            )
            calls = log_file.read_text().splitlines() if log_file.exists() else []
            return res, calls, caller_xdg

    def test_aborts_before_manifest_or_deletion_if_verify_fails(self):
        res, calls, _ = self._run_stubbed_publish(verify_exit=1)
        self.assertNotEqual(res.returncode, 0)
        self.assertFalse(any("cache-generations.json" in c and "upload" in c for c in calls), calls)
        self.assertFalse(any("delete-asset" in c for c in calls), calls)

    def test_enforces_strict_upload_verify_manifest_delete_order(self):
        res, calls, caller_xdg = self._run_stubbed_publish(verify_exit=0)
        self.assertEqual(res.returncode, 0, res.stderr)
        nar_upload = next(i for i, c in enumerate(calls) if "release upload nix-cache" in c and "new.nar.zst" in c)
        meta_upload = next(
            i for i, c in enumerate(calls)
            if "release upload nix-cache" in c and "narinfo" in c
        )
        verify_idx = next(i for i, c in enumerate(calls) if c.startswith("nix store verify"))
        self.assertIn("--option narinfo-cache-negative-ttl 0", calls[verify_idx])
        verify_xdg = next(c.removeprefix("verify-xdg=") for c in calls if c.startswith("verify-xdg="))
        self.assertTrue(verify_xdg)
        self.assertNotEqual(verify_xdg, caller_xdg)
        manifest_idx = next(
            i for i, c in enumerate(calls)
            if "release upload nix-cache" in c and "cache-generations.json" in c and "--clobber" in c
        )
        del_narinfo = next(i for i, c in enumerate(calls) if "delete-asset nix-cache old.narinfo --yes" in c)
        del_nar = next(i for i, c in enumerate(calls) if "delete-asset nix-cache old.nar.zst --yes" in c)
        self.assertLess(nar_upload, meta_upload)
        self.assertLess(meta_upload, verify_idx)
        self.assertLess(verify_idx, manifest_idx)
        self.assertLess(manifest_idx, del_narinfo)
        self.assertLess(del_narinfo, del_nar)

    def test_initial_release_uploads_nix_cache_info_with_narinfo_after_nar(self):
        res, calls, _ = self._run_stubbed_publish(verify_exit=0, existing=[])
        self.assertEqual(res.returncode, 0, res.stderr)
        nar_upload = next(i for i, c in enumerate(calls) if "release upload nix-cache" in c and "new.nar.zst" in c)
        meta_upload = next(
            i for i, c in enumerate(calls)
            if "release upload nix-cache" in c and "narinfo" in c and "nix-cache-info" in c
        )
        verify_idx = next(i for i, c in enumerate(calls) if c.startswith("nix store verify"))
        manifest_idx = next(
            i for i, c in enumerate(calls)
            if "release upload nix-cache" in c and "cache-generations.json" in c and "--clobber" in c
        )
        self.assertLess(nar_upload, meta_upload)
        self.assertLess(meta_upload, verify_idx)
        self.assertLess(verify_idx, manifest_idx)
        self.assertFalse(any("delete-asset" in c for c in calls), calls)


class TestWorkflows(unittest.TestCase):
    def _load_yaml(self, path):
        if shutil.which("yq"):
            res = subprocess.run(
                ["yq", "-o=json", ".", str(path)],
                capture_output=True, text=True, check=True,
            )
            return json.loads(res.stdout)
        import yaml  # type: ignore
        return yaml.safe_load(path.read_text())

    def test_workflows_valid_yaml_cache_config_and_pinned_shas(self):
        public_key = (ROOT / "cache-public-key").read_text().strip()
        expected_lines = [
            f"extra-substituters = {EXPECTED_SUBSTITUTER}",
            f"extra-trusted-public-keys = {public_key}",
            "fallback = true",
            "connect-timeout = 10",
        ]
        expected_shas = {
            "actions/checkout": "d23441a48e516b6c34aea4fa41551a30e30af803",
            "cachix/install-nix-action": "f0447bf06aa65bf41cbcb8dc59be1676534b620c",
            "peter-evans/create-pull-request": "197560e40247a4a511e4a792e6dbcfbcabd37b03",
        }
        seen_nix_actions = 0
        for rel in (".github/workflows/ci.yml", ".github/workflows/update.yml"):
            doc = self._load_yaml(ROOT / rel)
            for job_name, job in doc["jobs"].items():
                for step in job["steps"]:
                    uses = step.get("uses")
                    if not uses:
                        continue
                    action, ref = uses.split("@", 1)
                    self.assertEqual(ref, expected_shas[action], f"{rel}:{job_name} {action}")
                    if action == "cachix/install-nix-action":
                        seen_nix_actions += 1
                        cfg = step["with"]["extra_nix_config"]
                        cfg_lines = [line.strip() for line in cfg.splitlines() if line.strip()]
                        self.assertEqual(cfg_lines, expected_lines, f"{rel}:{job_name}")
        self.assertEqual(seen_nix_actions, 3)


if __name__ == "__main__":
    unittest.main()
