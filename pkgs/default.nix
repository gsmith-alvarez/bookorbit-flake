{
  pkgs,
  pins ? builtins.fromJSON (builtins.readFile ./pins.json),
}:
let
  nodejs = pkgs.nodejs_24;
  bookorbit = import ./bookorbit.nix {
    inherit pkgs nodejs;
    app = pins.bookorbit or null;
  };
  plugins = import ./indexers.nix {
    inherit pkgs nodejs;
    pins = pins.plugins;
  };
  python = pkgs.python3.withPackages (ps: [
    ps.flask
    ps.waitress
  ]);
  soulseek = import ./soulseek.nix { inherit pkgs python; };
  metadata = import ./metadata.nix { inherit pkgs python; };
  tools = import ./tools.nix { inherit pkgs; };
  outputs = {
    inherit bookorbit;
    bookorbit-library = tools.library;
    bookorbit-downloads = tools.downloads;
    bookorbit-soulseek-worker = soulseek.worker;
    bookorbit-soulseek = soulseek.companion;
    bookorbit-metadata = metadata;
  }
  // plugins;
in
{
  inherit
    bookorbit
    plugins
    python
    soulseek
    metadata
    tools
    outputs
    ;
}
