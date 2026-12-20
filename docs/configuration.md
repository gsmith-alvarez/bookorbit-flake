# Configuration

Most settings take an ownership mode so Nix and the BookOrbit UI stop fighting each other:

- `managed` — keep declared items matching your config on every restart. Undeclared items stay untouched.
- `seed` — create missing entries once, then leave UI edits alone.
- `unmanaged` — leave the database alone completely.

All SQL changes run together in one transaction before `bookorbit.service` starts, so a bad setting rolls everything back instead of leaving things half-applied.

| Domain | Option | Default |
| --- | --- | --- |
| Request indexers | `services.bookorbit.indexers.mode` | `"seed"` if `registerSources`, else `"unmanaged"` |
| Request policy | `services.bookorbit.automation.mode` | `"managed"` if `automation.enable`, else `"unmanaged"` |
| Default destinations | `services.bookorbit.automation.destinationsMode` | `"managed"` if `automation.enable`, else `"unmanaged"` |
| Metadata providers | `services.bookorbit.metadataProviders.registrationMode` | `"seed"` if `registerSources`, else `"unmanaged"` |
| Metadata field rules | `services.bookorbit.metadataProviders.fieldRulesMode` | `"managed"` if rules are set, else `"unmanaged"` |
| Download clients | `services.bookorbit.connections.mode` | `"managed"` (override per client with `mode`) |

`registerSources` defaults to `true` when using local PostgreSQL as the `bookorbit` user. Any active SQL mode requires that local database setup.

## Paths and libraries

```nix
services.bookorbit = {
  libraryRoot = "/srv/library"; # sets books, audiobooks, book-dock defaults
  paths = {
    books = "/mnt/library/EPUB";
    audiobooks = "/mnt/audio/Spoken Word";
    dock = "/mnt/incoming/review";
  };
  environment = {
    PORT = 6061;
    HOST = "127.0.0.1";
    APP_URL = "https://books.example.org";
    TRUST_PROXY = "loopback";
  };
};
```

- Set any path under `paths` to `null` to leave it unmanaged. Use absolute paths without `..`. Keep books, audiobooks and the dock separate: none can be inside another. Repeated slashes, `.` and trailing slashes do not make paths distinct. Avoid symlink aliases; validation does not inspect the filesystem.
- Automatic destinations only resolve when exactly one library folder matches a path; missing or ambiguous folders stay empty rather than guessing.
- Request settings under `automation.settings` / `automation.settingsFile` must start with `book_request_` and exclude destination keys.
- To create subject shelves, set `subjectsFile` to a JSON map like `{"History":"History"}` and run `bookorbit-library scopes --dry-run` (or `collections --dry-run`), then drop `--dry-run` to apply.

## Secrets and existing installs

- **New install:** set `generateSecrets = true`. First boot creates `/var/lib/bookorbit-secrets/server.env` with `JWT_SECRET`, `SETUP_BOOTSTRAP_TOKEN`, `MIGRATION_ENCRYPTION_KEY`, `EMAIL_ENCRYPTION_KEY`, `BOOK_REQUEST_ENCRYPTION_KEY`, and `READ_ALOUD_WORKER_TOKEN`. Back it up with your database.
- **Existing install:** keep `generateSecrets = false` and set `environmentFile = "/run/secrets/bookorbit.env";` (always a quoted runtime path, never a Nix path).

## External PostgreSQL

Set `createDatabaseLocally = false`, put `DATABASE_URL` in your `environmentFile`, and enable the `vector`, `unaccent`, `pg_trgm`, and `uuid-ossp` extensions before migrating. Keep all SQL ownership modes `"unmanaged"` (the default when `registerSources` is `false`) and register indexers and metadata providers in the UI. See [external-db.nix](examples/external-db.nix).

## Download clients

Two separate options cover download clients:

- **`connections`** talks to BookOrbit's local HTTP API using a runtime `apiKeyFile` (a read/write key with *Manage app settings*) and optional per-client `passwordFile`. It works with external PostgreSQL too. Supported adapters: `qbittorrent`, `transmission`, `deluge`, `rtorrent`, `nzbget`, `sabnzbd`, `torbox`. Active clients except `torbox` need `pathMappings` for their completed folders. Clients in `unmanaged` mode load no credentials and need no mappings. If all clients are unmanaged, no API key or service is needed. After rotating a secret file, run `systemctl restart bookorbit-connections.service`.
- **`integrations`** configures categories directly on local NixOS services (`qbittorrent`, `sabnzbd`, or `shelfmark`) during their startup. Note that `sabnzbd` depends on unfree `unrar`.

## Read-aloud worker

Set `services.bookorbit.readAloud.enable = true` to run the alignment worker on `127.0.0.1:<port>` (default `8787`). It needs at least one library path (without commas or trailing spaces) and `READ_ALOUD_WORKER_TOKEN` in your `environmentFile`.
