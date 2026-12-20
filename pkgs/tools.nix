{
  pkgs,
  libraryArgs ? [ ],
}:
{
  library = pkgs.writeShellScriptBin "bookorbit-library" ''
    exec ${pkgs.python3}/bin/python3 ${../scripts/library.py} ${pkgs.lib.escapeShellArgs libraryArgs} "$@"
  '';
  downloads = pkgs.writeShellScriptBin "bookorbit-downloads" ''
    exec ${pkgs.python3}/bin/python3 ${../scripts/downloads.py} "$@"
  '';
}
