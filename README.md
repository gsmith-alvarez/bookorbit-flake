# BookOrbit for NixOS

[![CI](https://github.com/gsmith-alvarez/bookorbit-flake/actions/workflows/ci.yml/badge.svg)](https://github.com/gsmith-alvarez/bookorbit-flake/actions/workflows/ci.yml)

Use [BookOrbit](https://github.com/bookorbit/bookorbit) with the storage, download clients and proxy you already run. Declare which plugins load, where downloads land, and how requests are filed. Rebuilding does not require reinstalling plugins in the UI.

**Do you need this?** For just the server, use [NixOS's native service](https://github.com/NixOS/nixpkgs/blob/master/nixos/modules/services/web-apps/bookorbit.nix). This flake extends that service with pinned indexers, offline Gutenberg search, optional client provisioning, request policy, a read-aloud worker and signed substitutes. No Nixarr, container, public endpoint or particular storage layout required. It does not install download clients, expose ports, move media or configure a proxy for you.

## First install

Tested on `x86_64-linux`. Use a recent NixOS with the native `services.bookorbit` module. Add this input alongside `nixpkgs` in your system flake:

```nix
inputs.bookorbit.url = "github:gsmith-alvarez/bookorbit-flake";
```

Add `inputs.bookorbit.nixosModules.default` to your host's `nixpkgs.lib.nixosSystem` modules. Keep the flake's own Nixpkgs pin for binary compatibility; your OS can use a different revision. In your host configuration:

```nix
services.bookorbit = {
  enable = true;
  generateSecrets = true; # new installations only
  libraryRoot = "/srv/library";
  plugins.librivox.enable = true;
  plugins.project-gutenberg.enable = true;
};
```

1. Make `/srv/library/{books,audiobooks,book-dock}` accessible to the service account (`bookorbit` by default). Grant write access where you want downloads filed. For shared storage, set `services.bookorbit.group` to an existing group and check mount ordering and permissions. No recursive ownership changes are made.
2. Build and activate your system. Native PostgreSQL is the default. Open `http://127.0.0.1:3000` on the host or through an SSH tunnel. For setup, read **only** `SETUP_BOOTSTRAP_TOKEN` from `/var/lib/bookorbit-secrets/server.env` as root. Back up that file, the database, library and application data together.
3. Run `bookorbit-library libraries --dry-run` on the host, then omit `--dry-run` to register watched folders and start scanning. Log in when prompted. Existing folders are not moved. If using automatic destinations, restart BookOrbit after registration.

**Existing installation:** do not generate new keys. Set `environmentFile = "/run/secrets/bookorbit.env";` instead, using your existing persistent `JWT_SECRET`, `SETUP_BOOTSTRAP_TOKEN`, `MIGRATION_ENCRYPTION_KEY`, `EMAIL_ENCRYPTION_KEY`, `BOOK_REQUEST_ENCRYPTION_KEY` and, for the worker, `READ_ALOUD_WORKER_TOKEN`. Use a quoted path, never a Nix file literal or plaintext values in your flake. Back up before migration. Reverting a system generation does not undo SQL migrations.

## Use your own layout

These examples extend `services.bookorbit`. Omit any feature you don't need.

```nix
services.bookorbit = {
  paths = {
    books = "/mnt/library/EPUB";
    audiobooks = "/mnt/audio/Spoken Word";
    dock = "/mnt/incoming/review";
  };
  environment = {
    PORT = 6061;
    APP_URL = "https://books.example.org";
    TRUST_PROXY = "loopback"; # only for a trusted proxy on this host
    LIBRARY_BROWSE_ROOT = "/mnt";
  };
  readAloud.enable = true;
};
```

`libraryRoot` supplies defaults for `paths.books`, `paths.audiobooks`, `paths.dock` and `LIBRARY_BROWSE_ROOT`. Override one path or set it to `null` to leave it unmanaged. Without `libraryRoot`, set only the paths you use. Set `LIBRARY_BROWSE_ROOT` to the smallest common parent the UI may browse. A custom `environment.APP_DATA_PATH` must be writable before migration. The server listens on loopback by default; keep it there for the local client provisioner. Set `environment.HOST` explicitly for direct network access and manage your firewall separately.

For an external PostgreSQL database set `createDatabaseLocally = false`, supply `DATABASE_URL` in the runtime environment file and provision `vector`, `unaccent`, `pg_trgm` and `uuid-ossp` before migration. With external PostgreSQL or a custom user the module defaults to manual source registration. Leave SQL automation off. The download-client API integration still works.

## Connect download clients

There are two independent sides. **`connections`** writes to BookOrbit through its API, including for remote clients. **`integrations`** configures categories on optional local NixOS services. Neither is required to use the other. Skip both to manage clients in the UI.

### BookOrbit side

After the first login, create a dedicated **Read and write** key with **Manage app settings** under Settings → You → API keys. Store it in a root-readable runtime file. Store each client password or API key in its own single-line file. These are different credentials. Systemd delivers them with `LoadCredential`; the flake contains only paths.

```nix
services.bookorbit.connections = {
  apiKeyFile = "/run/keys/bookorbit-provisioner";
  clients = {
    qBittorrent = {
      adapterType = "qbittorrent";
      baseUrl = "http://127.0.0.1:8080";
      username = "reader";
      passwordFile = "/run/keys/qbittorrent";
      allowPrivateAddress = true;
      pathMappings = [ { remotePath = "/srv/downloads/torrents/bookorbit"; } ];
    };
    SABnzbd = {
      adapterType = "sabnzbd";
      baseUrl = "https://news.example.org";
      passwordFile = "/run/keys/sabnzbd-api-key";
      pathMappings = [ {
        remotePath = "/downloads/complete/bookorbit";
        localPath = "/mnt/news/bookorbit";
      } ];
    };
  };
};
```

`remotePath` is what the client reports after completion. `localPath` is where **the same files** are visible to BookOrbit; it defaults to `remotePath`. A mapping is an import allowlist, not a mount. Map completed category folders, not the entire filesystem. Set `allowPrivateAddress` for loopback or LAN clients. Use TLS across hosts.

- Supported `adapterType` values: `qbittorrent`, `transmission`, `deluge`, `rtorrent`, `nzbget`, `sabnzbd`, `torbox`. TorBox can stage its own files.
- Defaults: `category = "bookorbit"`, `enabled = true`, `priority = 1` (1–100), `useHardlinks = true`, `removeCompletedDownloads = false`, `allowPrivateAddress = false`. Shared filesystems allow hardlinks; otherwise allow space for copies.
- Display names identify managed rows. Removing a declaration stops management, **not** the client. Changing a name creates a different row. Omit `passwordFile` to preserve a saved credential; supply it when changing a credentialed endpoint. Restart `bookorbit-connections.service` after rotating keys. Check `journalctl -u bookorbit-connections.service` and use the UI's client test for connectivity.

### Local client side

With the corresponding native services already enabled (including via Nixarr):

```nix
services.bookorbit.integrations = {
  qbittorrent = {
    enable = true;
    directory = "/srv/downloads/torrents/bookorbit";
  };
  sabnzbd = {
    enable = true;
    directory = "/srv/downloads/usenet/bookorbit";
  };
};
```

Both use `category = "bookorbit"` by default. Match this to the BookOrbit side. Prepare writable directories and shared access first. qBittorrent merges `categories.json` before startup; override `configDirectory` for a custom profile. SABnzbd repairs and unpacks before import. Don't declare the same category twice. For an existing local `shelfmark.service`, set `integrations.shelfmark.enable` and `integrations.shelfmark.configDirectory` to seed missing dock, audiobook and URL settings without replacing existing choices.

## Soulseek

Enable the **native indexer** for Requests, the **browser companion** for manual uploads, or both. Both use an existing local slskd 0.26.2 instance. Only use material you are allowed to download. **Searches disclose terms to the Soulseek network**, including title and author for automatic requests.

```nix
services.bookorbit.plugins.soulseek.enable = true;
services.bookorbit.soulseek = {
  enable = false; # true only if you also want the standalone companion
  apiKeyFile = "/run/keys/slskd"; # runtime file, raw slskd read/write key
  downloads = "/srv/slskd/complete"; # slskd's completed directory
  slskdPort = 5030;
  port = 6062;
};
```

Use normal slskd destination handling (not the literal `{}` override). Create `bookorbit` inside the completed directory, writable by slskd and readable by the enabled services. If needed set `systemd.services.bookorbit-soulseek-worker.serviceConfig.SupplementaryGroups` and the companion's `bookorbit-soulseek` equivalent to a shared group. Make slskd reachable on loopback; a local proxy into a VPN namespace works.

### Native Requests indexer

Use this flake's BookOrbit package: the plugin alone cannot handle asynchronous peer transfers on stock BookOrbit. Test **Soulseek (slskd)** in Requests. No BookOrbit API key, path mapping or extra TCP port is needed. The project URL is informational. BookOrbit uses a private Unix socket; the worker alone needs the slskd key. The worker keeps peer and transfer details in private state. Search and inspection do not enqueue files.

Manual release searches include Soulseek. If automatic downloads are on, BookOrbit searches it only after the usual searches find no eligible, untried release. The score rewards title and author match rather than invented seed counts. Unattended selection also requires an explicit English label (`[en]`, `[eng]`, `[English]`, parentheses or an English-labelled folder), an available peer, plausible size and a full match. Audio needs a known bitrate; multi-track downloads need explicit complete numbering such as `01 of 12`. Other results remain available for manual review. Check track counts before selecting. Existing profiles, attempt limits and import verification still apply.

Each grab uses one slskd batch. BookOrbit resumes the same batch after restart and stages a copy only after every file succeeds. Allow space for both copies. Cancellation targets only unfinished transfers in that batch. After verifying an import, remove only its `bookorbit/<batch-id>` directory in slskd's completed folder. Disable the source in Requests and finish or cancel existing jobs before removing it.

### Optional companion

Serve the companion at `/` through a **private HTTPS** proxy to `127.0.0.1:6062` or an SSH tunnel. Never expose it to the public internet.

1. Create a dedicated **Read and write** BookOrbit API key with **Manage book requests** only. This is separate from `apiKeyFile`. Enter it at sign-in. The key stays in memory, including during any active upload, never in persistent job records.
2. Choose an approved, searching or failed request with a destination. Review the query before searching: it is shared with Soulseek. Use only authorized sources. Select **View files** to check the edition and track list, then **Queue download**. Multi-track audio is grouped by peer, folder and format; check that all parts were returned. Each M4B is offered separately.
3. Once every file in the batch succeeds, choose **Send to BookOrbit**. Check the request for the final import result. A competing grab can still win before upload. Interrupted uploads can resume while their original BookOrbit manifest is active. **Dismiss** forgets the local job only. Clean up the matching `bookorbit/<batch-id>` directory after verifying your import. The companion never deletes or scans other download folders.

## Indexers and request policy

Each `plugins.<slug>.enable` defaults to false. Plugins execute **inside the server** with its filesystem and credential access. Review code and use only sources you are entitled to access.

| Slug | Source |
| --- | --- |
| `librivox` | [LibriVox](https://github.com/orbit-plugins/bookorbit-open-plugins) public-domain audio |
| `project-gutenberg` | Local search of the [offline catalogue](https://www.gutenberg.org/ebooks/offline_catalogs.html); selected EPUBs download from the mirror |
| `standard-ebooks` | [Standard Ebooks](https://github.com/norbsmaq/bookorbit-standard-ebooks), optional Patrons Circle feed |
| `audiobookbay` | [AudiobookBay](https://github.com/MichelfrancisBustillos/bookorbit-audiobookbay), requires a torrent client |
| `libgen` | [Library Genesis](https://github.com/orbit-plugins/bookorbit-plugins-extra), EPUB, PDF and AZW3 |
| `soulseek` | [slskd](https://github.com/slskd/slskd) via the [private worker](#soulseek), e-books and audiobooks |

`registerSources` seeds missing bundled sources in native local PostgreSQL. UI edits and disabled flags survive restarts. Disable a source in Requests before removing its code. To bring your own pinned plugin, set `extraIndexers.<slug>` to a derivation containing `index.mjs` at its root and register it manually. Code mounts are read-only. The Gutenberg timer checks daily for a weekly refresh; the first sync must finish before searching. See `journalctl -u bookorbit-gutenberg.service`.

```nix
services.bookorbit.automation = {
  enable = true;
  settings = {
    book_request_auto_grab_enabled = true;
    book_request_auto_grab_min_score = 85;
  };
};
```

Automation is off by default. It reapplies configured `book_request_*` settings and resolves managed destinations from registered paths at startup. Missing or ambiguous paths clear only their managed destination. `settings` overrides `settingsFile` (non-secret JSON). Set `librivoxTier = true` to append a final English 64 kbps MP3 tier to a managed audiobook profile for enabled LibriVox sources. This is opt-in for installations upgrading from earlier versions.

`readAloud.enable` starts the local alignment worker on `readAloud.port` (8787). To create subject-based shelves set `subjectsFile` to JSON such as `{"History":"History"}` and use `bookorbit-library scopes --dry-run` for shared Smart Scopes or `bookorbit-library collections --dry-run` for private static collections. Standalone: `nix run .#bookorbit-library -- libraries --books /srv/ebooks --url https://books.example.org --dry-run`.

## Metadata providers

These are optional **metadata** sources, not download indexers. They share one loopback-only service and require no API keys.

```nix
services.bookorbit.metadataProviders = {
  audioSilo.enable = true;
  crossref.enable = true;
  crossref.openAlex = true; # optional DOI-based subjects
  openStax.enable = true;
  port = 6063;
};
```

With local `registerSources`, find them in **Settings → Metadata → Providers → External**. Otherwise add `http://127.0.0.1:6063/<slug>` for each enabled provider, allow private addresses for that entry, test and enable. Use **Edit Metadata → Search** to compare results. Registration preserves disabled entries and does not rewrite field rules or refresh your collection. For automatic enrichment add the provider only to the desired **Metadata → Field Rules**. Disable it there and in External before removing its Nix option.

| Slug | How to choose a match | What leaves the server |
| --- | --- | --- |
| `audiosilo-recordings` | [AudioSilo](https://meta.audiosilo.app) lists narrations separately. Check narrator, publisher and duration. Refresh keeps the recording, not just the work. | Title or ISBN and work IDs |
| `crossref-books` | [Crossref](https://www.crossref.org/) publisher records. Search by ISBN or paste a DOI in the title field. Edition numbers, when deposited, appear in the subtitle. Optional [OpenAlex](https://openalex.org/) topics appear as genres. | Title and author, ISBN or DOI to Crossref; only DOIs to OpenAlex |
| `openstax` | [OpenStax](https://openstax.org/) textbooks. Include volume or edition in the title, or use the digital or print ISBN. | Catalogue requests only; searches are local |

An invalid or mismatched ISBN does not fall back to a title search. Clear it to search by title instead. The OpenStax catalogue refreshes on demand after a day. If OpenAlex limits anonymous requests, Crossref still returns its own metadata.

## Signed binaries and updates

The small optional module `inputs.bookorbit.nixosModules.cache` adds [the GitHub Releases cache](https://github.com/gsmith-alvarez/bookorbit-flake/releases/tag/nix-cache) and its [public key](cache-public-key) to Nix. **Only import it if you trust this publisher for store paths system-wide.** For the first build, configure and activate the cache before enabling BookOrbit, or use this one-command alternative as a trusted Nix user:

```sh
nix build github:gsmith-alvarez/bookorbit-flake#bookorbit \
  --extra-substituters https://github.com/gsmith-alvarez/bookorbit-flake/releases/download/nix-cache \
  --extra-trusted-public-keys 'bookorbit-flake-1:5DZ3YIQIUl893PgY4RM6B88bBdHPMulfFNuRmk4PnZ4='
```

Keep `cache.nixos.org` enabled for standard dependencies. GitHub hosts the remaining runtime paths for `x86_64-linux`, not whole NixOS systems. Custom `package` overrides or following a different Nixpkgs revision can change store paths and require local builds.

Daily hosted checks refresh the [pinned server and plugins](pkgs/pins.json), Nixpkgs lock and transitional build recipe. Dependabot handles GitHub Actions. Changed pins must pass `nix flake check` and `nix build --no-link .#cache` before a review PR opens. Tests use disposable PostgreSQL and BookOrbit instances. A failure opens or comments on a tracking issue mentioning the owner. GitHub notification preferences control email delivery. No automatic merge or deployment.

After review, CI rebuilds on `main`, signs and publishes substitutes and verifies the public downloads. The private signing key lives in the main-only `binary-cache` Actions environment. Pull requests cannot publish. Forks run checks only. To test dependency discovery locally use `python3 scripts/update.py` in a clean checkout; it edits the lock and pins. Consumers update with `nix flake update bookorbit` and rebuild after reviewing the diff.

[MIT](LICENSE) covers original code here. BookOrbit, Nixpkgs and external plugins retain their own licenses.
