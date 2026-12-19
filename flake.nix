{
  description = "BookOrbit for NixOS with opt-in indexers, local catalogue and library tools";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      inherit (import ./pkgs { inherit pkgs; }) bookorbit plugins;
      python = pkgs.python3.withPackages (ps: [
        ps.flask
        ps.waitress
      ]);
      companion = pkgs.runCommand "bookorbit-soulseek" { } ''
        mkdir -p "$out/bin"
        ln -s ${pkgs.writeShellScript "bookorbit-soulseek" ''
          exec ${python}/bin/python3 ${./soulseek}/app.py
        ''} "$out/bin/bookorbit-soulseek"
        ln -s ${pkgs.writeShellScript "bookorbit-soulseek-worker" ''
          exec ${python}/bin/python3 ${./soulseek}/worker.py
        ''} "$out/bin/bookorbit-soulseek-worker"
      '';
      metadata = pkgs.writeShellScriptBin "bookorbit-metadata" ''
        exec ${python}/bin/python3 ${./metadata}/server.py "$@"
      '';
      outputs = {
        inherit bookorbit;
        bookorbit-library = tools.library;
        bookorbit-downloads = tools.downloads;
        bookorbit-soulseek = companion;
        bookorbit-metadata = metadata;
      }
      // plugins;
      tools = import ./scripts { inherit pkgs; };
    in
    {
      nixosModules.default = import ./modules {
        inherit
          bookorbit
          plugins
          companion
          metadata
          ;
      };
      nixosModules.cache = {
        nix.settings = {
          extra-substituters = [
            "https://github.com/gsmith-alvarez/bookorbit-flake/releases/download/nix-cache"
          ];
          extra-trusted-public-keys = [ (nixpkgs.lib.trim (builtins.readFile ./cache-public-key)) ];
        };
      };
      packages.${system} = outputs // {
        default = bookorbit;
        cache = pkgs.linkFarm "bookorbit-cache" outputs;
      };
      checks.${system} = {
        integration = import ./tests {
          inherit
            pkgs
            bookorbit
            plugins
            python
            metadata
            ;
        };
        module =
          let
            host = nixpkgs.lib.nixosSystem {
              modules = [
                self.nixosModules.default
                self.nixosModules.cache
                {
                  nixpkgs.hostPlatform = system;
                  # SABnzbd uses unrar. This exception is local to the test host.
                  nixpkgs.config.allowUnfreePredicate = p: nixpkgs.lib.getName p == "unrar";
                  system.stateVersion = "26.05";
                  services = {
                    bookorbit = {
                      enable = true;
                      libraryRoot = "/srv/books";
                      generateSecrets = true;
                      plugins = builtins.mapAttrs (_: _: { enable = true; }) plugins;
                      automation.enable = true;
                      metadataProviders = {
                        audioSilo.enable = true;
                        crossref.enable = true;
                        crossref.openAlex = true;
                        openStax.enable = true;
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
                        apiKeyFile = "/run/keys/bookorbit";
                        clients.news = {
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
            units = host.config.system.build.units;
          in
          pkgs.linkFarm "bookorbit-units" (
            nixpkgs.lib.genAttrs [
              "bookorbit.service"
              "bookorbit-migrate.service"
              "bookorbit-metadata.service"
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
            ] (name: units.${name}.unit)
          );
        tools =
          pkgs.runCommand "bookorbit-tools-check"
            {
              nativeBuildInputs = [
                tools.library
                tools.downloads
                pkgs.jq
              ];
            }
            ''
              bookorbit-library --help >/dev/null
              mkdir profile
              echo '{"music":{"save_path":"/music"}}' > profile/categories.json
              bookorbit-downloads qbittorrent profile "$PWD/books"
              jq -e --arg path "$PWD/books" '.music.save_path == "/music" and .bookorbit.save_path == $path' profile/categories.json
              bookorbit-downloads shelfmark shelfmark https://books.example.org /srv/library
              jq -e '.DESTINATION == "/srv/library/book-dock" and .DESTINATION_AUDIOBOOK == "/srv/library/audiobooks"' shelfmark/plugins/downloads.json
              touch "$out"
            '';
      };
      formatter.${system} = pkgs.nixfmt;
    };
}
