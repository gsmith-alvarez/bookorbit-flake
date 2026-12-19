{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.bookorbit;
  cache = "bookorbit-gutenberg";
in
{
  config = lib.mkIf (cfg.enable && cfg.plugins.project-gutenberg.enable) {
    services.bookorbit.environment.GUTENBERG_INDEX = "/var/cache/${cache}/catalogue.sqlite";
    # A mirror outage must not block server startup or replace a good catalogue.
    systemd.services.bookorbit-gutenberg = {
      description = "Refresh the local Project Gutenberg EPUB catalogue";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        User = cfg.user;
        Group = cfg.group;
        CacheDirectory = cache;
        CacheDirectoryMode = "0700";
        ExecStart = "${pkgs.python3}/bin/python3 ${../plugins/project-gutenberg/refresh.py}";
        TimeoutStartSec = "15min";
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectHome = true;
        ProtectSystem = "strict";
      };
    };
    systemd.timers.bookorbit-gutenberg = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnActiveSec = "5s";
        OnCalendar = "05:45";
        Persistent = true;
      };
    };
  };
}
