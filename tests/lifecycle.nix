{
  pkgs,
  nixpkgs,
  self,
  system,
}:
let
  readingListPkg = pkgs.runCommand "reading-list" { } ''
    install -Dm444 ${./catalogue.mjs} "$out/index.mjs"
  '';
  mockSlskd = pkgs.writeScript "mock-slskd" ''
    #!${pkgs.python3}/bin/python3
    import json
    import sys
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    from pathlib import Path
    from urllib.parse import urlparse

    state_dir = Path("/run/test-slskd")
    expected_key_file = state_dir / "expected-key"
    events_file = state_dir / "events.jsonl"
    submitted_batches = {}


    def record(event):
        with events_file.open("a", encoding="utf-8") as handle:
            handle.write(json.dumps(event) + "\n")


    class Handler(BaseHTTPRequestHandler):
        def log_message(self, format, *args):
            sys.stderr.write(format % args + "\n")

        def _send(self, status, payload):
            body = json.dumps(payload).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def _authorized(self):
            expected = expected_key_file.read_text(encoding="utf-8").strip()
            provided = self.headers.get("X-API-Key", "")
            if provided != expected:
                record({"method": self.command, "path": self.path, "status": 401})
                self._send(401, {"error": "unauthorized"})
                return False
            return True

        def _read_json(self):
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length) if length else b"{}"
            return json.loads(raw)

        def do_GET(self):
            if not self._authorized():
                return
            path = urlparse(self.path).path
            if path == "/api/v0/application":
                record({"method": "GET", "path": path, "status": 200})
                self._send(200, {"server": {"isLoggedIn": True}})
                return
            if path.startswith("/api/v0/searches/") and not path.endswith("/responses"):
                sid = path.rsplit("/", 1)[1]
                record({"method": "GET", "path": path, "status": 200, "sid": sid})
                self._send(200, {"id": sid, "isComplete": True, "state": "Completed, TimedOut", "responseCount": 0})
                return
            if path.startswith("/api/v0/searches/") and path.endswith("/responses"):
                self._send(200, [])
                return
            if path.startswith("/api/v0/transfers/downloads/batches/"):
                batch_id = path.rsplit("/", 1)[1]
                if batch_id in submitted_batches:
                    record({"method": "GET", "path": path, "status": 200, "batchId": batch_id})
                    self._send(200, submitted_batches[batch_id])
                    return
                record({"method": "GET", "path": path, "status": 404, "batchId": batch_id})
                self._send(404, {"detail": "not found"})
                return
            self._send(404, {"detail": "unknown endpoint"})

        def do_POST(self):
            if not self._authorized():
                return
            path = urlparse(self.path).path
            payload = self._read_json()
            if path == "/api/v0/searches":
                record({"method": "POST", "path": path, "status": 200, "query": payload.get("searchText")})
                self._send(200, {"id": payload.get("id", "search-id"), "isComplete": False, "state": "InProgress"})
                return
            if path == "/api/v0/transfers/downloads/batches":
                batch_id = payload["id"]
                peer = payload["username"]
                transfers = [
                    {
                        "id": f"00000000-0000-4000-8000-{idx:012d}",
                        "batchId": batch_id,
                        "username": peer,
                        "direction": "Download",
                        "filename": entry["filename"],
                        "size": entry["size"],
                        "bytesTransferred": entry["size"],
                        "state": "Completed, Succeeded",
                    }
                    for idx, entry in enumerate(payload["files"], start=1)
                ]
                batch = {
                    "id": batch_id,
                    "username": peer,
                    "options": payload["options"],
                    "transfers": transfers,
                }
                submitted_batches[batch_id] = batch
                record({"method": "POST", "path": path, "status": 200, "batchId": batch_id})
                self._send(200, {"batch": batch, "failures": []})
                return
            self._send(404, {"detail": "unknown endpoint"})

        def do_PUT(self):
            if not self._authorized():
                return
            self._send(200, {})


    server = ThreadingHTTPServer(("127.0.0.1", 5030), Handler)
    server.serve_forever()
  '';
