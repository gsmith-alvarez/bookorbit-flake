{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.bookorbit;
  inherit (lib) mkIf mkOption types;
  packages = import ../pkgs { inherit pkgs; };
  tools = import ../scripts {
    inherit pkgs;
    libraryArgs = [
      "--port"
      (toString cfg.environment.PORT)
    ]
    ++ lib.optionals (cfg.libraryRoot != null) [
      "--root"
      cfg.libraryRoot
    ]
    ++ lib.optionals (cfg.subjectsFile != null) [
      "--subjects"
      cfg.subjectsFile
    ];
  };
  data = cfg.environment.APP_DATA_PATH;
  indexerDir = "${data}/plugins/indexers";
  selected = lib.filterAttrs (name: _: cfg.plugins.${name}.enable) packages.plugins;
  sources = builtins.attrNames selected;
  register = cfg.registerSources && sources != [ ];
  policy = cfg.automation;
  settings =
    if policy.enable && policy.settingsFile != null then lib.importJSON policy.settingsFile else { };
  library = if policy.enable && cfg.libraryRoot != null then cfg.libraryRoot else "";
in
{
  imports = [
    ./gutenberg.nix
    ./read-aloud.nix
  ];

  options.services.bookorbit = {
    plugins = lib.mapAttrs (name: _: {
      enable = lib.mkEnableOption "the ${name} request indexer";
    }) packages.plugins;
    registerSources = mkOption {
      type = types.bool;
      default = true;
      description = "Seed enabled indexers in the native local PostgreSQL database, preserving existing sources.";
    };
    libraryRoot = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "/srv/library";
      description = "Parent of books and audiobooks, used by the CLI, request destinations and read-aloud worker.";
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
        assertion = !(register || policy.enable) || (cfg.createDatabaseLocally && cfg.user == "bookorbit");
        message = "BookOrbit source registration and automation require the native local PostgreSQL database and bookorbit user.";
      }
      {
        assertion = cfg.libraryRoot == null || lib.hasPrefix "/" cfg.libraryRoot;
        message = "services.bookorbit.libraryRoot must be absolute.";
      }
    ];
    services.bookorbit.package = lib.mkDefault packages.bookorbit;
    environment.systemPackages = [ tools.library ];
    systemd.services = {
      postgresql-setup.serviceConfig.ExecStartPost = mkIf cfg.createDatabaseLocally [
        ''${lib.getExe' config.services.postgresql.package "psql"} -v ON_ERROR_STOP=1 -d bookorbit -c "CREATE EXTENSION IF NOT EXISTS unaccent"''
      ];
      bookorbit-migrate = mkIf (sources != [ ]) {
        serviceConfig.StateDirectory = mkIf (data == "/var/lib/bookorbit") "bookorbit";
        preStart = ''
          mkdir -p ${lib.escapeShellArgs (map (name: "${indexerDir}/${name}") sources)}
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
            --set=ON_ERROR_STOP=1 --set=library=${lib.escapeShellArg library} \
            --set=sources=${lib.escapeShellArg (builtins.toJSON (if register then sources else [ ]))} \
            --set=settings=${lib.escapeShellArg (builtins.toJSON settings)} \
            --file=${../scripts/automation.sql}
        '';
      };
    };
  };
}
