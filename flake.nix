{
  description = "BookOrbit for NixOS with opt-in indexers, local catalogue and library tools";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      inherit (import ./pkgs { inherit pkgs; }) bookorbit plugins;
      tools = import ./scripts { inherit pkgs; };
    in
    {
      nixosModules.default = import ./modules;
      packages.${system} = {
        inherit bookorbit;
        default = bookorbit;
        bookorbit-library = tools.library;
        bookorbit-downloads = tools.downloads;
      }
      // plugins;
      checks.${system} = {
        integration = import ./tests { inherit pkgs bookorbit plugins; };
        module =
          let
            host = nixpkgs.lib.nixosSystem {
              modules = [
                self.nixosModules.default
                {
                  nixpkgs.hostPlatform = system;
                  system.stateVersion = "26.05";
                  services.bookorbit = {
                    enable = true;
                    libraryRoot = "/srv/books";
                    environmentFile = "/run/bookorbit.env";
                    plugins = builtins.mapAttrs (_: _: { enable = true; }) plugins;
                    automation.enable = true;
                    readAloud.enable = true;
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
              "bookorbit-gutenberg.service"
              "bookorbit-gutenberg.timer"
              "bookorbit-read-aloud-worker.service"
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
