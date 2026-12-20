{
  pkgs,
  nixpkgs,
  self,
  system,
  bookorbit,
  plugins,
  python,
  soulseek,
  metadata,
  tools,
}:
{
  integration = import ./integration.nix {
    inherit
      pkgs
      bookorbit
      plugins
      python
      soulseek
      metadata
      ;
  };
  module = import ./module.nix {
    inherit
      pkgs
      nixpkgs
      self
      system
      plugins
      ;
  };
  lifecycle = import ./lifecycle.nix {
    inherit
      pkgs
      nixpkgs
      self
      system
      ;
  };
  tools = import ./tools.nix {
    inherit pkgs tools;
  };
}
