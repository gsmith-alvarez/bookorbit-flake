{
  description = "BookOrbit for NixOS with opt-in indexers, local catalogue and library tools";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      packages = import ./pkgs { inherit pkgs; };
    in
    {
      nixosModules = {
        default = import ./modules {
          inherit (packages)
            bookorbit
            plugins
            soulseek
            metadata
            ;
        };
        cache = ./modules/cache.nix;
      };
      packages.${system} = packages.outputs // {
        default = packages.bookorbit;
        cache = pkgs.linkFarm "bookorbit-cache" packages.outputs;
      };
      checks.${system} = import ./tests {
        inherit
          pkgs
          nixpkgs
          self
          system
          ;
        inherit (packages)
          bookorbit
          plugins
          python
          soulseek
          metadata
          tools
          ;
      };
      formatter.${system} = pkgs.nixfmt;
    };
}
