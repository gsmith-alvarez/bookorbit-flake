"""Refresh nixpkgs, the BookOrbit recipe and stable releases with Python 3 and Nix flakes."""

import hashlib
import json
import re
import subprocess
from pathlib import Path
from urllib.request import urlopen

ROOT = Path(__file__).resolve().parents[1]
PINS = ROOT / "pkgs/pins.json"
LOCK = ROOT / "flake.lock"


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


def native_recipe():
    expr = '''
      let
        flake = builtins.getFlake (toString ./.);
        pkgs = flake.inputs.nixpkgs.legacyPackages.${builtins.currentSystem};
      in {
        inherit (pkgs.bookorbit) version;
        pnpmHash = pkgs.bookorbit.pnpmDeps.outputHash;
      }
    '''
    return json.loads(subprocess.check_output(
        ["nix", "eval", "--impure", "--json", "--expr", expr], cwd=ROOT
    ))


def update_fallback(app, native):
    fallback = app.get("fallback")
    if not fallback:
        return False
    if version(native["version"]) >= version(fallback["untilVersion"]):
        print(f"Using the native nixpkgs recipe ({native['version']})")
        del app["fallback"]
        return True

    number = fallback["pullRequest"]
    pr = get_json(f"https://api.github.com/repos/NixOS/nixpkgs/pulls/{number}")
    if pr["state"] == "closed" and not pr["merged"]:
        raise ValueError(f"Fallback nixpkgs PR #{number} was closed without merging")
    rev = pr["head"]["sha"]
    if not re.fullmatch(r"[0-9a-f]{40}", rev):
        raise ValueError(f"Unexpected head revision for nixpkgs PR #{number}")
    if rev != fallback["rev"]:
        print(f"Fallback nixpkgs PR #{number}: {fallback['rev']} -> {rev}")
        url = f"https://raw.githubusercontent.com/NixOS/nixpkgs/{rev}/pkgs/by-name/bo/bookorbit/package.nix"
        source = json.loads(subprocess.check_output(["nix", "store", "prefetch-file", "--json", url]))
        fallback.update(rev=rev, hash=source["hash"])
        return True
    return False


def pnpm_hash():
    # Build only the candidate's fixed-output fetcher, in pure flake evaluation.
    result = subprocess.run(
        ["nix", "build", "--no-link", ".#bookorbit.pnpmDeps"], cwd=ROOT,
        stderr=subprocess.PIPE, text=True,
    )
    mismatch = re.search(r"specified:\s+sha256-A{43}=\s+got:\s+(sha256-[A-Za-z0-9+/]{43}=)", result.stderr)
    if result.returncode == 0 or not mismatch:
        raise SystemExit(f"Could not determine pnpm hash:\n{result.stderr}")
    return mismatch[1]


def update_app(app):
    release = get_json("https://api.github.com/repos/bookorbit/bookorbit/releases/latest")
    tag = release["tag_name"]
    if not tag.startswith("v"):
        raise ValueError(f"Unexpected BookOrbit release tag: {tag!r}")
    latest = tag[1:]
    if version(latest) > version(app["version"]):
        print(f"bookorbit: {app['version']} -> {latest}")
        source = prefetch("bookorbit/bookorbit", f"refs/tags/{tag}")
        app.update(version=latest, hash=source["hash"])
        return True
    return False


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
    path = Path(pin["directory"]) / "index.mjs"
    if release["sourceUrl"] != f"{base}{rev}/{path}":
        raise ValueError(f"Unexpected source URL for {name}")
    if rev == "main":
        rev = get_json(f"https://api.github.com/repos/{repo}/commits/main")["sha"]
    if not re.fullmatch(r"[0-9a-f]{40}", rev):
        raise ValueError(f"Unexpected source revision for {name}")
    source = prefetch(repo, rev)
    index = Path(source["storePath"]) / path
    if release["type"] != name or hashlib.sha256(index.read_bytes()).hexdigest() != release["sha256"]:
        raise ValueError(f"{name}: source does not match release manifest")
    pin.update(version=latest, rev=rev, hash=source["hash"])


def main():
    pins_text = PINS.read_text()
    lock_text = LOCK.read_text()
    pins = json.loads(pins_text)
    app = pins["bookorbit"]
    app_changed = update_app(app)
    for name, pin in pins["plugins"].items():
        update_plugin(name, pin)

    # The probe needs both candidate files. Restore the previous pair on failure.
    try:
        subprocess.run(["nix", "flake", "update", "nixpkgs"], cwd=ROOT, check=True)
        updated_lock = LOCK.read_text()
        native = native_recipe()
        recipe_changed = update_fallback(app, native)
        if app["version"] == native["version"]:
            app["pnpmHash"] = native["pnpmHash"]
        elif app_changed or recipe_changed or updated_lock != lock_text:
            app["pnpmHash"] = ""
            PINS.write_text(json.dumps(pins, indent=2) + "\n")
            app["pnpmHash"] = pnpm_hash()
        pins_text, lock_text = json.dumps(pins, indent=2) + "\n", updated_lock
    finally:
        if PINS.read_text() != pins_text:
            PINS.write_text(pins_text)
        if LOCK.read_text() != lock_text:
            LOCK.write_text(lock_text)


if __name__ == "__main__":
    main()
