{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.bookorbit;
  envFile = "/var/lib/bookorbit-secrets/server.env";
  dependency = {
    requires = [ "bookorbit-bootstrap.service" ];
    after = [ "bookorbit-bootstrap.service" ];
  };
in
{
  options.services.bookorbit.generateSecrets = lib.mkEnableOption "first-install runtime key generation in /var/lib/bookorbit-secrets/server.env";
  config = lib.mkIf (cfg.enable && cfg.generateSecrets) {
    services.bookorbit.environmentFile = envFile;
    systemd.services = {
      bookorbit-migrate = dependency;
      bookorbit-read-aloud-worker = lib.mkIf cfg.readAloud.enable dependency;
      bookorbit-bootstrap = {
        description = "Initialize persistent BookOrbit keys";
        serviceConfig = {
          Type = "oneshot";
          StateDirectory = "bookorbit-secrets";
          StateDirectoryMode = "0700";
          UMask = "0077";
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateNetwork = true;
          NoNewPrivileges = true;
        };
        script = ''
          set -eu
          if [[ ! -e ${envFile} ]]; then
            for key in JWT_SECRET SETUP_BOOTSTRAP_TOKEN MIGRATION_ENCRYPTION_KEY EMAIL_ENCRYPTION_KEY BOOK_REQUEST_ENCRYPTION_KEY READ_ALOUD_WORKER_TOKEN; do
              value=$(${lib.getExe pkgs.openssl} rand -hex 32)
              printf '%s=%s\n' "$key" "$value"
            done > ${envFile}.tmp
            mv ${envFile}.tmp ${envFile}
          fi
          test -s ${envFile}
        '';
      };
    };
  };
}
