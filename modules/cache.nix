{ lib, ... }:
{
  nix.settings = {
    extra-substituters = [
      "https://github.com/gsmith-alvarez/bookorbit-flake/releases/download/nix-cache"
    ];
    extra-trusted-public-keys = [ (lib.trim (builtins.readFile ../cache-public-key)) ];
  };
}
