"""Create watched BookOrbit libraries and restore subject-based shelves."""

import argparse
import getpass
import json
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen


class BookOrbit:
    def __init__(self, url):
        self.base = url.rstrip("/") + "/api/v1/"
        self.headers = {"Content-Type": "application/json"}

    def request(self, path, data=None):
        body = json.dumps(data).encode() if data is not None else None
        req = Request(self.base + path, data=body, headers=self.headers)
        try:
            with urlopen(req, timeout=60) as response:
                return json.load(response)
        except HTTPError as exc:
            raise SystemExit(f"{req.get_method()} {path}: HTTP {exc.code} {exc.reason}") from exc
        except URLError as exc:
            raise SystemExit(f"Cannot reach BookOrbit: {exc.reason}") from exc


def libraries(api, root, dry_run):
    existing = api.request("libraries")
    for name, icon, ratio in [("Books", "BookOpen", "2/3"), ("Audiobooks", "Headphones", "1/1")]:
        path = str(root / name.lower())
        for row in existing:
            if any(folder["path"] == path for folder in row["folders"]):
                print(f"Already registered: {path} as {row['name']}")
                if not row["watch"] or row["organizationMode"] != "book_per_folder":
                    print("Check existing settings: expected Watch on and Folder as Book")
                break
            if row["name"] == name:
                raise SystemExit(f"{name} already points elsewhere; check Settings → Libraries")
        else:
            print(f"{'Would scan' if dry_run else 'Starting scan'}: {path}")
            if not dry_run:
                api.request("libraries", {
                    "name": name, "icon": icon, "coverAspectRatio": ratio,
                    "folders": [path], "organizationMode": "book_per_folder",
                    "watch": True, "excludePatterns": ["scripts"],
                    "fileWriteEnabled": False, "fileRenameEnabled": False,
                })


def includes(field, value):
    return {"type": "rule", "field": field, "operator": "includesAny", "value": [value]}


def subjects(api, root, mode, dry_run, subjects_file):
    books = next(
        (row for row in api.request("libraries")
         if any(folder["path"] == str(root / "books") for folder in row["folders"])),
        None,
    )
    if not books:
        raise SystemExit("Register the books library first")
    dynamic = mode == "scopes"
    endpoint = "smart-scopes" if dynamic else "collections"
    owned = {item["name"]: item for item in api.request(endpoint) if item["isOwner"]}
    mapping = json.loads(subjects_file.read_text())
    for name, subject in mapping.items():
        # The migration maps categories to genres. New files can carry tags instead.
        rule = {"type": "group", "join": "AND", "rules": [
            includes("library", books["name"]),
            {"type": "group", "join": "OR", "rules": [
                includes("genre", subject), includes("tag", subject),
            ]},
        ]}
        current = owned.get(name)
        if dynamic and current:
            if current["filter"] != rule:
                print(f"Conflict: keeping custom scope {name}")
            else:
                print(f"Unchanged: {name} ({current['bookCount']} books)")
            continue
        if dry_run:
            print(f"Would {'add matches to' if current else 'create'} {name}: {subject}")
            continue
        if not current:
            payload = {"name": name, "icon": "Folder", "isPublic": dynamic}
            if dynamic:
                payload["filter"] = rule
            current = api.request(endpoint, payload)
        if not dynamic:
            current = api.request(f"collections/{current['id']}/books", {"query": {"filter": rule}})
        print(f"{name}: {current['bookCount']} books")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["libraries", "scopes", "collections"])
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--username")
    parser.add_argument("--root", type=Path, required=True)
    parser.add_argument("--subjects", type=Path, help="JSON object mapping shelf names to subjects")
    parser.add_argument("--port", type=int, default=3000)
    args = parser.parse_args()
    if args.action != "libraries" and args.subjects is None:
        parser.error("--subjects is required for scopes and collections")
    api = BookOrbit(f"http://127.0.0.1:{args.port}")
    if api.request("health")["status"] != "ok":
        raise SystemExit("BookOrbit is not ready")
    session = api.request("auth/login", {
        "username": args.username or input("BookOrbit username: ").strip(),
        "password": getpass.getpass("BookOrbit password: "),
        "clientKind": "native", "deviceLabel": "bookorbit-library",
    })
    api.headers["Authorization"] = "Bearer " + session["accessToken"]
    try:
        if args.action == "libraries":
            libraries(api, args.root, args.dry_run)
        else:
            subjects(api, args.root, args.action, args.dry_run, args.subjects)
    finally:
        api.request("auth/logout", {"refreshToken": session["refreshToken"]})


if __name__ == "__main__":
    main()
