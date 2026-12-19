{
  pkgs,
  pins ? builtins.fromJSON (builtins.readFile ./pins.json),
}:
let
  nodejs = pkgs.nodejs_24;
  app = pins.bookorbit;
  # Nixpkgs PR #600080 adds pnpm 12 and the 3.13 build order.
  recipe =
    if pkgs.bookorbit.version == app.version then
      pkgs.bookorbit.override
    else
      pkgs.callPackage (
        builtins.fetchurl {
          url = "https://raw.githubusercontent.com/NixOS/nixpkgs/1088aff1903802173a67f563223231948604cb89/pkgs/by-name/bo/bookorbit/package.nix";
          sha256 = "sha256-1n2wXWsidteZoyYffZPhK3Uaqn4kByn5HYLMSY8eSUg=";
        }
      );

  indexer =
    name: pin:
    let
      src = pkgs.fetchFromGitHub {
        inherit (pin)
          owner
          repo
          rev
          hash
          ;
      };
    in
    pkgs.runCommand "bookorbit-${name}-${pin.version}" { nativeBuildInputs = [ nodejs ]; } ''
      cd ${src}/${pkgs.lib.escapeShellArg pin.directory}
      node ${pkgs.lib.escapeShellArg pin.fixture}
      install -Dm444 index.mjs "$out/index.mjs"
    '';
in
{
  bookorbit =
    (recipe {
      inherit nodejs;
      fetchFromGitHub = args: pkgs.fetchFromGitHub (args // { inherit (app) hash; });
      fetchPnpmDeps = args: pkgs.fetchPnpmDeps (args // { hash = app.pnpmHash; });
    }).overrideAttrs
      { inherit (app) version; };

  plugins = builtins.mapAttrs indexer pins.plugins // {
    project-gutenberg = pkgs.runCommand "bookorbit-project-gutenberg" { } ''
      install -Dm444 ${../plugins/project-gutenberg/index.mjs} "$out/index.mjs"
    '';
  };
}
