{
  bookorbit,
  plugins,
  soulseek,
  metadata,
}:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.bookorbit;
  inherit (lib) mkIf mkOption types;
  tools = import ../pkgs/tools.nix {
    inherit pkgs;
    libraryArgs = [
      "--port"
      (toString cfg.environment.PORT)
    ]
    ++ lib.optionals (cfg.paths.books != null) [
      "--books"
      cfg.paths.books
    ]
    ++ lib.optionals (cfg.paths.audiobooks != null) [
      "--audiobooks"
      cfg.paths.audiobooks
    ]
    ++ lib.optionals (cfg.subjectsFile != null) [
      "--subjects"
      cfg.subjectsFile
    ];
  };
  localDatabase = cfg.createDatabaseLocally && cfg.user == "bookorbit";
  pathSegments =
    path: lib.filter (segment: segment != "" && segment != ".") (lib.splitString "/" path);
  normalizeDirectory = path: "/" + lib.concatStringsSep "/" (pathSegments path);
  absolute = types.addCheck (types.strMatching "/[^\n\r]+") (
    path:
    let
      segments = pathSegments path;
    in
    segments != [ ] && !(builtins.elem ".." segments)
  );
  overlaps =
    a: b: a != null && b != null && (a == b || lib.hasPrefix "${a}/" b || lib.hasPrefix "${b}/" a);
  directory =
    description: default:
    mkOption {
      type = types.nullOr absolute;
      inherit description default;
      apply = value: if value == null then null else normalizeDirectory value;
    };
  underRoot = name: if cfg.libraryRoot == null then null else "${cfg.libraryRoot}/${name}";
in
{
  imports = [
    ./bootstrap.nix
    (import ./indexers.nix { inherit plugins; })
    ./automation.nix
    ./connections.nix
    ./integrations.nix
    (import ./metadata.nix { inherit metadata; })
    ./read-aloud.nix
    (import ./soulseek.nix { inherit (soulseek) worker companion; })
  ];

  options.services.bookorbit = {
    environment = mkOption {
      type = types.submodule (
        { config, ... }: {
          options.APP_URL = mkOption {
            type = types.str;
            default = "http://127.0.0.1:${toString config.PORT}";
            defaultText = lib.literalExpression ''"http://127.0.0.1:''${toString config.PORT}"'';
            description = "URL for readers, including the reverse proxy origin if applicable.";
          };
        }
      );
    };
    registerSources = mkOption {
      type = types.bool;
      default = localDatabase;
      defaultText = lib.literalExpression ''config.services.bookorbit.createDatabaseLocally && config.services.bookorbit.user == "bookorbit"'';
      description = "Register enabled indexers and metadata providers in native local PostgreSQL, preserving disabled sources.";
    };
    libraryRoot = directory "Default parent for library folders and Book Dock; no folders are moved." null;
    paths = {
      books = directory "Watched e-book directory, or null to leave unmanaged." (underRoot "books");
      audiobooks = directory "Watched audiobook directory, or null to leave unmanaged." (
        underRoot "audiobooks"
      );
      dock = directory "Book Dock staging directory." (underRoot "book-dock");
    };
    subjectsFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = "JSON object mapping shelf names to subjects for the library CLI.";
    };
    downloadsPackage = mkOption {
      type = types.package;
      readOnly = true;
      default = tools.downloads;
      description = "Helper for configuring qBittorrent and Shelfmark from their own service startup hooks.";
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion =
          let
            inherit (cfg.paths) books audiobooks dock;
          in
          !(overlaps books audiobooks || overlaps books dock || overlaps audiobooks dock);
        message = "BookOrbit's books, audiobooks and dock directories must be distinct and non-nested.";
      }
    ];
    services.bookorbit = {
      package = lib.mkDefault bookorbit;
      environment = {
        HOST = lib.mkDefault "127.0.0.1";
        LIBRARY_BROWSE_ROOT = mkIf (cfg.libraryRoot != null) (lib.mkDefault cfg.libraryRoot);
        BOOK_DOCK_PATH = mkIf (cfg.paths.dock != null) (lib.mkDefault cfg.paths.dock);
      };
    };
    environment.systemPackages = [ tools.library ];
    systemd.services = {
      postgresql-setup.serviceConfig.ExecStartPost = mkIf cfg.createDatabaseLocally [
        ''${lib.getExe' config.services.postgresql.package "psql"} -v ON_ERROR_STOP=1 -d bookorbit -c "CREATE EXTENSION IF NOT EXISTS unaccent"''
      ];
      bookorbit.path = [
        pkgs.ffmpeg
        pkgs.poppler-utils
      ];
    };
  };
}
