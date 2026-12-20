{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.bookorbit;
  inherit (cfg.connections) clients apiKeyFile;
  inherit (lib) mkOption types;
  runtimeFile = types.addCheck (types.strMatching "/.+") (
    s: !lib.hasPrefix "/nix/store/" s && !builtins.hasContext s
  );
  field =
    type: default: description:
    mkOption { inherit type default description; };
  mapping = types.submodule (
    { config, ... }: {
      options = {
        remotePath = mkOption {
          type = types.nonEmptyStr;
          description = "Completed directory as reported by the download client.";
        };
        localPath =
          field (types.strMatching "/.+") config.remotePath
            "Same directory as mounted on BookOrbit.";
      };
    }
  );
  modeType = types.enum [
    "managed"
    "seed"
    "unmanaged"
  ];
  client = types.submodule {
    options = {
      mode =
        field (types.nullOr modeType) null
          "Optional per-client ownership mode override; null inherits connections.mode.";
      adapterType = mkOption {
        type = types.enum [
          "qbittorrent"
          "transmission"
          "deluge"
          "rtorrent"
          "nzbget"
          "sabnzbd"
          "torbox"
        ];
        description = "BookOrbit client adapter.";
      };
      baseUrl = mkOption {
        type = types.strMatching "https?://[^@?#[:space:]]+";
        description = "Client URL without credentials.";
      };
      username =
        field (types.nullOr types.str) null
          "Client username; leave unset to preserve an existing username.";
      passwordFile =
        field (types.nullOr runtimeFile) null
          "Runtime file holding the password or SABnzbd API key, never a Nix path.";
      enabled = field types.bool true "Enable this client in BookOrbit.";
      priority = field (types.ints.between 1 100) 1 "Download priority, lower first.";
      category = field types.nonEmptyStr "bookorbit" "Download category used to isolate BookOrbit jobs.";
      useHardlinks = field types.bool true "Prefer hardlinks where possible.";
      removeCompletedDownloads =
        field types.bool false
          "Allow removal of completed downloads after successful import.";
      allowPrivateAddress =
        field types.bool false
          "Allow BookOrbit to connect to a private client address.";
      pathMappings =
        field (types.listOf mapping) [ ]
          "Allowed directories for imports. Required except for clients staging downloads locally.";
    };
  };
  activeEntries = lib.mapAttrsToList (name: value: value // { inherit name; }) (
    lib.filterAttrs (
      _: value: (if value.mode == null then cfg.connections.mode else value.mode) != "unmanaged"
    ) clients
  );
  credential = i: "client-${toString i}";
  payload = {
    inherit (cfg.connections) mode;
    clients = lib.imap0 (
      i: entry:
      lib.filterAttrs (_: value: value != null) (removeAttrs entry [ "passwordFile" ])
      // lib.optionalAttrs (entry.passwordFile != null) { credential = credential i; }
    ) activeEntries;
  };
  configFile = pkgs.writeText "bookorbit-clients.json" (builtins.toJSON payload);
in
{
  options.services.bookorbit.connections = {
    mode = field modeType "managed" "Default ownership mode for declared download clients.";
    apiKeyFile =
      field (types.nullOr runtimeFile) null
        "Runtime file with a BookOrbit write key granted Manage app settings.";
    clients =
      field (types.attrsOf client) { }
        "Download clients keyed by their display names. Removing an entry stops management without deleting the client.";
  };
  config = lib.mkIf (cfg.enable && activeEntries != [ ]) {
    assertions = [
      {
        assertion = apiKeyFile != null;
        message = "services.bookorbit.connections.apiKeyFile is required when managing download clients.";
      }
      {
        assertion = lib.all (c: c.adapterType == "torbox" || c.pathMappings != [ ]) activeEntries;
        message = "BookOrbit needs pathMappings for each non-staging client.";
      }
      {
        assertion =
          lib.length (lib.unique (map (c: lib.toLower (lib.trim c.name)) activeEntries))
          == lib.length activeEntries;
        message = "BookOrbit client names must be unique ignoring case and whitespace.";
      }
    ];
    systemd.services.bookorbit-connections = {
      description = "Apply BookOrbit download clients via the local administration API";
      wantedBy = [ "bookorbit.service" ];
      after = [ "bookorbit.service" ];
      partOf = [ "bookorbit.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        DynamicUser = true;
        ProtectHome = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        NoNewPrivileges = true;
        IPAddressDeny = "any";
        IPAddressAllow = "localhost";
        LoadCredential =
          lib.optional (apiKeyFile != null) "api-key:${apiKeyFile}"
          ++ lib.concatLists (
            lib.imap0 (
              i: entry: lib.optional (entry.passwordFile != null) "${credential i}:${entry.passwordFile}"
            ) activeEntries
          );
        ExecStart = "${pkgs.python3}/bin/python3 ${../scripts/connections.py} ${toString cfg.environment.PORT} ${configFile}";
      };
    };
  };
}
