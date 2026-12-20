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
  inherit (lib) mkOption types;
  modeType = types.enum [
    "managed"
    "seed"
    "unmanaged"
  ];
  fieldRuleType = types.submodule {
    options = {
      enabled = mkOption {
        type = types.bool;
        default = true;
        description = "Whether metadata fetching is enabled for this field.";
      };
      mergeStrategy = mkOption {
        type = types.nonEmptyStr;
        default = "fillMissing";
        description = "BookOrbit merge strategy for this field.";
      };
      providers = mkOption {
        type = types.listOf types.nonEmptyStr;
        description = "Ordered list of metadata provider keys.";
      };
    };
  };
  cache = "bookorbit-metadata";
  openStaxCatalogue = "/var/cache/${cache}/openstax.json";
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
  mergedFieldRules = (
    (if cfg.fieldRulesFile != null then lib.importJSON cfg.fieldRulesFile else { }) // cfg.fieldRules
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
    port = mkOption {
      type = types.port;
      default = 6063;
      description = "Loopback HTTP port shared by the enabled metadata providers.";
    };
    registrationMode = mkOption {
      type = modeType;
      default = if server.registerSources then "seed" else "unmanaged";
      defaultText = lib.literalExpression ''if config.services.bookorbit.registerSources then "seed" else "unmanaged"'';
      description = "Ownership mode for declared metadata provider registrations in local PostgreSQL.";
    };
    fieldRules = mkOption {
      type = types.attrsOf fieldRuleType;
      default = { };
      description = "Global metadata field priority rules merged over fieldRulesFile.";
    };
    fieldRulesFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = "JSON file containing global metadata field rules.";
    };
    fieldRulesMode = mkOption {
      type = modeType;
      default = if mergedFieldRules != { } then "managed" else "unmanaged";
      defaultText = lib.literalExpression ''if mergedFieldRules != { } then "managed" else "unmanaged"'';
      description = "Ownership mode for metadata_fetch_preferences field rules.";
    };
    manifestCommand = mkOption {
      type = types.nullOr types.str;
      readOnly = true;
      internal = true;
      default = if sources != [ ] then command else null;
      description = "Command prefix for emitting the metadata provider manifest inside unified reconciliation.";
    };
    mergedFieldRules = mkOption {
      type = types.attrsOf (pkgs.formats.json { }).type;
      readOnly = true;
      internal = true;
      default = mergedFieldRules;
      description = "Normalized metadata field rules consumed by unified SQL reconciliation.";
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
    ];
    systemd = {
      services = {
        bookorbit-metadata = lib.mkIf (sources != [ ]) {
          description = "BookOrbit metadata providers";
          wantedBy = [ "multi-user.target" ];
          environment = {
            SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
          }
          // lib.optionalAttrs cfg.openStax.enable {
            OPENSTAX_CATALOGUE = openStaxCatalogue;
          };
          serviceConfig = {
            ExecStart = command;
            User = server.user;
            Group = server.group;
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
          }
          // lib.optionalAttrs cfg.openStax.enable {
            CacheDirectory = cache;
            CacheDirectoryMode = "0750";
          };
        };
        # A CMS outage must not block BookOrbit startup or replace a good persisted catalogue.
        bookorbit-openstax = lib.mkIf cfg.openStax.enable {
          description = "Refresh the persistent OpenStax textbook metadata catalogue";
          after = [ "network-online.target" ];
          wants = [ "network-online.target" ];
          environment = {
            SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
            OPENSTAX_CATALOGUE = openStaxCatalogue;
          };
          serviceConfig = {
            Type = "oneshot";
            User = server.user;
            Group = server.group;
            CacheDirectory = cache;
            CacheDirectoryMode = "0750";
            ExecStart = "${lib.getExe metadata} --refresh-openstax --force";
            TimeoutStartSec = "5min";
            NoNewPrivileges = true;
            PrivateDevices = true;
            PrivateTmp = true;
            ProtectHome = true;
            ProtectSystem = "strict";
            CapabilityBoundingSet = "";
          };
        };
        bookorbit = lib.mkIf (sources != [ ]) {
          wants = [ "bookorbit-metadata.service" ];
          after = [ "bookorbit-metadata.service" ];
        };
      };
      timers.bookorbit-openstax = lib.mkIf cfg.openStax.enable {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnActiveSec = "10s";
          OnCalendar = "05:55";
          Persistent = true;
        };
      };
    };
  };
}
