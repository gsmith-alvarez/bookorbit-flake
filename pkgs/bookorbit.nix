{
  pkgs,
  nodejs,
  app ? null,
}:
let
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
  fallback = if app != null then app.fallback or null else null;
  useFallback =
    fallback != null && pkgs.lib.versionOlder pkgs.bookorbit.version fallback.untilVersion;
in
if useFallback then
  let
    src = pkgs.fetchFromGitHub {
      owner = "bookorbit";
      repo = "bookorbit";
      tag = "v${app.version}";
      inherit (app) hash;
    };
    recipe = pkgs.callPackage (
      builtins.fetchurl {
        url = "https://raw.githubusercontent.com/NixOS/nixpkgs/${fallback.rev}/pkgs/by-name/bo/bookorbit/package.nix";
        sha256 = fallback.hash;
      }
    );
  in
  (recipe {
    inherit nodejs;
    fetchPnpmDeps = args: pkgs.fetchPnpmDeps (args // { hash = app.pnpmHash; });
  }).overrideAttrs
    {
      inherit src patches postPatch;
      inherit (app) version;
    }
else
  pkgs.bookorbit.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ patches;
    postPatch = (old.postPatch or "") + postPatch;
  })
