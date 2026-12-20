{
  pkgs,
  nixpkgs,
  self,
  system,
  plugins,
}:
let
  inherit (nixpkgs) lib;
  readingListPkg = pkgs.runCommand "reading-list" { } ''
    install -Dm444 ${./catalogue.mjs} "$out/index.mjs"
  '';
  unregisteredPkg = pkgs.runCommand "unregistered-extra" { } ''
    install -Dm444 ${./catalogue.mjs} "$out/index.mjs"
  '';
  retiredClient = {
    adapterType = "sabnzbd";
    baseUrl = "http://127.0.0.1:8090";
    passwordFile = "/run/keys/retired";
  };
  host = lib.nixosSystem {
    modules = [
      self.nixosModules.default
      self.nixosModules.cache
      {
        nixpkgs.hostPlatform = system;
        # SABnzbd uses unrar. This exception is local to the test host.
        nixpkgs.config.allowUnfreePredicate = p: lib.getName p == "unrar";
        system.stateVersion = "26.05";
        services = {
          bookorbit = {
            enable = true;
            libraryRoot = "/srv/books";
            generateSecrets = true;
            plugins = builtins.mapAttrs (_: _: { enable = true; }) plugins;
            indexers.mode = "managed";
            indexers.adoptFrom.librivox = "Old audio";
            extraIndexers = {
              reading-list = {
                package = readingListPkg;
                register = {
                  name = "Reading List";
                  baseUrl = "https://reading.example.org";
                  enabled = true;
                  settings = {
                    searchOnly = true;
                  };
                };
              };
              unregistered-extra = unregisteredPkg;
            };
            automation = {
              enable = true;
              mode = "seed";
              destinationsMode = "managed";
              settings.book_request_auto_grab_enabled = true;
            };
            metadataProviders = {
              audioSilo.enable = true;
              crossref.enable = true;
              crossref.openAlex = true;
              openStax.enable = true;
              registrationMode = "seed";
              fieldRulesMode = "managed";
              fieldRules.narrators = {
                providers = [
                  "audiosilo-recordings"
                  "audible"
                ];
              };
            };
            integrations.qbittorrent = {
              enable = true;
              directory = "/srv/torrents/books";
            };
            integrations.sabnzbd = {
              enable = true;
              directory = "/srv/usenet/books";
            };
            connections = {
              mode = "unmanaged";
              clients." News " = retiredClient;
              apiKeyFile = "/run/keys/bookorbit";
              clients.news = {
                mode = "seed";
                adapterType = "sabnzbd";
                baseUrl = "http://127.0.0.1:8080";
                passwordFile = "/run/keys/sab";
                pathMappings = [
                  {
                    remotePath = "/books";
                    localPath = "/srv/usenet/books";
                  }
                ];
              };
            };
            readAloud.enable = true;
            soulseek = {
              enable = true;
              apiKeyFile = "/run/keys/slskd";
              downloads = "/srv/downloads";
            };
          };
          qbittorrent.enable = true;
          sabnzbd.enable = true;
        };
      }
    ];
  };
  nativeOnly = lib.nixosSystem {
    modules = [
      self.nixosModules.default
      {
        nixpkgs.hostPlatform = system;
        system.stateVersion = "26.05";
        services.bookorbit = {
          enable = true;
          registerSources = false;
          connections.clients.old = retiredClient // {
            mode = "unmanaged";
          };
          plugins.soulseek.enable = true;
          extraIndexers.plain = unregisteredPkg;
          soulseek = {
            apiKeyFile = "/run/keys/slskd";
            downloads = "/srv/downloads";
          };
        };
      }
    ];
  };
  units = host.config.system.build.units;
  boService = host.config.systemd.services.bookorbit;
  metaService = host.config.systemd.services.bookorbit-metadata;
  openstaxService = host.config.systemd.services.bookorbit-openstax;
  openstaxTimer = host.config.systemd.timers.bookorbit-openstax;
  preStart = boService.preStart;
  connectionsExec = host.config.systemd.services.bookorbit-connections.serviceConfig.ExecStart;
  countOccurrences = needle: haystack: lib.length (lib.splitString needle haystack) - 1;
  bindPaths = lib.concatStringsSep "\n" boService.serviceConfig.BindReadOnlyPaths;
  unitNames = [
    "bookorbit.service"
    "bookorbit-migrate.service"
    "bookorbit-metadata.service"
    "bookorbit-openstax.service"
    "bookorbit-openstax.timer"
    "bookorbit-gutenberg.service"
    "bookorbit-gutenberg.timer"
    "bookorbit-read-aloud-worker.service"
    "bookorbit-bootstrap.service"
    "bookorbit-connections.service"
    "bookorbit-soulseek.service"
    "bookorbit-soulseek-worker.socket"
    "bookorbit-soulseek-worker.service"
    "qbittorrent.service"
    "sabnzbd.service"
  ];
  linkCommands = lib.concatMapStringsSep "\n" (
    name: ''ln -s ${units.${name}.unit} "$out/${name}"''
  ) unitNames;
  hasFailedAssertion =
    needle: cfg: builtins.any (a: !a.assertion && lib.hasInfix needle a.message) cfg.assertions;
  pathsRejected =
    paths:
    let
      candidate = nativeOnly.extendModules {
        modules = [ { services.bookorbit.paths = paths; } ];
      };
    in
    hasFailedAssertion "distinct and non-nested" candidate.config;
  directoryType = nativeOnly.options.services.bookorbit.paths.books.type;
