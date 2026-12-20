# Indexers & Metadata

## Bundled indexers

Every plugin under `services.bookorbit.plugins.<slug>.enable` defaults to `false`. Plugins run inside the BookOrbit process, so review any source you enable.

| Slug | Notes |
| --- | --- |
| `librivox` | Public-domain audiobooks; optional 64 kbps tier via `automation.librivoxTier` |
| `project-gutenberg` | Local index refreshed daily at `05:45` (downloads weekly) |
| `standard-ebooks` | Optional Patrons Circle feed in Requests |
| `audiobookbay` | Needs a torrent download client |
| `libgen` | Defaults to `epub,pdf,azw3` |
| `soulseek` | Uses local `slskd` via the [private worker](soulseek.md) |

Disable a source in Requests before removing its plugin option. Gutenberg refreshes run on `bookorbit-gutenberg.timer` and never block server startup if the mirror is down (`journalctl -u bookorbit-gutenberg.service`).

In `managed` mode, registrations match by display name (case-insensitive), never by adapter alone. A different name creates a separate source. To keep a renamed source's ID, map the plugin slug to its previous display name:

```nix
services.bookorbit.indexers = {
  mode = "managed";
  adoptFrom.librivox = "My audio source";
};
```

Remove the mapping after the rename. If both names already exist, resolve the conflict in the UI first. Manager-owned sources cannot be adopted. Managed reconciliation stops rather than switching adapters or sending saved credentials to a new URL. Remove the credential or metadata provider authorization in the UI before changing the URL, then set it again for the new endpoint.

## Extra and search-only indexers

`services.bookorbit.extraIndexers.<slug>` accepts either a package containing `$out/index.mjs` (registered in the UI) or a package with declarative registration:

```nix
services.bookorbit.extraIndexers.reading-list = {
  package = readingListPkg;
  register = {
    name = "Reading List";
    baseUrl = "https://reading.example.org";
    enabled = true;
    settings = { searchOnly = true; }; # optional
  };
};
```

Slugs must be lowercase alphanumeric/hyphenated, distinct from bundled plugins, and at most 30 characters when `register` is set. Only `index.mjs` is mounted read-only into BookOrbit's plugin directory.

For a search-only catalogue (like a bibliography or swarm lookup that cannot download), implement `searchCatalogue(query, signal)` instead of `search` / `resolveFile` / `fetchTorrentFile`, and set `seedsBack: false`. See [tests/catalogue.mjs](../tests/catalogue.mjs) for the exact shape.

- Required record field: `title`. Optional: `author`, `year`, `language`, `format`, `source`, `seeders` (omit for bibliographies, `null` for unknown), `leechers`, and ISO `checkedAt`.
- Results appear in manual release pickers (up to 40 per source) under **Catalogue matches · Search only**.
- Automatic searches skip search-only plugins completely, and matches can never be scored or downloaded.

## Metadata providers

`bookorbit-metadata` runs on loopback port `6063` by default with no API keys required:

```nix
services.bookorbit.metadataProviders = {
  audioSilo.enable = true;
  crossref.enable = true;
  crossref.openAlex = true; # adds genres using DOIs only
  openStax.enable = true;
};
```

- **AudioSilo Recordings** (`audiosilo-recordings`) keeps each narration separate so refreshes stay pinned to the matched recording ID. A failed work lookup no longer hides matches from other works.
- **Crossref Books** (`crossref-books`) matches books by ISBN, DOI, or title/author. Optional OpenAlex enrichment sends DOIs only and never hides a Crossref match if OpenAlex is unavailable.
- **OpenStax** (`openstax`) searches only the local textbook catalogue at `/var/cache/bookorbit-metadata/openstax.json`. `bookorbit-openstax.timer` refreshes it after activation and daily at `05:55`. Failed refreshes keep the last good snapshot. Until the first successful refresh, OpenStax searches report unavailable rather than fetching the catalogue on demand. To retry immediately, run `systemctl start bookorbit-openstax.service`.

Provider lookups use bounded in-memory caching, deduplicate concurrent requests, fetch AudioSilo works in parallel, and share a 15-second request deadline (inside BookOrbit's 20-second timeout). Invalid or mismatched ISBNs never fall back to a title search.

With external PostgreSQL, register enabled providers manually at `http://127.0.0.1:6063/<slug>` with private addresses allowed.

## Field rules

Declare global metadata field preferences directly in Nix or load a base JSON file:

```nix
services.bookorbit.metadataProviders = {
  fieldRulesMode = "managed"; # or "seed" / "unmanaged"
  fieldRulesFile = ./field-rules.json;
  fieldRules = {
    narrators.providers = [ "audiosilo-recordings" "audible" ];
    genres = {
      enabled = true;
      mergeStrategy = "fillMissing";
      providers = [ "openstax" "crossref-books" ];
    };
  };
};
```

Inline `fieldRules` override matching keys in `fieldRulesFile`. Provider order matters, and undeclared fields are always preserved.
