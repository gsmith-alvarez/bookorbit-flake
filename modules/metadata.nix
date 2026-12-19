{ metadata }:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  server = config.services.bookorbit;
  cfg = server.metadataProviders;
  sources =
    lib.optional cfg.audioSilo.enable "audiosilo-recordings"
    ++ lib.optional cfg.crossref.enable "crossref-books"
    ++ lib.optional cfg.openStax.enable "openstax";
  command = lib.concatStringsSep " " (
    [
      (lib.getExe metadata)
      "--port"
      (toString cfg.port)
    ]
    ++ lib.optional cfg.crossref.openAlex "--openalex"
    ++ sources
  );
in
{
  options.services.bookorbit.metadataProviders = {
    audioSilo.enable = lib.mkEnableOption "recording-specific AudioSilo audiobook metadata";
    crossref = {
      enable = lib.mkEnableOption "Crossref book metadata by ISBN, DOI or title";
      openAlex = lib.mkEnableOption "OpenAlex subjects for Crossref DOIs";
    };
    openStax.enable = lib.mkEnableOption "OpenStax textbook metadata from a locally searched catalogue";
    port = lib.mkOption {
      type = lib.types.port;
      default = 6063;
      description = "Loopback HTTP port shared by the enabled metadata providers.";
    };
  };

  config = lib.mkIf server.enable {
    assertions = [
      {
        assertion = !cfg.crossref.openAlex || cfg.crossref.enable;
        message = "OpenAlex topic enrichment requires metadataProviders.crossref.enable.";
      }
      {
        assertion =
          sources == [ ]
          || !builtins.elem cfg.port (
            [ server.environment.PORT ]
            ++ lib.optional server.soulseek.enable server.soulseek.port
            ++ lib.optional (server.soulseek.enable || server.plugins.soulseek.enable) server.soulseek.slskdPort
            ++ lib.optional server.readAloud.enable server.readAloud.port
          );
        message = "BookOrbit metadata providers need their own loopback port.";
      }
      {
        assertion =
          sources == [ ]
          || !server.registerSources
          || (server.createDatabaseLocally && server.user == "bookorbit");
        message = "Automatic metadata registration requires local PostgreSQL and the bookorbit user.";
      }
    ];
    systemd.services = lib.mkIf (sources != [ ]) {
      bookorbit-metadata = {
        description = "BookOrbit metadata providers";
        wantedBy = [ "multi-user.target" ];
        environment.SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
        serviceConfig = {
          ExecStart = command;
          DynamicUser = true;
          NoNewPrivileges = true;
          ProtectHome = true;
          PrivateDevices = true;
          PrivateTmp = true;
          ProtectSystem = "strict";
          CapabilityBoundingSet = "";
          RestrictAddressFamilies = [
            "AF_INET"
            "AF_INET6"
            "AF_UNIX"
          ];
          Restart = "on-failure";
          RestartSec = "10s";
        };
      };
      bookorbit = {
        wants = [ "bookorbit-metadata.service" ];
        after = [ "bookorbit-metadata.service" ];
        preStart = lib.mkIf server.registerSources (
          lib.mkAfter ''
            providers=$(${command} --manifest)
            ${lib.getExe' config.services.postgresql.package "psql"} -X -w -1 -d bookorbit \
              --set=ON_ERROR_STOP=1 --set=providers="$providers" --file=${../scripts/metadata.sql}
          ''
        );
      };
    };
  };
}
