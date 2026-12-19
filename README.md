# bookorbit-flake

An independent extension to the native NixOS [BookOrbit](https://github.com/bookorbit/bookorbit) service. It supplies a pinned server, five optional request indexers, local Gutenberg search, a read-aloud worker and library tools. Tested on `x86_64-linux` with the [locked Nixpkgs](flake.lock). No container, public endpoint or separate BookOrbit fork is required.

## Install

Add the input to your system flake:

```nix
inputs.bookorbit = {
  url = "github:gsmith-alvarez/bookorbit-flake";
  inputs.nixpkgs.follows = "nixpkgs";
};
```

Include `inputs.bookorbit.nixosModules.default` in `nixpkgs.lib.nixosSystem`'s `modules` list alongside your host module. Your Nixpkgs must include the native `services.bookorbit` module and the toolchain used by the [package](pkgs/default.nix). Example host configuration:

```nix
services.bookorbit = {
  enable = true;
  environmentFile = "/run/secrets/bookorbit.env";
  libraryRoot = "/srv/library";
  environment = {
    HOST = "127.0.0.1";
    PORT = 3000;
    APP_URL = "http://127.0.0.1:3000";
    LIBRARY_BROWSE_ROOT = "/srv/library";
    BOOK_DOCK_PATH = "/srv/library/book-dock";
  };
  plugins = {
    librivox.enable = true;
    project-gutenberg.enable = true;
    standard-ebooks.enable = true;
  };
};
```

Before activation, provision the runtime environment file outside the Nix store. On a **new** install, generate independent persistent random values for `JWT_SECRET`, `SETUP_BOOTSTRAP_TOKEN`, `MIGRATION_ENCRYPTION_KEY`, `EMAIL_ENCRYPTION_KEY` and `BOOK_REQUEST_ENCRYPTION_KEY` (for example, 32 random bytes encoded as hex per key). Keep the file root-only. On an existing server, **reuse your keys** and back up PostgreSQL and application data before upgrading. Nix generation rollback does not reverse database migrations.

Create `books`, `audiobooks` and `book-dock` under the library root with access for the service user. If overriding `environment.APP_DATA_PATH`, prepare a writable directory before the migration and worker units start. Configure your own TLS proxy, storage, backups and download clients. After activation, open your configured URL and use the bootstrap token for initial setup.

## Indexers

Every source is opt-in via `services.bookorbit.plugins.<name>.enable`. Only enable sources you trust and use them for material you are entitled to obtain. Plugins run **inside BookOrbit**, with its access to files and credentials.

| Name | Source and delivery |
| --- | --- |
| `librivox` | [LibriVox](https://github.com/orbit-plugins/bookorbit-open-plugins), public-domain audio |
| `project-gutenberg` | Local full-text search of the [Gutenberg catalogue](https://www.gutenberg.org/ebooks/offline_catalogs.html); selected EPUBs come from the mirror |
| `standard-ebooks` | [Standard Ebooks](https://github.com/norbsmaq/bookorbit-standard-ebooks), EPUB preferred; optional Patrons Circle feed |
| `audiobookbay` | [AudiobookBay](https://github.com/MichelfrancisBustillos/bookorbit-audiobookbay), audiobook magnets; requires a torrent client |
| `libgen` | [Library Genesis](https://github.com/orbit-plugins/bookorbit-plugins-extra), EPUB, PDF and AZW3 direct files |

Code is mounted read-only. Update through Nix rather than the in-app updater. On startup, missing sources are registered in the native local PostgreSQL database. Names, URLs, credentials and disabled flags on existing rows are preserved. Disable a source in Requests before removing its plugin; removing code does not delete database records. For a remote database or custom database user set `registerSources = false`, leave automation off and configure sources in Requests manually.

The Gutenberg timer checks after activation and daily thereafter. It replaces the catalogue weekly only after a successful rebuild. Check `journalctl -u bookorbit-gutenberg.service` for the indexed count. Searches require the first sync but no subsequent network access. Transfers still require the mirror.

## Optional services and tools

- `services.bookorbit.readAloud.enable = true` starts the loopback alignment worker (`readAloud.port`, default `8787`). Set `libraryRoot` and provide `READ_ALOUD_WORKER_TOKEN` in the runtime environment file shared with the server.
- `services.bookorbit.automation.enable = true` resolves request destinations from registered `books` and `audiobooks` folders under `libraryRoot`. Missing or ambiguous folders clear that destination. Set `automation.settingsFile` to a non-secret JSON object of request settings, for example `{"book_request_auto_grab_enabled":false}`. Managed values are reapplied on restart. A managed audiobook profile gets a final English 64 kbps MP3 tier restricted to enabled LibriVox sources when registered by this module.
- `bookorbit-library libraries --dry-run` previews registration of the two watched folders. Remove `--dry-run` to register. Set `subjectsFile` to a JSON object such as `{"History":"History"}` for `bookorbit-library scopes` (shared Smart Scopes) or `bookorbit-library collections` (private static collections). Use `--dry-run` first. The CLI prompts for your local administrator login. Without the module, supply `--root`, `--port` and, for subject commands, `--subjects`.
- `nix build .#bookorbit-downloads` provides `bookorbit-downloads qbittorrent PROFILE_DIRECTORY DESTINATION` and `bookorbit-downloads shelfmark CONFIG_DIRECTORY BOOKORBIT_URL LIBRARY_ROOT`. Run as the respective service user **before** that client starts. The module exposes the package as `services.bookorbit.downloadsPackage`; it does not change clients on its own.

## Updates and testing

The [pins](pkgs/pins.json) record BookOrbit and external plugin versions. Daily and manual GitHub Actions check upstream releases and propose tested changes by pull request, never by automatic merge or deployment. Fork maintainers must allow Actions to create pull requests. Review upstream code and release notes, especially migrations. Run `python3 scripts/update.py` to refresh pins locally and `nix flake check --print-build-logs` to build the units, run plugin fixtures and exercise the loader and migrations with temporary PostgreSQL.

In the **consuming** flake, run `nix flake update bookorbit`, review the lockfile and build your system before activating. This updates the dependency, not your running server.

## License

[MIT](LICENSE) applies to original code in this repository. BookOrbit, Nixpkgs and third-party plugins are fetched separately and retain their own licenses.
