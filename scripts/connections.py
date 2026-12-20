"""Apply named download clients after the local BookOrbit API becomes ready."""

import json
import os
import sys
import time
from http.client import HTTPConnection
from pathlib import Path


VALID_MODES = ("managed", "seed", "unmanaged")


def validate_mode(value, context):
    if not isinstance(value, str) or value not in VALID_MODES:
        raise SystemExit(
            f"Invalid mode {value!r} for {context}; expected one of {', '.join(VALID_MODES)}"
        )
    return value


def parse_config(desired):
    if isinstance(desired, list):
        default_mode = "managed"
        entries = desired
    elif isinstance(desired, dict):
        default_mode = validate_mode(desired.get("mode", "managed"), "download clients")
        entries = desired.get("clients")
        if not isinstance(entries, list):
            raise SystemExit("Expected 'clients' list in download clients config")
    else:
        raise SystemExit("Expected a JSON list or {mode, clients} object for download clients")

    parsed = []
    for index, entry in enumerate(entries):
        if not isinstance(entry, dict):
            raise SystemExit(f"Expected download client entry {index} to be a JSON object")
        item = dict(entry)
        name = item.get("name")
        if not isinstance(name, str) or not name.strip():
            raise SystemExit(f"Expected non-empty 'name' in download client entry {index}")
        mode = validate_mode(item.pop("mode", default_mode), f"client {name}")
        parsed.append((mode, item))
    return parsed


def credential(name):
    value = (Path(os.environ["CREDENTIALS_DIRECTORY"]) / name).read_text().rstrip("\r\n")
    if not value or "\n" in value or "\r" in value:
        raise SystemExit(f"Expected one non-empty line in credential {name}")
    return value


def reconcile(request, desired):
    parsed = parse_config(desired)
    active = [(mode, item) for mode, item in parsed if mode != "unmanaged"]
    if not active:
        return
    endpoint = "/api/v1/admin/download-clients"
    existing = {row["name"].casefold(): row for row in request("GET", endpoint)["clients"]}
    for mode, item in active:
        name = item["name"]
        row = existing.get(name.casefold())
        if mode == "seed" and row is not None:
            continue
        secret = item.pop("credential", None)
        if secret:
            item["password"] = credential(secret)
        if row is None:
            request("POST", endpoint, item)
            continue
        if row["adapterType"] != item["adapterType"]:
            raise SystemExit(f"Refusing to change adapter for {name}")
        if row["baseUrl"] != item["baseUrl"] and row["hasPassword"] and not secret:
            raise SystemExit(f"Set passwordFile before changing the endpoint of {name}")
        row["pathMappings"] = [
            {key: mapping[key] for key in ("remotePath", "localPath")}
            for mapping in row["pathMappings"]
        ]
        # Sending mappings replaces their IDs. Leave unchanged ones alone even
        # when rotating a write-only password, which the API never returns.
        patch = {key: value for key, value in item.items() if row.get(key) != value}
        if patch:
            request("PUT", f"{endpoint}/{row['id']}", patch)


def main(port, config):
    # Deliberately avoid proxies and redirects for this loopback-only API.
    server = HTTPConnection("127.0.0.1", int(port), timeout=10)
    headers = {"X-Api-Key": credential("api-key"), "Content-Type": "application/json"}

    def request(method, path, data=None):
        server.request(method, path, json.dumps(data) if data is not None else None, headers)
        response = server.getresponse()
        body = response.read()
        if response.status not in (200, 201):
            raise SystemExit(f"BookOrbit {method} {path} returned HTTP {response.status}")
        return json.loads(body)

    deadline = time.monotonic() + 60
    while True:
        try:
            server.request("GET", "/api/v1/health")
            health = server.getresponse()
            health.read()
            if health.status == 200:
                break
        except ConnectionRefusedError:
            server.close()
        if time.monotonic() >= deadline:
            raise SystemExit("BookOrbit was not ready within 60 seconds")
        time.sleep(1)
    reconcile(request, json.loads(Path(config).read_text()))


if __name__ == "__main__":
    main(*sys.argv[1:])
