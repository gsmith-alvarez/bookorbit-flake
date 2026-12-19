{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.bookorbit;
  worker = cfg.readAloud;
  root = "${cfg.environment.APP_DATA_PATH}/read-aloud";
  # Keep the original worker scope for the libraryRoot shorthand only.
  roots =
    if
      cfg.libraryRoot != null
      && cfg.paths.books == "${cfg.libraryRoot}/books"
      && cfg.paths.audiobooks == "${cfg.libraryRoot}/audiobooks"
    then
      [ cfg.libraryRoot ]
    else
      builtins.filter (path: path != null) [
        cfg.paths.books
        cfg.paths.audiobooks
      ];
in
{
  options.services.bookorbit.readAloud = {
    enable = lib.mkEnableOption "the local BookOrbit read-aloud alignment worker";
    port = lib.mkOption {
      type = lib.types.port;
      default = 8787;
      description = "Loopback port for the read-aloud worker.";
    };
  };
  config = lib.mkIf (cfg.enable && worker.enable) {
    assertions = [
      {
        assertion = roots != [ ] && cfg.environmentFile != null;
        message = "BookOrbit read-aloud requires at least one library path and an environmentFile containing READ_ALOUD_WORKER_TOKEN.";
      }
      {
        # The worker splits on commas and trims the resulting paths.
        assertion = builtins.all (
          path: !(lib.hasInfix "," path) && builtins.match ".*[[:space:]]" path == null
        ) roots;
        message = "BookOrbit read-aloud library paths cannot contain commas or end in whitespace.";
      }
    ];
    services.bookorbit.environment.READ_ALOUD_WORKER_URL = "http://127.0.0.1:${toString worker.port}";
    systemd.services.bookorbit-read-aloud-worker = {
      description = "BookOrbit Read-Aloud Alignment Worker";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      path = [ pkgs.ffmpeg ];
      preStart = ''
        mkdir -p "$READ_ALOUD_WORK_ROOT" "$READ_ALOUD_TMP_DIR" "$XDG_DATA_HOME" "$XDG_CACHE_HOME"
      '';
      environment = {
        READ_ALOUD_WORKER_HOST = "127.0.0.1";
        PORT = toString worker.port;
        READ_ALOUD_LIBRARY_ROOTS = lib.concatStringsSep "," roots;
        READ_ALOUD_WORK_ROOT = "${root}/jobs";
        READ_ALOUD_TMP_DIR = "${root}/tmp";
        READ_ALOUD_CTC_DEVICE = "auto";
        HOME = root;
        XDG_DATA_HOME = "${root}/xdg-data";
        XDG_CACHE_HOME = "${root}/xdg-cache";
      };
      serviceConfig = {
        User = cfg.user;
        Group = cfg.group;
        StateDirectory = lib.mkIf (cfg.environment.APP_DATA_PATH == "/var/lib/bookorbit") "bookorbit";
        UMask = "0002";
        EnvironmentFile = cfg.environmentFile;
        ExecStart = "${cfg.package}/bin/bookorbit-read-aloud-worker";
        Restart = "on-failure";
        RestartSec = "5s";
        CapabilityBoundingSet = "";
        LockPersonality = true;
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectHome = true;
        ProtectSystem = "full";
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
          "AF_NETLINK"
        ];
      };
    };
  };
}
