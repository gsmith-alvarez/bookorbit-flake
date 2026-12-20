"""Generation-based retention planner for the Nix binary cache GitHub release."""

import argparse
import json
import re
from datetime import datetime, timezone
from pathlib import Path

MANIFEST_NAME = "cache-generations.json"
MANIFEST_VERSION = 1
PROTECTED_ASSETS = frozenset({"nix-cache-info", MANIFEST_NAME})
NAR_ARCHIVE_RE = re.compile(r"\.nar\.[A-Za-z0-9]+$")


def is_narinfo(name):
    return name.endswith(".narinfo")


def is_nar_archive(name):
    return bool(NAR_ARCHIVE_RE.search(name))


def is_managed_asset(name):
    if name in PROTECTED_ASSETS:
        return False
    return is_narinfo(name) or is_nar_archive(name)


def validate_keep(keep):
    if isinstance(keep, bool) or not isinstance(keep, int) or keep < 1:
        raise ValueError(f"CACHE_KEEP_GENERATIONS must be an integer >= 1, got {keep!r}")
    return keep


def validate_manifest(manifest):
    if not isinstance(manifest, dict):
        raise ValueError("Cache manifest must be a JSON object")
    generations = manifest.get("generations")
    if not isinstance(generations, list):
        raise ValueError("Cache manifest 'generations' must be a list")
    validated = []
    for index, entry in enumerate(generations):
        if not isinstance(entry, dict):
            raise ValueError(f"Generation entry #{index} must be an object")
        sha = entry.get("sha")
        published_at = entry.get("published_at")
        paths = entry.get("paths")
        assets = entry.get("assets")
        if not isinstance(sha, str) or not sha:
            raise ValueError(f"Generation entry #{index} has invalid 'sha'")
        if not isinstance(published_at, str) or not published_at:
            raise ValueError(f"Generation entry #{index} has invalid 'published_at'")
        if not isinstance(paths, list) or not all(isinstance(p, str) for p in paths):
            raise ValueError(f"Generation entry #{index} has invalid 'paths'")
        if not isinstance(assets, list) or not all(isinstance(a, str) for a in assets):
            raise ValueError(f"Generation entry #{index} has invalid 'assets'")
        validated.append({
            "sha": sha,
            "published_at": published_at,
            "paths": list(paths),
            "assets": list(assets),
        })
    return {
        "version": manifest.get("version", MANIFEST_VERSION),
        "generations": validated,
    }


def plan_retention(
    *,
    prior_manifest,
    existing_assets,
    sha,
    paths,
    current_assets,
    keep=5,
    published_at=None,
):
    validate_keep(keep)
    if not isinstance(sha, str) or not sha.strip():
        raise ValueError(f"Generation sha must be a non-empty string, got {sha!r}")
    if published_at is None:
        published_at = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

    existing_set = set(existing_assets)
    current_managed = sorted({a for a in current_assets if is_managed_asset(a)})
    current_paths = sorted(set(paths))

    if prior_manifest is None:
        generations = []
        legacy_assets = sorted({a for a in existing_set if is_managed_asset(a)})
        if legacy_assets:
            generations.append({
                "sha": "legacy",
                "published_at": published_at,
                "paths": [],
                "assets": legacy_assets,
            })
    else:
        parsed = validate_manifest(prior_manifest)
        generations = [
            entry for entry in parsed["generations"]
            if entry["sha"] == "legacy" or entry["sha"] != sha
        ]

    generations.append({
        "sha": sha,
        "published_at": published_at,
        "paths": current_paths,
        "assets": current_managed,
    })

    retained_generations = generations[-keep:]
    retained_assets = set(current_managed)
    for entry in retained_generations:
        retained_assets.update(a for a in entry["assets"] if is_managed_asset(a))

    unreferenced = {
        a for a in existing_set
        if is_managed_asset(a) and a not in retained_assets and a not in PROTECTED_ASSETS
    }
    delete_narinfo = sorted(a for a in unreferenced if is_narinfo(a))
    delete_nar = sorted(a for a in unreferenced if is_nar_archive(a))
    delete_order = delete_narinfo + delete_nar

    # Defense in depth: never emit protected asset names in the deletion list.
    for protected in PROTECTED_ASSETS:
        if protected in delete_order:
            raise AssertionError(f"Protected asset {protected!r} entered delete list")

    updated_manifest = {
        "version": MANIFEST_VERSION,
        "generations": retained_generations,
    }
    return updated_manifest, delete_order


def _read_lines(path):
    return [line for line in Path(path).read_text().splitlines() if line]


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--prior-manifest", help="Path to existing cache-generations.json, if present")
    parser.add_argument("--existing", required=True, help="File listing pre-upload release asset names")
    parser.add_argument("--paths", required=True, help="File listing published Nix store paths")
    parser.add_argument("--current-assets", required=True, help="File listing current generation asset names")
    parser.add_argument("--sha", required=True, help="Git commit SHA for this generation")
    parser.add_argument("--keep", type=int, default=5, help="Number of generations to retain")
    parser.add_argument("--published-at", help="Override ISO-8601 UTC timestamp")
    parser.add_argument("--out-manifest", required=True, help="Destination path for updated manifest JSON")
    parser.add_argument("--out-delete", required=True, help="Destination path for ordered asset deletion list")
    args = parser.parse_args(argv)

    validate_keep(args.keep)
    prior_manifest = None
    if args.prior_manifest:
        prior_manifest = json.loads(Path(args.prior_manifest).read_text())

    updated_manifest, delete_order = plan_retention(
        prior_manifest=prior_manifest,
        existing_assets=_read_lines(args.existing),
        sha=args.sha,
        paths=_read_lines(args.paths),
        current_assets=_read_lines(args.current_assets),
        keep=args.keep,
        published_at=args.published_at,
    )

    Path(args.out_manifest).write_text(json.dumps(updated_manifest, indent=2) + "\n")
    Path(args.out_delete).write_text("".join(f"{name}\n" for name in delete_order))


if __name__ == "__main__":
    main()
