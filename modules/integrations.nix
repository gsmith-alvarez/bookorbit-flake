{ config, lib, ... }:
let
  cfg = config.services.bookorbit;
  inherit (cfg.integrations) qbittorrent sabnzbd shelfmark;
  inherit (lib) mkOption mkIf types;
  downloads = lib.getExe' cfg.downloadsPackage "bookorbit-downloads";
  directory =
    description:
    mkOption {
      inherit description;
      type = types.strMatching "/.+";
    };
  categoryOptions = name: {
    enable = lib.mkEnableOption "configuring a category on the local ${name} service";
    category = mkOption {
      type = types.strMatching "[a-zA-Z0-9_-]+";
      default = "bookorbit";
      description = "Category name to match the BookOrbit download client.";
    };
    directory = directory "Absolute destination on the ${name} host.";
  };
in
{
  options.services.bookorbit.integrations = {
    qbittorrent = categoryOptions "qBittorrent" // {
      configDirectory = mkOption {
        type = types.strMatching "/.+";
        default = "${config.services.qbittorrent.profileDir}/qBittorrent/config";
        description = "Directory containing categories.json.";
      };
    };
    sabnzbd = categoryOptions "SABnzbd";
    shelfmark = {
      enable = lib.mkEnableOption "seeding missing settings in the local Shelfmark service";
      configDirectory = directory "Shelfmark configuration directory.";
    };
  };
  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = !qbittorrent.enable || config.services.qbittorrent.enable;
        message = "Enable services.qbittorrent for the local category hook.";
      }
      {
        assertion = !sabnzbd.enable || config.services.sabnzbd.enable;
        message = "Enable services.sabnzbd for the local category hook.";
      }
      {
        assertion =
          !shelfmark.enable
          || (
            cfg.paths.dock != null
            && cfg.paths.audiobooks != null
            && config.systemd.services.shelfmark.serviceConfig ? ExecStart
          );
        message = "Shelfmark integration requires a shelfmark system service, paths.dock and paths.audiobooks.";
      }
    ];
    systemd.services.qbittorrent.preStart = mkIf qbittorrent.enable (
      lib.mkAfter ''
        ${downloads} qbittorrent ${
          lib.escapeShellArgs [
            qbittorrent.configDirectory
            qbittorrent.directory
            qbittorrent.category
          ]
        }
      ''
    );
    services.sabnzbd.settings.categories = mkIf sabnzbd.enable {
      ${sabnzbd.category} = {
        name = sabnzbd.category;
        dir = sabnzbd.directory;
        pp = 3;
        priority = 1;
      };
    };
    systemd.services.shelfmark.preStart = mkIf shelfmark.enable (
      lib.mkAfter ''
        ${downloads} shelfmark-paths ${
          lib.escapeShellArgs [
            shelfmark.configDirectory
            cfg.environment.APP_URL
            cfg.paths.dock
            cfg.paths.audiobooks
          ]
        }
      ''
    );
  };
}
