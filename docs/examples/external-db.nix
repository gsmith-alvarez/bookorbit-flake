{ ... }:
{
  services.bookorbit = {
    enable = true;
    createDatabaseLocally = false;
    registerSources = false; # also required to keep SQL reconciliation off
    # Runtime file containing DATABASE_URL and persistent BookOrbit keys.
    environmentFile = "/run/secrets/bookorbit.env";
    libraryRoot = "/srv/library";
    environment = {
      PORT = 6061;
      APP_URL = "https://books.example.org";
      TRUST_PROXY = "loopback";
    };

    plugins = {
      librivox.enable = true;
      project-gutenberg.enable = true;
    };

    # External metadata providers still run locally; register them in the UI.
    metadataProviders = {
      audioSilo.enable = true;
      crossref = {
        enable = true;
        openAlex = true;
      };
      openStax.enable = true;
    };

    # API-based client provisioning works with an external PostgreSQL database.
    connections = {
      mode = "managed";
      apiKeyFile = "/run/keys/bookorbit-provisioner";
      clients.qBittorrent = {
        adapterType = "qbittorrent";
        baseUrl = "http://127.0.0.1:8080";
        username = "reader";
        passwordFile = "/run/keys/qbittorrent";
        allowPrivateAddress = true;
        pathMappings = [ { remotePath = "/srv/downloads/torrents/bookorbit"; } ];
      };
    };
  };
}
