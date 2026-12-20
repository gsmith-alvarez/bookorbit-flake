{ worker, companion }:
{ config, lib, ... }:
let
  server = config.services.bookorbit;
  cfg = server.soulseek;
  inherit (lib) mkOption types;
  absolute = types.addCheck (types.strMatching "/.+") (
    s: !builtins.hasContext s && !lib.hasPrefix "/nix/store/" s
  );
  native = server.plugins.soulseek.enable;
  socket = "/run/bookorbit-soulseek-worker.sock";
  sandbox = name: pkg: {
    ExecStart = lib.getExe pkg;
    LoadCredential = "slskd:${cfg.apiKeyFile}";
    DynamicUser = true;
    StateDirectory = name;
    StateDirectoryMode = "0700";
    RuntimeDirectory = name;
    BindReadOnlyPaths = [ "${cfg.downloads}/bookorbit:/run/${name}/batches" ];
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
      description = "slskd completed downloads root; only its bookorbit child is mounted in the private services.";
    };
  };
  config = lib.mkIf (server.enable && (cfg.enable || native)) {
    warnings = lib.optionals cfg.enable [
      "services.bookorbit.soulseek.enable is deprecated; use native BookOrbit Requests with services.bookorbit.plugins.soulseek.enable = true instead."
    ];
    assertions = [
      {
        assertion =
          cfg.slskdPort != server.environment.PORT
          && (
            !cfg.enable
            || !builtins.elem cfg.port [
              cfg.slskdPort
              server.environment.PORT
            ]
          );
        message = "BookOrbit, Soulseek companion and slskd require distinct loopback ports.";
      }
    ];
    systemd = {
      sockets.bookorbit-soulseek-worker = lib.mkIf native {
        description = "Private BookOrbit Soulseek transfer socket";
        wantedBy = [ "sockets.target" ];
        socketConfig = {
          ListenStream = socket;
          SocketUser = server.user;
          SocketMode = "0600";
          RemoveOnStop = true;
        };
      };
      services = {
        bookorbit = lib.mkIf native {
          environment.BOOKORBIT_SOULSEEK_SOCKET = socket;
          wants = [ "bookorbit-soulseek-worker.socket" ];
          after = [ "bookorbit-soulseek-worker.socket" ];
        };
        bookorbit-soulseek-worker = lib.mkIf native {
          description = "Private BookOrbit Soulseek search and transfer worker";
          requires = [ "bookorbit-soulseek-worker.socket" ];
          after = [ "bookorbit-soulseek-worker.socket" ];
          environment = {
            SLSKD_PORT = toString cfg.slskdPort;
            BATCH_ROOT = "/run/bookorbit-soulseek-worker/batches";
          };
          serviceConfig = sandbox "bookorbit-soulseek-worker" worker;
        };
        bookorbit-soulseek = lib.mkIf cfg.enable {
          description = "BookOrbit Soulseek request companion";
          after = [ "bookorbit.service" ];
          wantedBy = [ "multi-user.target" ];
          environment = {
            PORT = toString cfg.port;
            BOOKORBIT_PORT = toString server.environment.PORT;
            SLSKD_PORT = toString cfg.slskdPort;
            BATCH_ROOT = "/run/bookorbit-soulseek/batches";
          };
          serviceConfig = sandbox "bookorbit-soulseek" companion;
        };
      };
    };
  };
}
