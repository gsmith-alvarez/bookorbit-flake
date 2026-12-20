# BookOrbit for NixOS

Run [BookOrbit](https://github.com/bookorbit/bookorbit) on NixOS with your own storage, download clients, and reverse proxy. Plugins, destinations, request rules, metadata preferences, and download clients are declared as NixOS options, with explicit ownership modes so UI edits can stay yours when you want them to.

If you only need the stock server, use [NixOS's built-in service](https://github.com/NixOS/nixpkgs/blob/master/nixos/modules/services/web-apps/bookorbit.nix) instead. This flake adds pinned indexers, offline Project Gutenberg search, search-only catalogues, an isolated Soulseek worker, optional download client setup, external metadata providers, and a read-aloud worker.

## Quickstart

Add the flake input:

```nix
inputs.bookorbit.url = "github:gsmith-alvarez/bookorbit-flake";
```

Import `inputs.bookorbit.nixosModules.default` and enable the basics:

```nix
services.bookorbit = {
  enable = true;
  generateSecrets = true; # new installs only
  libraryRoot = "/srv/library";
  plugins = {
    librivox.enable = true;
    project-gutenberg.enable = true;
  };
};
```

1. Make sure `/srv/library/{books,audiobooks,book-dock}` are readable (and writable where imports land) by the `bookorbit` user.
2. Build and switch. Open `http://127.0.0.1:3000`, read `SETUP_BOOTSTRAP_TOKEN` from `/var/lib/bookorbit-secrets/server.env` as root to finish setup, and back up that file alongside your database and library.
3. Run `bookorbit-library libraries --dry-run`, then run it without `--dry-run` to register folders and scan them. Restart `bookorbit.service` afterward if you use automatic destinations.

Already running BookOrbit? Leave `generateSecrets = false` and point `environmentFile` at your existing runtime secrets file. See [Configuration](docs/configuration.md#secrets-and-existing-installs).

## Guides

- [Configuration](docs/configuration.md) — ownership modes, paths, secrets, external PostgreSQL, download clients, and read-aloud.
- [Indexers & metadata](docs/indexers-and-metadata.md) — bundled plugins, extra and search-only catalogues, metadata providers, OpenStax timer, and field rules.
- [Soulseek](docs/soulseek.md) — native Requests integration, worker isolation, and retiring the old companion.

Examples: [minimal.nix](docs/examples/minimal.nix), [full.nix](docs/examples/full.nix), and [external-db.nix](docs/examples/external-db.nix).

[MIT](LICENSE) covers original code in this repository.