in
assert host.config.services.bookorbit.package.outPath == self.packages.${system}.bookorbit.outPath;
assert countOccurrences "reconcile.sql" preStart == 1;
assert countOccurrences "/bin/psql" preStart == 1;
assert lib.hasInfix "reading-list/index.mjs" bindPaths;
assert lib.hasInfix "unregistered-extra/index.mjs" bindPaths;
assert metaService.serviceConfig.User == host.config.services.bookorbit.user;
assert metaService.serviceConfig.Group == host.config.services.bookorbit.group;
assert metaService.serviceConfig.CacheDirectory == "bookorbit-metadata";
assert metaService.serviceConfig.CacheDirectoryMode == "0750";
assert metaService.environment.OPENSTAX_CATALOGUE == "/var/cache/bookorbit-metadata/openstax.json";
assert openstaxService.serviceConfig.User == metaService.serviceConfig.User;
assert openstaxService.serviceConfig.Group == metaService.serviceConfig.Group;
assert openstaxService.serviceConfig.CacheDirectory == "bookorbit-metadata";
assert openstaxService.serviceConfig.CacheDirectoryMode == "0750";
assert
  openstaxService.environment.OPENSTAX_CATALOGUE == "/var/cache/bookorbit-metadata/openstax.json";
assert openstaxService.serviceConfig.TimeoutStartSec == "5min";
assert lib.hasInfix "--refresh-openstax --force" openstaxService.serviceConfig.ExecStart;
assert openstaxTimer.timerConfig.OnActiveSec == "10s";
assert openstaxTimer.timerConfig.OnCalendar == "05:55";
assert openstaxTimer.timerConfig.Persistent;
assert !(builtins.elem "bookorbit-openstax.service" (boService.wants or [ ]));
assert !(builtins.elem "bookorbit-openstax.service" (boService.requires or [ ]));
assert !(builtins.elem "bookorbit-openstax.service" (boService.after or [ ]));
assert builtins.any (
  w: lib.hasInfix "services.bookorbit.soulseek.enable is deprecated" w
) host.config.warnings;
assert nativeOnly.config.warnings == [ ];
assert nativeOnly.config.systemd.services.bookorbit.preStart == "";
assert !(nativeOnly.config.systemd.services ? bookorbit-openstax);
assert !(hasFailedAssertion "services.bookorbit.connections.apiKeyFile" host.config);
assert !(hasFailedAssertion "BookOrbit needs pathMappings" host.config);
assert !(hasFailedAssertion "BookOrbit client names must be unique" host.config);
assert !(hasFailedAssertion "distinct and non-nested" host.config);
assert !(hasFailedAssertion "distinct and non-nested" nativeOnly.config);
assert !(nativeOnly.config.systemd.services ? bookorbit-connections);
assert !(hasFailedAssertion "services.bookorbit.connections.apiKeyFile" nativeOnly.config);
assert !(hasFailedAssertion "BookOrbit needs pathMappings" nativeOnly.config);
assert
  host.config.systemd.services.bookorbit-connections.serviceConfig.LoadCredential == [
    "api-key:/run/keys/bookorbit"
    "client-0:/run/keys/sab"
  ];
assert builtins.all (path: !(directoryType.check path)) [
  "/./"
  "relative"
  "/srv/../books"
  "/srv/books\n"
];
assert pathsRejected {
  books = "/srv/books/";
  dock = "/srv//./books";
};
assert pathsRejected {
  books = "/srv/books";
  dock = "/srv/books/review";
};
assert pathsRejected {
  books = "/srv/books/ebooks";
  audiobooks = "/srv/books";
};
assert
  !(pathsRejected {
    books = "/srv/books";
    dock = "/srv/books2";
  });
pkgs.runCommand "bookorbit-units"
  {
    nativeBuildInputs = [ pkgs.jq ];
    preStartText = preStart;
    connectionsExecText = connectionsExec;
  }
  ''
    mkdir -p "$out"
    ${linkCommands}

    reconcile_json=$(grep -oE '/nix/store/[a-z0-9]+-bookorbit-reconcile\.json' <<<"$preStartText" | head -1)
    test -n "$reconcile_json"
    jq -e '
      .indexers.mode == "managed"
      and (.indexers.items[] | select(.adapter_type == "librivox") | .adopt_from == "Old audio")
      and ([.indexers.items[].adapter_type] | index("reading-list") != null)
      and ([.indexers.items[].adapter_type] | index("unregistered-extra") == null)
      and (.indexers.items[] | select(.adapter_type == "reading-list") | .settings == {searchOnly: true})
      and (.indexers.items[] | select(.adapter_type == "libgen") | .settings == {ebookFormats: "epub,pdf,azw3"})
      and .automation.mode == "seed"
      and .automation.settings.book_request_auto_grab_enabled == true
      and .destinations.mode == "managed"
      and .metadataProviders.mode == "seed"
      and .fieldRules.mode == "managed"
      and .fieldRules.rules.narrators == {
        enabled: true,
        mergeStrategy: "fillMissing",
        providers: ["audiosilo-recordings", "audible"]
      }
    ' "$reconcile_json"

    clients_json=$(grep -oE '/nix/store/[a-z0-9]+-bookorbit-clients\.json' <<<"$connectionsExecText" | head -1)
    test -n "$clients_json"
    jq -e '
      .mode == "unmanaged" and [.clients[].name] == ["news"]
      and .clients[0].mode == "seed" and .clients[0].credential == "client-0"
    ' "$clients_json"
  ''
