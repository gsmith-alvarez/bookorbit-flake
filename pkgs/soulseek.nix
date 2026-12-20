{ pkgs, python }:
let
  inherit (pkgs) lib;
  workerSrc = lib.fileset.toSource {
    root = ../soulseek;
    fileset = lib.fileset.unions [
      ../soulseek/api.py
      ../soulseek/slskd.py
      ../soulseek/worker.py
    ];
  };
  companionSrc = lib.fileset.toSource {
    root = ../soulseek;
    fileset = lib.fileset.unions [
      ../soulseek/api.py
      ../soulseek/slskd.py
      ../soulseek/bookorbit.py
      ../soulseek/app.py
      ../soulseek/static
    ];
  };
  worker = pkgs.writeShellScriptBin "bookorbit-soulseek-worker" ''
    exec ${python}/bin/python3 ${workerSrc}/worker.py "$@"
  '';
  companion = pkgs.writeShellScriptBin "bookorbit-soulseek" ''
    exec ${python}/bin/python3 ${companionSrc}/app.py "$@"
  '';
in
{
  inherit worker companion;
}
