{ plugins }:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.bookorbit;
  inherit (lib) mkIf mkOption types;
  data = cfg.environment.APP_DATA_PATH;
  indexerDir = "${data}/plugins/indexers";
  bundledCatalog = {
    librivox = {
      name = "LibriVox";
      base_url = "https://librivox.org";
      settings = null;
    };
    soulseek = {
      name = "Soulseek (slskd)";
      base_url = "https://github.com/slskd/slskd";
      settings = null;
    };
    project-gutenberg = {
      name = "Project Gutenberg";
      base_url = "https://gutenberg.pglaf.org/cache/epub";
      settings = null;
    };
    standard-ebooks = {
      name = "Standard Ebooks";
      base_url = "https://standardebooks.org";
      settings = null;
    };
    audiobookbay = {
      name = "AudiobookBay";
      base_url = "https://audiobookbay.lu";
      settings = null;
    };
    # Without a saved list LibGen falls back to legacy formats that omit PDF.
    libgen = {
      name = "Library Genesis";
      base_url = "https://libgen.li";
      settings = {
        ebookFormats = "epub,pdf,azw3";
      };
    };
  };
  registerType = types.submodule {
    options = {
      name = mkOption {
        type = types.nonEmptyStr;
        description = "Display name stored in request_indexers.";
      };
      baseUrl = mkOption {
        type = types.strMatching "https?://[^[:space:]]+";
        description = "Base URL stored in request_indexers.";
      };
      enabled = mkOption {
        type = types.bool;
        default = true;
        description = "Whether the registered indexer starts enabled.";
      };
      settings = mkOption {
        type = types.nullOr (types.attrsOf (pkgs.formats.json { }).type);
        default = null;
        description = "Optional JSON object of adapter settings (or null).";
      };
    };
  };
  extraIndexerType = types.either types.package (
    types.submodule {
      options = {
        package = mkOption {
          type = types.package;
          description = "Trusted indexer package containing index.mjs.";
        };
        register = mkOption {
          type = types.nullOr registerType;
          default = null;
          description = "Optional declarative registration in request_indexers; null leaves registration to the UI.";
        };
      };
    }
  );
  normalizedExtras = lib.mapAttrs (
    _: entry:
    if builtins.isAttrs entry && !(lib.isDerivation entry) then
      entry
    else
      {
        package = entry;
        register = null;
      }
  ) cfg.extraIndexers;
  enabled = lib.filterAttrs (name: _: cfg.plugins.${name}.enable) plugins;
  selected = enabled // lib.mapAttrs (_: entry: entry.package) normalizedExtras;
  bundledItems = lib.mapAttrsToList (
    slug: _:
    let
      meta = bundledCatalog.${slug};
    in
    {
      name = meta.name;
      adapter_type = slug;
      base_url = meta.base_url;
      enabled = true;
      settings = meta.settings;
    }
  ) enabled;
  extraItems = lib.concatLists (
    lib.mapAttrsToList (
      slug: entry:
      lib.optional (entry.register != null) {
        name = entry.register.name;
        adapter_type = slug;
        base_url = entry.register.baseUrl;
        enabled = entry.register.enabled;
        settings = entry.register.settings;
      }
    ) normalizedExtras
  );
  registrations = bundledItems ++ extraItems;
  registeredItems = map (
    item:
    item
    // lib.optionalAttrs (cfg.indexers.adoptFrom ? ${item.adapter_type}) {
      adopt_from = cfg.indexers.adoptFrom.${item.adapter_type};
    }
  ) registrations;
in
{
  imports = [ ./gutenberg.nix ];

  options.services.bookorbit = {
    plugins = lib.mapAttrs (name: _: {
      enable = lib.mkEnableOption "the ${name} request indexer";
    }) plugins;
    extraIndexers = mkOption {
      type = types.attrsOf extraIndexerType;
      default = { };
      description = "Additional trusted indexer packages by slug, each containing index.mjs. Pass a package or { package; register = { name; baseUrl; enabled ? true; settings ? null; }; }.";
    };
    indexers = {
      mode = mkOption {
        type = types.enum [
          "managed"
          "seed"
          "unmanaged"
        ];
        default = if cfg.registerSources then "seed" else "unmanaged";
        defaultText = lib.literalExpression ''if config.services.bookorbit.registerSources then "seed" else "unmanaged"'';
        description = "Ownership mode for declared request indexers in local PostgreSQL.";
      };
      adoptFrom = mkOption {
        type = types.attrsOf types.nonEmptyStr;
        default = { };
        example = {
          librivox = "My audio source";
        };
        description = "Previous display name by plugin slug for explicit renames in managed mode.";
      };
      items = mkOption {
        type = types.listOf (pkgs.formats.json { }).type;
        readOnly = true;
        internal = true;
        default = registeredItems;
        description = "Normalized indexer registrations consumed by unified SQL reconciliation.";
      };
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion =
          cfg.indexers.adoptFrom == { }
          || (
            cfg.indexers.mode == "managed"
            && lib.all (slug: lib.any (item: item.adapter_type == slug) registrations) (
              builtins.attrNames cfg.indexers.adoptFrom
            )
          );
        message = "BookOrbit indexers.adoptFrom requires managed mode and a registration for each slug.";
      }
      {
        assertion = lib.all (slug: bundledCatalog ? ${slug}) (builtins.attrNames plugins);
        message = "Every bundled BookOrbit indexer plugin must have metadata in modules/indexers.nix.";
      }
      {
        assertion = lib.all (
          name:
          builtins.match "[a-z0-9][a-z0-9-]*" name != null
          && !(plugins ? ${name})
          && (normalizedExtras.${name}.register == null || builtins.stringLength name <= 30)
        ) (builtins.attrNames normalizedExtras);
        message = "Extra BookOrbit indexers need unique lowercase slugs (at most 30 characters when registered), distinct from bundled indexers.";
      }
    ];
    systemd.services = {
      bookorbit-migrate = mkIf (selected != { }) {
        serviceConfig.StateDirectory = mkIf (data == "/var/lib/bookorbit") "bookorbit";
        preStart = ''
          mkdir -p ${lib.escapeShellArgs (map (name: "${indexerDir}/${name}") (builtins.attrNames selected))}
        '';
      };
      # Mount only code: the loader requires real directories and writes update metadata.
      bookorbit.serviceConfig.BindReadOnlyPaths = lib.mapAttrsToList (
        name: plugin: "${plugin}/index.mjs:${indexerDir}/${name}/index.mjs"
      ) selected;
    };
  };
}
