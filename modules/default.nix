{
  bookorbit,
  plugins,
  companion,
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
  tools = import ../scripts {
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
  data = cfg.environment.APP_DATA_PATH;
  indexerDir = "${data}/plugins/indexers";
  enabled = lib.filterAttrs (name: _: cfg.plugins.${name}.enable) plugins;
  selected = enabled // cfg.extraIndexers;
  sources = builtins.attrNames enabled;
  register = cfg.registerSources && sources != [ ];
  localDatabase = cfg.createDatabaseLocally && cfg.user == "bookorbit";
  policy = cfg.automation;
  settings =
    if policy.enable then
      (if policy.settingsFile != null then lib.importJSON policy.settingsFile else { }) // policy.settings
    else
      { };
  destination = path: lib.escapeShellArg (if policy.enable && path != null then path else "");
  absolute = types.addCheck types.str (s: lib.hasPrefix "/" s && s != "/" && !lib.hasInfix "\n" s);
  directory =
    description: default:
    mkOption {
      type = types.nullOr absolute;
      inherit description default;
      apply = value: if value == null then null else lib.removeSuffix "/" value;
    };
  underRoot = name: if cfg.libraryRoot == null then null else "${cfg.libraryRoot}/${name}";
in
{
  imports = [
    ./gutenberg.nix
    ./read-aloud.nix
    ./connections.nix
    ./integrations.nix
    ./bootstrap.nix
    (import ./soulseek.nix { inherit companion; })
    (import ./metadata.nix { inherit metadata; })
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
    plugins = lib.mapAttrs (name: _: {
      enable = lib.mkEnableOption "the ${name} request indexer";
    }) plugins;
    extraIndexers = mkOption {
      type = types.attrsOf types.package;
      default = { };
      description = "Additional trusted indexer packages by slug, each containing index.mjs. Register them in Requests.";
    };
    registerSources = mkOption {
      type = types.bool;
      default = localDatabase;
      defaultText = lib.literalExpression ''cfg.createDatabaseLocally && cfg.user == "bookorbit"'';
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
    automation = {
      enable = lib.mkEnableOption "applying request policy and library destinations at startup";
      librivoxTier = lib.mkEnableOption "adding a final English 64 kbps MP3 tier to the managed audiobook profile";
      settings = mkOption {
        type = types.attrsOf (pkgs.formats.json { }).type;
        default = { };
        description = "Non-secret book_request_* settings. Keys here override settingsFile.";
      };
      settingsFile = mkOption {
        type = types.nullOr types.path;
        default = null;
        description = "JSON object of BookOrbit request settings, without credentials.";
      };
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = !(register || policy.enable) || localDatabase;
        message = "BookOrbit source registration and automation require the native local PostgreSQL database and bookorbit user.";
      }
      {
        assertion = lib.all (
          name: builtins.match "[a-z0-9][a-z0-9-]*" name != null && !(plugins ? ${name})
        ) (builtins.attrNames cfg.extraIndexers);
        message = "Extra BookOrbit indexers need unique lowercase slugs, distinct from bundled indexers.";
      }
      {
        assertion = lib.all (
          k:
          lib.hasPrefix "book_request_" k
          && !(
            lib.hasPrefix "book_request_default_library_" k || lib.hasPrefix "book_request_default_folder_" k
          )
        ) (builtins.attrNames settings);
        message = "Use only non-destination book_request_* keys in automation; configure destinations with paths.";
      }
      {
        assertion =
          let
            paths = lib.filter (p: p != null) (builtins.attrValues cfg.paths);
          in
          lib.length paths == lib.length (lib.unique paths);
        message = "BookOrbit's books, audiobooks and dock directories must be distinct.";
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
      bookorbit-migrate = mkIf (selected != { }) {
        serviceConfig.StateDirectory = mkIf (data == "/var/lib/bookorbit") "bookorbit";
        preStart = ''
          mkdir -p ${lib.escapeShellArgs (map (name: "${indexerDir}/${name}") (builtins.attrNames selected))}
        '';
      };
      bookorbit = {
        path = [
          pkgs.ffmpeg
          pkgs.poppler-utils
        ];
        # Mount only code: the loader requires real directories and writes update metadata.
        serviceConfig.BindReadOnlyPaths = lib.mapAttrsToList (
          name: plugin: "${plugin}/index.mjs:${indexerDir}/${name}/index.mjs"
        ) selected;
        preStart = mkIf (register || policy.enable) ''
          ${lib.getExe' config.services.postgresql.package "psql"} -X -w -1 -d bookorbit \
            --set=ON_ERROR_STOP=1 --set=books=${destination cfg.paths.books} \
            --set=audiobooks=${destination cfg.paths.audiobooks} \
            --set=librivoxTier=${lib.boolToString policy.librivoxTier} \
            --set=sources=${lib.escapeShellArg (builtins.toJSON (if register then sources else [ ]))} \
            --set=settings=${lib.escapeShellArg (builtins.toJSON settings)} \
            --file=${../scripts/automation.sql}
        '';
      };
    };
  };
}
