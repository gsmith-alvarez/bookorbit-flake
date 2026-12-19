{ companion }:
{ config, lib, ... }:
let
  server = config.services.bookorbit;
  cfg = server.soulseek;
  inherit (lib) mkOption types;
  absolute = types.addCheck (types.strMatching "/.+") (
    s: !builtins.hasContext s && !lib.hasPrefix "/nix/store/" s
  );
in
{
  options.services.bookorbit.soulseek = {
    enable = lib.mkEnableOption "a private browser companion for manual Soulseek request uploads";
    port = mkOption {
      type = types.port;
      default = 6062;
      description = "Loopback companion HTTP port; use a private TLS reverse proxy.";
    };
    slskdPort = mkOption {
      type = types.port;
      default = 5030;
      description = "Loopback slskd API port.";
    };
    apiKeyFile = mkOption {
      type = absolute;
      description = "Runtime file containing only a read/write slskd key.";
    };
    downloads = mkOption {
      type = absolute;
      description = "slskd completed downloads root; only its bookorbit child is mounted for the companion.";
    };
  };
  config = lib.mkIf (server.enable && cfg.enable) {
    assertions = [
      {
        assertion =
          lib.length (
            lib.unique [
              cfg.port
              cfg.slskdPort
              server.environment.PORT
            ]
          ) == 3;
        message = "BookOrbit, Soulseek companion and slskd require distinct loopback ports.";
      }
    ];
    systemd.services.bookorbit-soulseek = {
      description = "BookOrbit Soulseek request companion";
      after = [ "bookorbit.service" ];
      wantedBy = [ "multi-user.target" ];
      environment = {
        PORT = toString cfg.port;
        BOOKORBIT_PORT = toString server.environment.PORT;
        SLSKD_PORT = toString cfg.slskdPort;
        BATCH_ROOT = "/run/bookorbit-soulseek/batches";
      };
      serviceConfig = {
        ExecStart = lib.getExe' companion "bookorbit-soulseek";
        LoadCredential = "slskd:${cfg.apiKeyFile}";
        DynamicUser = true;
        StateDirectory = "bookorbit-soulseek";
        StateDirectoryMode = "0700";
        RuntimeDirectory = "bookorbit-soulseek";
        BindReadOnlyPaths = [ "${cfg.downloads}/bookorbit:/run/bookorbit-soulseek/batches" ];
        InaccessiblePaths = [ cfg.downloads ];
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        NoNewPrivileges = true;
        ProtectKernelTunables = true;
        ProtectControlGroups = true;
        CapabilityBoundingSet = "";
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_INET"
        ];
        IPAddressDeny = "any";
        IPAddressAllow = "localhost";
        UMask = "0077";
        Restart = "on-failure";
        RestartSec = "10s";
      };
    };
  };
}
