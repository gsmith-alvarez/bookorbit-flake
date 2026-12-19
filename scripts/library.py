"""Create watched BookOrbit libraries and restore subject-based shelves."""

import argparse
import getpass
import json
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.parse import urlsplit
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


def libraries(api, books, audiobooks, dry_run):
    existing = api.request("libraries")
    for folder, name, icon, ratio in [
        (books, "Books", "BookOpen", "2/3"),
        (audiobooks, "Audiobooks", "Headphones", "1/1"),
    ]:
        if folder is None:
            continue
        path = str(folder)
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


def subjects(api, books_path, mode, dry_run, subjects_file):
    books = next(
        (row for row in api.request("libraries")
         if any(folder["path"] == str(books_path) for folder in row["folders"])),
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


def absolute_path(value):
    path = Path(value)
    if not path.is_absolute():
        raise argparse.ArgumentTypeError("expected an absolute library path")
    return path


def base_url(value):
    url = urlsplit(value)
    if url.scheme not in ("http", "https") or not url.hostname or url.username is not None or url.query or url.fragment:
        raise argparse.ArgumentTypeError("expected an HTTP(S) base URL without credentials, query or fragment")
    return value


def parse_args(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["libraries", "scopes", "collections"])
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--username")
    parser.add_argument("--root", type=absolute_path, help="parent of books and audiobooks")
    parser.add_argument("--books", type=absolute_path, help="books folder (defaults to ROOT/books with --root)")
    parser.add_argument("--audiobooks", type=absolute_path, help="audio folder (defaults to ROOT/audiobooks with --root)")
    parser.add_argument("--subjects", type=Path, help="JSON object mapping shelf names to subjects")
    parser.add_argument("--port", type=int, default=3000)
    parser.add_argument("--url", type=base_url, help="BookOrbit base URL instead of loopback --port")
    args = parser.parse_args(argv)
    if args.root is not None:
        args.books = args.books or args.root / "books"
        args.audiobooks = args.audiobooks or args.root / "audiobooks"
    if args.books is None and args.audiobooks is None:
        parser.error("provide --root, --books or --audiobooks")
    if args.action != "libraries" and args.books is None:
        parser.error("--books or --root is required for scopes and collections")
    if args.action != "libraries" and args.subjects is None:
        parser.error("--subjects is required for scopes and collections")
    args.url = args.url or f"http://127.0.0.1:{args.port}"
    return args


def main():
    args = parse_args()
    api = BookOrbit(args.url)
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
            libraries(api, args.books, args.audiobooks, args.dry_run)
        else:
            subjects(api, args.books, args.action, args.dry_run, args.subjects)
    finally:
        api.request("auth/logout", {"refreshToken": session["refreshToken"]})


if __name__ == "__main__":
    main()
