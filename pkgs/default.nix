{
  pkgs,
  pins ? builtins.fromJSON (builtins.readFile ./pins.json),
}:
let
  nodejs = pkgs.nodejs_24;
  app = pins.bookorbit;
  src = pkgs.fetchFromGitHub {
    owner = "bookorbit";
    repo = "bookorbit";
    tag = "v${app.version}";
    inherit (app) hash;
  };
  # The pnpm 12 build order is needed even if BookOrbit advances before nixpkgs.
  fallback = app.fallback or null;
  recipe =
    if fallback != null && pkgs.lib.versionOlder pkgs.bookorbit.version fallback.untilVersion then
      pkgs.callPackage (
        builtins.fetchurl {
          url = "https://raw.githubusercontent.com/NixOS/nixpkgs/${fallback.rev}/pkgs/by-name/bo/bookorbit/package.nix";
          sha256 = fallback.hash;
        }
      )
    else
      pkgs.bookorbit.override;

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
      fetchPnpmDeps = args: pkgs.fetchPnpmDeps (args // { hash = app.pnpmHash; });
    }).overrideAttrs
      {
        inherit src;
        inherit (app) version;
      };

  plugins = builtins.mapAttrs indexer pins.plugins // {
    project-gutenberg = pkgs.runCommand "bookorbit-project-gutenberg" { } ''
      install -Dm444 ${../plugins/project-gutenberg/index.mjs} "$out/index.mjs"
    '';
  };
}