in
pkgs.testers.runNixOSTest {
  name = "bookorbit-lifecycle";

  nodes = {
    main =
      { lib, pkgs, ... }:
      {
        imports = [ self.nixosModules.default ];
        system.stateVersion = "26.05";
        virtualisation = {
          memorySize = 2048;
          cores = 2;
        };
        environment.systemPackages = [
          pkgs.curl
          pkgs.jq
          pkgs.postgresql_17
          pkgs.python3
          pkgs.sqlite
        ];
        systemd.tmpfiles.rules = [
          "d /srv/custom-books 0755 bookorbit bookorbit -"
          "d /srv/custom-audio 0755 bookorbit bookorbit -"
          "d /srv/custom-dock 0755 bookorbit bookorbit -"
          "d /srv/slskd 0755 root root -"
          "d /srv/slskd/complete 0755 root root -"
          "d /srv/slskd/complete/bookorbit 0755 root root -"
          "d /run/test-slskd 0700 root root -"
          "f /run/test-slskd/key 0600 root root - initial-slskd-key"
          "f /run/test-slskd/expected-key 0600 root root - initial-slskd-key"
        ];
        systemd.services.mock-slskd = {
          description = "Loopback mock slskd 0.26.2 API for lifecycle test";
          wantedBy = [ "multi-user.target" ];
          before = [ "bookorbit-soulseek-worker.service" ];
          serviceConfig = {
            ExecStart = mockSlskd;
            Restart = "always";
          };
        };
        services.bookorbit = {
          enable = true;
          generateSecrets = true;
          paths = {
            books = "/srv/custom-books";
            audiobooks = "/srv/custom-audio";
            dock = "/srv/custom-dock";
          };
          plugins = {
            soulseek.enable = true;
            project-gutenberg.enable = true;
          };
          extraIndexers.reading-list = {
            package = readingListPkg;
            register = {
              name = "Local bibliography";
              baseUrl = "https://example.org";
              enabled = true;
            };
          };
          metadataProviders = {
            audioSilo.enable = true;
            crossref.enable = true;
            openStax.enable = true;
            fieldRulesMode = "managed";
            fieldRules.narrators = {
              providers = [
                "audiosilo-recordings"
                "audible"
              ];
            };
          };
          automation = {
            enable = true;
            mode = "seed";
            destinationsMode = "managed";
            settings = {
              book_request_auto_grab_enabled = true;
              book_request_auto_grab_min_score = 80;
            };
          };
          soulseek = {
            enable = false;
            apiKeyFile = "/run/test-slskd/key";
            downloads = "/srv/slskd/complete";
            slskdPort = 5030;
          };
        };
        specialisation.without-gutenberg.configuration = {
          services.bookorbit.plugins.project-gutenberg.enable = lib.mkForce false;
        };
      };

    extdb =
      { lib, pkgs, ... }:
      {
        system.stateVersion = "26.05";
        virtualisation = {
          memorySize = 768;
          cores = 1;
        };
        networking.firewall.allowedTCPPorts = [ 5432 ];
        services.postgresql = {
          enable = true;
          package = pkgs.postgresql_17;
          extensions = ps: [ ps.pgvector ];
          enableTCPIP = true;
          ensureDatabases = [ "bookorbit" ];
          ensureUsers = [
            {
              name = "bookorbit";
              ensureDBOwnership = true;
            }
          ];
          authentication = lib.mkOverride 10 ''
            local all all trust
            host bookorbit bookorbit 192.168.0.0/16 trust
            host bookorbit bookorbit 2001:db8:1::/64 trust
            host bookorbit bookorbit 127.0.0.1/32 trust
            host bookorbit bookorbit ::1/128 trust
          '';
        };
      };

    client =
      { pkgs, ... }:
      {
        imports = [ self.nixosModules.default ];
        system.stateVersion = "26.05";
        virtualisation = {
          memorySize = 1024;
          cores = 1;
        };
        environment.systemPackages = [ pkgs.curl ];
        services.bookorbit = {
          enable = true;
          createDatabaseLocally = false;
          registerSources = false;
          generateSecrets = true;
          environment.DATABASE_URL = "postgresql://bookorbit@extdb:5432/bookorbit";
        };
        systemd.services.bookorbit-migrate = {
          after = [ "network-online.target" ];
          wants = [ "network-online.target" ];
        };
      };
  };

  testScript = ''
    import json
    import textwrap

    def wait_health(machine, port=3000):
        machine.wait_until_succeeds(
            f"curl -fsS http://127.0.0.1:{port}/api/v1/health",
            timeout=90,
        )

    def psql_json(machine, sql):
        body = sql.strip()
        out = machine.succeed(
            "su - postgres -s /bin/sh -c \"psql -XqtA -v ON_ERROR_STOP=1 -d bookorbit\" <<'SQL'\n"
            + body
            + "\nSQL"
        ).strip()
        return json.loads(out)

    def psql_exec(machine, sql):
        body = textwrap.dedent(sql).strip()
        return machine.succeed(
            "su - postgres -s /bin/sh -c \"psql -X -v ON_ERROR_STOP=1 -d bookorbit\" <<'SQL'\n"
            + body
            + "\nSQL"
        )

    def py_main(code):
        body = textwrap.dedent(code).lstrip("\n")
        return main.succeed(f"python3 - <<'PY'\n{body}\nPY")

    def assert_oneshot_succeeded(machine, unit):
        result = machine.succeed(f"systemctl show -p Result --value {unit}").strip()
        status = machine.succeed(f"systemctl show -p ExecMainStatus --value {unit}").strip()
        ran = machine.succeed(f"systemctl show -p ExecMainStartTimestamp --value {unit}").strip()
        assert result == "success" and status == "0" and ran, (unit, result, status, ran)

    # Boot main first for scenarios 1-7.
    main.start()
    main.wait_for_unit("mock-slskd.service")
    main.wait_for_unit("bookorbit-metadata.service")
    main.wait_for_unit("bookorbit-soulseek-worker.socket")
    main.wait_for_unit("bookorbit.service")
    assert_oneshot_succeeded(main, "bookorbit-bootstrap.service")
    assert_oneshot_succeeded(main, "bookorbit-migrate.service")
    main.succeed("test -s /var/lib/bookorbit-secrets/server.env")
    wait_health(main)

    # 1. Fresh installation state
    indexers_sql = "SELECT json_agg(json_build_object('adapter', adapter_type, 'name', name, 'enabled', enabled, 'updated', updated_at) ORDER BY adapter_type) FROM request_indexers;"
    providers_sql = "SELECT json_agg(json_build_object('key', key, 'enabled', enabled, 'url', base_url, 'updated', updated_at) ORDER BY key) FROM metadata_http_providers;"
    settings_sql = "SELECT json_object_agg(key, json_build_object('value', value, 'updated', updated_at)) FROM app_settings;"

    indexers = psql_json(main, indexers_sql)
    assert {row["adapter"] for row in indexers} == {"project-gutenberg", "reading-list", "soulseek"}, indexers
    assert all(row["enabled"] for row in indexers), indexers

    providers = psql_json(main, providers_sql)
    assert {row["key"] for row in providers} == {"audiosilo-recordings", "crossref-books", "openstax"}, providers
    assert all(row["enabled"] for row in providers), providers

    settings = psql_json(main, settings_sql)
    assert settings["book_request_auto_grab_enabled"]["value"] == "true", settings
    assert settings["book_request_auto_grab_min_score"]["value"] == "80", settings
    assert settings["book_request_default_library_ebook"]["value"] == "", settings
    assert settings["book_request_default_folder_ebook"]["value"] == "", settings
    assert settings["book_request_default_library_audiobook"]["value"] == "", settings
    assert settings["book_request_default_folder_audiobook"]["value"] == "", settings
    prefs = json.loads(settings["metadata_fetch_preferences"]["value"])
    assert prefs["fields"]["narrators"] == {
        "enabled": True,
        "mergeStrategy": "fillMissing",
        "providers": ["audiosilo-recordings", "audible"],
    }, prefs

    # 2. Restart without configuration drift (idempotency incl. updated_at)
    main.succeed("systemctl restart bookorbit.service")
    main.wait_for_unit("bookorbit.service")
    wait_health(main)

    assert psql_json(main, indexers_sql) == indexers
    assert psql_json(main, providers_sql) == providers
    assert psql_json(main, settings_sql) == settings

    # 3. Preservation of user-managed settings (seed vs managed) + destination resolution
    psql_exec(main, """
      UPDATE request_indexers SET enabled = false WHERE adapter_type = 'project-gutenberg';
      UPDATE metadata_http_providers SET enabled = false WHERE key = 'openstax';
      UPDATE app_settings SET value = '91' WHERE key = 'book_request_auto_grab_min_score';
      UPDATE app_settings
        SET value = jsonb_set(
          jsonb_set(value::jsonb, '{fields,narrators,providers}', '["audible","audiosilo-recordings"]'::jsonb),
          '{fields,title}', '{"enabled":true,"mergeStrategy":"overwrite","providers":["openlibrary"]}'::jsonb
        )::text
        WHERE key = 'metadata_fetch_preferences';
      INSERT INTO libraries (id, name) VALUES (10, 'Reading'), (20, 'Listening');
      INSERT INTO library_folders (id, library_id, path) VALUES
        (11, 10, '/srv/custom-books'),
        (21, 20, '/srv/custom-audio');
    """)
    main.succeed("systemctl restart bookorbit.service")
    main.wait_for_unit("bookorbit.service")
    wait_health(main)

    after_indexers = {
        row["adapter"]: row["enabled"]
        for row in psql_json(main, "SELECT json_agg(json_build_object('adapter', adapter_type, 'enabled', enabled)) FROM request_indexers;")
    }
    assert after_indexers["project-gutenberg"] is False, after_indexers
    assert after_indexers["reading-list"] is True, after_indexers

    after_providers = {
        row["key"]: row["enabled"]
        for row in psql_json(main, "SELECT json_agg(json_build_object('key', key, 'enabled', enabled)) FROM metadata_http_providers;")
    }
    assert after_providers["openstax"] is False, after_providers

    after_settings = psql_json(main, "SELECT json_object_agg(key, value) FROM app_settings;")
    assert after_settings["book_request_auto_grab_min_score"] == "91", after_settings
    assert after_settings["book_request_default_library_ebook"] == "10", after_settings
    assert after_settings["book_request_default_folder_ebook"] == "11", after_settings
    assert after_settings["book_request_default_library_audiobook"] == "20", after_settings
    assert after_settings["book_request_default_folder_audiobook"] == "21", after_settings
    after_prefs = json.loads(after_settings["metadata_fetch_preferences"])
    assert after_prefs["fields"]["narrators"]["providers"] == ["audiosilo-recordings", "audible"], after_prefs
    assert after_prefs["fields"]["title"] == {
        "enabled": True,
        "mergeStrategy": "overwrite",
        "providers": ["openlibrary"],
    }, after_prefs

    # 4a. Search-only catalogue exclusion regression (auto-approve vs manual /releases)
    py_main(r"""
      import json
      import secrets
      import subprocess
      from pathlib import Path
      from time import monotonic, sleep
      from urllib.error import HTTPError
      from urllib.request import Request, urlopen
      from uuid import uuid4

      env = {}
      for line in Path("/var/lib/bookorbit-secrets/server.env").read_text().splitlines():
          if "=" in line:
              k, v = line.split("=", 1)
              env[k] = v

      def api(path, data=None, **headers):
          req = Request(
              "http://127.0.0.1:3000/api/v1/" + path,
              json.dumps(data).encode() if data is not None else None,
              {"Content-Type": "application/json", **headers},
          )
          with urlopen(req, timeout=15) as resp:
              return json.load(resp)

      account = {"username": "lifecycle", "password": "Qa9!" + secrets.token_hex(16)}
      api("auth/setup", {**account, "name": "Lifecycle", "email": "life@example.org"}, **{"x-setup-token": env["SETUP_BOOTSTRAP_TOKEN"]})
      token = api("auth/login", {**account, "clientKind": "native", "deviceLabel": "vm"})["accessToken"]
      req_key = api("api-keys", {"name": "requests", "access": "write", "permissions": ["manage_book_requests"]}, Authorization="Bearer " + token)["token"]
      owner = int(api("auth/me", **{"X-Api-Key": req_key})["id"])
      queries = Path("/var/lib/bookorbit/catalogue-queries")
      sql = f"INSERT INTO book_requests (user_id, media_kind, status, title, target_library_id, target_folder_id, dedupe_key) VALUES ({owner}, 'ebook', 'pending', 'Optics', 10, 11, '{uuid4()}') RETURNING id;"
      request_id = int(subprocess.check_output(
          ["su", "-", "postgres", "-s", "/bin/sh", "-c", "psql -XqtA -v ON_ERROR_STOP=1 -d bookorbit"],
          input=sql,
          text=True,
      ).strip())
      base = f"admin/book-requests/{request_id}"
      api(base + "/approve", {}, **{"X-Api-Key": req_key})
      deadline = monotonic() + 30
      while True:
          rows = api("admin/book-requests?status=approved", **{"X-Api-Key": req_key})["items"]
          if any(row["id"] == request_id and row["failureCode"] == "BELOW_SCORE_FLOOR" for row in rows):
              break
          if monotonic() >= deadline:
              raise AssertionError(f"Auto-approve never finished: {rows}")
          sleep(0.2)
      assert not queries.exists(), "Automatic approval contacted the search-only catalogue"

      result = api(base + "/releases", **{"X-Api-Key": req_key})
      assert queries.read_text().splitlines() == ["Optics"]
      cat_idx = [row for row in result["indexers"] if row["indexerName"] == "Local bibliography"]
      assert len(cat_idx) == 1 and cat_idx[0]["count"] == 0 and cat_idx[0]["catalogueCount"] == 3, result
      book, observed, unknown = result["catalogue"]
      assert book["indexerName"] == "Local bibliography" and book["source"] == "Reading list"
      assert book["year"] == "2017" and "seeders" not in book
      assert observed["seeders"] == 0 and observed["leechers"] == 2
      assert unknown["seeders"] is None and unknown["checkedAt"] is None
      assert "guid" not in unknown and "url" not in unknown
      try:
          api(base + "/releases/inspect", {"indexerId": cat_idx[0]["indexerId"], "releaseGuid": "not-a-release"}, **{"X-Api-Key": req_key})
      except HTTPError as err:
          assert err.code == 400, err.code
      else:
          raise AssertionError("Catalogue record became inspectable as a release")
      assert api(base + "/releases/search", {"title": "Unlisted"}, **{"X-Api-Key": req_key})["catalogue"] == []
    """)

    # 5. Credential rotation for bookorbit-soulseek-worker
    py_main("""
      from pathlib import Path
      Path("/run/test-slskd/key").write_text("rotated-slskd-key")
      Path("/run/test-slskd/expected-key").write_text("rotated-slskd-key")
    """)
    main.succeed("systemctl restart bookorbit-soulseek-worker.service")
    health = json.loads(
        main.succeed("curl -fsS --unix-socket /run/bookorbit-soulseek-worker.sock http://localhost/health")
    )
    assert health == {"ok": True}, health
    status = main.succeed(
        "curl -sS -o /dev/null -w '%{http_code}' -H 'X-API-Key: initial-slskd-key' http://127.0.0.1:5030/api/v0/application"
    ).strip()
    assert status == "401", status

    # 6. Interrupted Soulseek transfer recovery from persisted 'pending' row
    py_main(r"""
      import json
      import sqlite3
      import subprocess
      from pathlib import Path

      job_id = "a" * 64
      guid = "b" * 64
      batch_id = "11111111-2222-4333-8444-555555555555"
      payload = b"sample-epub-bytes"
      batch_dir = Path("/srv/slskd/complete/bookorbit") / batch_id
      batch_dir.mkdir(parents=True, exist_ok=True)
      batch_dir.chmod(0o755)
      book = batch_dir / "Sample Book.epub"
      book.write_bytes(payload)
      book.chmod(0o644)
      candidate = {
          "peer": "mockpeer",
          "title": "Sample Book.epub",
          "format": "epub",
          "automatic": True,
          "files": [{"name": "Sample Book.epub", "filename": "Books\\Sample Book.epub", "size": len(payload)}],
      }

      subprocess.run(["systemctl", "stop", "bookorbit-soulseek-worker.service"], check=True)
      db_path = Path("/var/lib/private/bookorbit-soulseek-worker/worker.sqlite")
      assert db_path.exists(), f"Missing worker DB at {db_path}"
      with sqlite3.connect(db_path) as db:
          db.execute(
              "INSERT INTO jobs (id, guid, batch, candidate, state, updated) VALUES (?, ?, ?, ?, 'pending', unixepoch())",
              (job_id, guid, batch_id, json.dumps(candidate)),
          )
          db.commit()
      Path("/run/test-slskd/events.jsonl").write_text("")
      subprocess.run(["systemctl", "start", "bookorbit-soulseek-worker.service"], check=True)
    """)
    job_id = "a" * 64
    guid = "b" * 64
    batch_id = "11111111-2222-4333-8444-555555555555"
    recovered = json.loads(
        main.succeed(
            "curl -fsS -X POST --unix-socket /run/bookorbit-soulseek-worker.sock "
            "-H 'Content-Type: application/json' "
            + f"-d '{{\"guid\":\"{guid}\"}}' http://localhost/jobs/{job_id}"
        )
    )
    assert recovered["state"] == "ready" and recovered["received"] == 17 and recovered["total"] == 17, recovered
    polled = json.loads(
        main.succeed(
            f"curl -fsS --unix-socket /run/bookorbit-soulseek-worker.sock http://localhost/jobs/{job_id}"
        )
    )
    assert polled["state"] == "ready", polled
    downloaded = main.succeed(
        f"curl -fsS --unix-socket /run/bookorbit-soulseek-worker.sock http://localhost/jobs/{job_id}/files/0"
    )
    assert downloaded == "sample-epub-bytes", repr(downloaded)
    events = [
        json.loads(line)
        for line in main.succeed("cat /run/test-slskd/events.jsonl").splitlines()
        if line.strip()
    ]
    batch_gets = [e for e in events if e["method"] == "GET" and e.get("batchId") == batch_id]
    batch_posts = [e for e in events if e["method"] == "POST" and e.get("batchId") == batch_id]
    assert len(batch_gets) == 1 and batch_gets[0]["status"] == 404, events
    assert len(batch_posts) == 1 and batch_posts[0]["status"] == 200, events
    db_state = main.succeed(
        f"sqlite3 /var/lib/private/bookorbit-soulseek-worker/worker.sqlite \"SELECT state FROM jobs WHERE id = '{job_id}'\""
    ).strip()
    assert db_state == "ready", db_state

    # 7. Catalogue unavailability: offline refresh fails, persisted OpenStax still serves
    py_main("""
      import json
      import os
      import shutil
      import time
      from pathlib import Path

      target = Path("/var/cache/bookorbit-metadata/openstax.json")
      target.parent.mkdir(parents=True, exist_ok=True)
      catalogue = [
          {
              "id": 42,
              "book_state": "live",
              "title": "College Physics",
              "authors": [{"type": "author", "value": {"name": "Paul Peter Urone"}}],
              "digital_isbn_13": "9781938168000",
              "book_subjects": [{"subject_name": "Physics"}],
              "publish_date": "2012-06-21",
              "meta": {"locale": "en", "html_url": "https://openstax.org/details/books/college-physics"},
          }
      ]
      target.write_text(json.dumps(catalogue))
      shutil.chown(target, user="bookorbit", group="bookorbit")
      target.chmod(0o644)
      stale = time.time() - 2 * 86400
      os.utime(target, (stale, stale))
    """)
    gutenberg_rc, _ = main.execute("systemctl start bookorbit-gutenberg.service")
    openstax_rc, _ = main.execute("systemctl start bookorbit-openstax.service")
    assert gutenberg_rc != 0, "Expected Gutenberg refresh to fail offline"
    assert openstax_rc != 0, "Expected stale OpenStax refresh to fail offline"
    assert main.succeed("systemctl is-active bookorbit.service").strip() == "active"
    assert main.succeed("systemctl is-active bookorbit-metadata.service").strip() == "active"
    wait_health(main)
    stax_resp = json.loads(
        main.succeed("curl -fsS 'http://127.0.0.1:6063/openstax/search?query=College+Physics'")
    )
    assert len(stax_resp["matches"]) == 1, stax_resp
    assert stax_resp["matches"][0]["title"] == "College Physics", stax_resp
    assert stax_resp["matches"][0]["isbn13"] == "9781938168000", stax_resp

    # 4b. Specialisation removing project-gutenberg plugin cleanly
    main.succeed("/run/booted-system/specialisation/without-gutenberg/bin/switch-to-configuration test")
    main.wait_for_unit("bookorbit.service")
    wait_health(main)
    main.wait_for_unit("mock-slskd.service")

    binds = main.succeed("systemctl show -p BindReadOnlyPaths --value bookorbit.service")
    assert "project-gutenberg" not in binds, binds
    assert "reading-list/index.mjs" in binds, binds
    assert "soulseek/index.mjs" in binds, binds
    main_pid = main.succeed("systemctl show -p MainPID --value bookorbit.service").strip()
    mountinfo = main.succeed(f"cat /proc/{main_pid}/mountinfo")
    assert "/plugins/indexers/project-gutenberg/index.mjs" not in mountinfo, mountinfo
    assert "/plugins/indexers/reading-list/index.mjs" in mountinfo, mountinfo
    assert "/plugins/indexers/soulseek/index.mjs" in mountinfo, mountinfo

    # 8. External PostgreSQL configuration (no local PostgreSQL on client)
    extdb.start()
    extdb.wait_for_unit("postgresql.service")
    psql_exec(extdb, """
      CREATE EXTENSION IF NOT EXISTS vector;
      CREATE EXTENSION IF NOT EXISTS unaccent;
      CREATE EXTENSION IF NOT EXISTS pg_trgm;
      CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
    """)
    client.start()
    client.wait_for_unit("bookorbit.service")
    assert_oneshot_succeeded(client, "bookorbit-bootstrap.service")
    assert_oneshot_succeeded(client, "bookorbit-migrate.service")
    wait_health(client)
    pg_rc, _ = client.execute("systemctl is-active postgresql.service")
    assert pg_rc != 0, "client node must not run a local PostgreSQL service"
    table_count = int(
        psql_json(extdb, "SELECT count(*) FROM information_schema.tables WHERE table_schema = 'public';")
    )
    assert table_count > 0, f"Expected migrated tables on extdb, got {table_count}"
  '';
}
