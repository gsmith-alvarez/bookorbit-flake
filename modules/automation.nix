{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.bookorbit;
  policy = cfg.automation;
  meta = cfg.metadataProviders;
  inherit (lib) mkIf mkOption types;
  modeType = types.enum [
    "managed"
    "seed"
    "unmanaged"
  ];
  localDatabase = cfg.createDatabaseLocally && cfg.user == "bookorbit";
  settings =
    if policy.mode != "unmanaged" then
      (if policy.settingsFile != null then lib.importJSON policy.settingsFile else { }) // policy.settings
    else
      { };
  indexersActive = cfg.indexers.mode != "unmanaged" && cfg.indexers.items != [ ];
  automationActive = policy.mode != "unmanaged" && (settings != { } || policy.librivoxTier);
  destinationsActive =
    policy.destinationsMode != "unmanaged" && (cfg.paths.books != null || cfg.paths.audiobooks != null);
  metadataActive = meta.registrationMode != "unmanaged" && meta.manifestCommand != null;
  fieldRulesActive = meta.fieldRulesMode != "unmanaged" && meta.mergedFieldRules != { };
  anyActive =
    indexersActive || automationActive || destinationsActive || metadataActive || fieldRulesActive;
  baseConfig = {
    indexers = {
      mode = if indexersActive then cfg.indexers.mode else "unmanaged";
      items = if indexersActive then cfg.indexers.items else [ ];
    };
    automation = {
      mode = if automationActive then policy.mode else "unmanaged";
      librivoxTier = policy.librivoxTier;
      librivoxEnabled = cfg.plugins.librivox.enable;
      settings = if automationActive then settings else { };
    };
    destinations = {
      mode = if destinationsActive then policy.destinationsMode else "unmanaged";
      books = if destinationsActive && cfg.paths.books != null then cfg.paths.books else "";
      audiobooks =
        if destinationsActive && cfg.paths.audiobooks != null then cfg.paths.audiobooks else "";
    };
    metadataProviders = {
      mode = if metadataActive then meta.registrationMode else "unmanaged";
      items = [ ];
    };
    fieldRules = {
      mode = if fieldRulesActive then meta.fieldRulesMode else "unmanaged";
      rules = if fieldRulesActive then meta.mergedFieldRules else { };
    };
  };
  baseConfigFile = pkgs.writeText "bookorbit-reconcile.json" (builtins.toJSON baseConfig);
in
{
  options.services.bookorbit.automation = {
    enable = lib.mkEnableOption "applying request policy and library destinations at startup";
    mode = mkOption {
      type = modeType;
      default = if policy.enable then "managed" else "unmanaged";
      defaultText = lib.literalExpression ''if config.services.bookorbit.automation.enable then "managed" else "unmanaged"'';
      description = "Ownership mode for declared book_request_* settings.";
    };
    destinationsMode = mkOption {
      type = modeType;
      default = if policy.enable then "managed" else "unmanaged";
      defaultText = lib.literalExpression ''if config.services.bookorbit.automation.enable then "managed" else "unmanaged"'';
      description = "Ownership mode for default library/folder destinations.";
    };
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

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = !anyActive || localDatabase;
        message = "BookOrbit SQL reconciliation requires the native local PostgreSQL database and bookorbit user.";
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
    ];
    systemd.services.bookorbit.preStart = mkIf anyActive ''
      ${
        if metadataActive then
          ''
            providers=$(${meta.manifestCommand} --manifest)
            config=$(${lib.getExe pkgs.jq} -c --argjson providers "$providers" '.metadataProviders.items = $providers' ${baseConfigFile})
          ''
        else
          ''
            config=$(<${baseConfigFile})
          ''
      }
      ${lib.getExe' config.services.postgresql.package "psql"} -X -w -1 -d bookorbit \
        --set=ON_ERROR_STOP=1 --set=config="$config" --file=${../scripts/reconcile.sql}
    '';
  };
}
