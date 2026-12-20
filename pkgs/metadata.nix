{ pkgs, python }:
let
  src = pkgs.lib.fileset.toSource {
    root = ../metadata;
    fileset = pkgs.lib.fileset.fileFilter (file: file.hasExt "py") ../metadata;
  };
in
pkgs.writeShellScriptBin "bookorbit-metadata" ''
  exec ${python}/bin/python3 ${src}/server.py "$@"
''
