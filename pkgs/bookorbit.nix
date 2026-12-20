{
  pkgs,
  nodejs,
  app,
}:
let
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
in
(recipe {
  inherit nodejs;
  fetchPnpmDeps = args: pkgs.fetchPnpmDeps (args // { hash = app.pnpmHash; });
}).overrideAttrs
  {
    inherit src;
    inherit (app) version;
    patches = [
      ./patches/soulseek-transfer.patch
      ./patches/soulseek-ranking.patch
      ./patches/metadata-editions.patch
      ./patches/catalogue-server.patch
      ./patches/catalogue-client.patch
    ];
    postPatch = ''
      cp ${./patches/soulseek-transfer.ts} server/src/modules/book-request/fulfillment/soulseek-transfer.ts
    '';
  }
