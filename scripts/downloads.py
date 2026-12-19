"""Configure BookOrbit's download paths without replacing unrelated client settings."""

import json
import sys
from pathlib import Path
from tempfile import NamedTemporaryFile


def update(path, configure):
    data = json.loads(path.read_text()) if path.exists() else {}
    before = data.copy()
    configure(data)
    if data != before:
        path.parent.mkdir(parents=True, exist_ok=True)
        with NamedTemporaryFile("w", dir=path.parent, delete_on_close=False) as temp:
            json.dump(data, temp, indent=2)
            temp.write("\n")
            temp.close()
            Path(temp.name).replace(path)


def qbittorrent(directory, destination):
    def categories(data):
        data["bookorbit"] = {**data.get("bookorbit", {}), "save_path": str(destination)}

    destination.mkdir(parents=True, exist_ok=True)
    update(directory / "categories.json", categories)


def shelfmark(directory, url, library):
    def downloads(data):
        if not data.get("DESTINATION"):
            data["DESTINATION"] = str(library / "book-dock")
        if not data.get("DESTINATION_AUDIOBOOK"):
            data["DESTINATION_AUDIOBOOK"] = str(library / "audiobooks")
            if data.get("FILE_ORGANIZATION_AUDIOBOOK") in (None, "", "rename"):
                data["FILE_ORGANIZATION_AUDIOBOOK"] = "organize"
            data.setdefault("TEMPLATE_AUDIOBOOK_ORGANIZE", "{Author}/{Title}/{Title}")

    def settings(data):
        if not data.get("CALIBRE_WEB_URL"):
            data["CALIBRE_WEB_URL"] = url

    update(directory / "plugins/downloads.json", downloads)
    update(directory / "settings.json", settings)


if __name__ == "__main__":
    client, directory, *args = sys.argv[1:]
    if client == "qbittorrent":
        qbittorrent(Path(directory), Path(args[0]))
    elif client == "shelfmark":
        shelfmark(Path(directory), args[0], Path(args[1]))
    else:
        sys.exit(f"Unknown download client: {client}")
