"""Refresh stable BookOrbit and indexer pins; run with Python 3 and Nix flakes."""

import hashlib
import json
import os
import re
import subprocess
from pathlib import Path
from urllib.request import urlopen

ROOT = Path(__file__).resolve().parents[1]
PINS = ROOT / "pkgs/pins.json"


def get_json(url):
    with urlopen(url, timeout=30) as response:
        return json.load(response)


def version(value):
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", value):
        raise ValueError(f"Unexpected version: {value!r}")
    return tuple(map(int, value.split(".")))


def prefetch(repo, rev):
    url = f"https://github.com/{repo}/archive/{rev}.tar.gz"
    return json.loads(subprocess.check_output([
        "nix", "store", "prefetch-file", "--unpack", "--json", "--name", "source", url
    ]))


def pnpm_hash(app):
    # Probe only the fixed-output dependency fetcher, using the locked toolchain.
    expr = '''
      let
        flake = builtins.getFlake (toString ./.);
        pkgs = flake.inputs.nixpkgs.legacyPackages.${builtins.currentSystem};
        pins.bookorbit = builtins.fromJSON (builtins.getEnv "BOOKORBIT_PIN");
      in (import ./pkgs { inherit pkgs pins; }).bookorbit.pnpmDeps
    '''
    result = subprocess.run(
        ["nix", "build", "--no-link", "--impure", "--expr", expr],
        env={**os.environ, "BOOKORBIT_PIN": json.dumps(app)}, cwd=ROOT,
        stderr=subprocess.PIPE, text=True,
    )
    mismatch = re.search(r"specified:\s+sha256-A{43}=\s+got:\s+(sha256-[A-Za-z0-9+/]{43}=)", result.stderr)
    if not mismatch:
        raise SystemExit(f"Could not determine pnpm hash:\n{result.stderr}")
    return mismatch[1]


def update_app(app):
    release = get_json("https://api.github.com/repos/bookorbit/bookorbit/releases/latest")
    latest = release["tag_name"].removeprefix("v")
    if version(latest) > version(app["version"]):
        print(f"bookorbit: {app['version']} -> {latest}")
        source = prefetch("bookorbit/bookorbit", f"refs/tags/v{latest}")
        app.update(version=latest, hash=source["hash"], pnpmHash="")
        app["pnpmHash"] = pnpm_hash(app)


def update_plugin(name, pin):
    repo = f"{pin['owner']}/{pin['repo']}"
    manifest = "update.json" if name == "standard-ebooks" else f"updates/{name}.json"
    base = f"https://raw.githubusercontent.com/{repo}/"
    release = get_json(f"{base}main/{manifest}")
    latest = release["version"]
    if version(latest) <= version(pin["version"]):
        return
    print(f"{name}: {pin['version']} -> {latest}")
    # Some manifests point at main. Resolve it once, then check the pinned file.
    rev = release["sourceUrl"].removeprefix(base).split("/")[0]
    if rev == "main":
        rev = get_json(f"https://api.github.com/repos/{repo}/commits/main")["sha"]
    if not re.fullmatch(r"[0-9a-f]{40}", rev):
        raise ValueError(f"Unexpected source revision for {name}")
    source = prefetch(repo, rev)
    index = Path(source["storePath"]) / pin["directory"] / "index.mjs"
    if release["type"] != name or hashlib.sha256(index.read_bytes()).hexdigest() != release["sha256"]:
        raise ValueError(f"{name}: source does not match release manifest")
    pin.update(version=latest, rev=rev, hash=source["hash"])


def main():
    original = PINS.read_text()
    pins = json.loads(original)
    update_app(pins["bookorbit"])
    for name, pin in pins["plugins"].items():
        update_plugin(name, pin)
    updated = json.dumps(pins, indent=2) + "\n"
    if updated != original:
        PINS.write_text(updated)


if __name__ == "__main__":
    main()
