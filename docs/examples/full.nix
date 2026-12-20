{ pkgs, ... }:
let
  readingList = pkgs.writeTextDir "index.mjs" ''
    export default {
      apiVersion: 1,
      type: 'reading-list',
      label: 'Reading list',
      mediaKinds: ['ebook'],
      requiresCredential: false,
      credentialKind: null,
      usesCategories: false,
      seedsBack: false,
      async test() {
        return { success: true, indexerName: this.label };
      },
      async searchCatalogue() {
        return [];
      },
    };
  '';
in
{
  services = {
    qbittorrent.enable = true;
    bookorbit = {
      enable = true;
      generateSecrets = true; # new installations only
      paths = {
        books = "/mnt/library/books";
        audiobooks = "/mnt/library/audiobooks";
        dock = "/mnt/incoming/book-dock";
      };
      environment = {
        PORT = 6061;
        APP_URL = "https://books.example.org";
        TRUST_PROXY = "loopback";
        LIBRARY_BROWSE_ROOT = "/mnt";
      };

      plugins = {
        librivox.enable = true;
        project-gutenberg.enable = true;
        standard-ebooks.enable = true;
        libgen.enable = true;
        soulseek.enable = true;
      };
      indexers.mode = "seed";
      extraIndexers.reading-list = {
        package = readingList;
        register = {
          name = "Reading List";
          baseUrl = "https://reading.example.org";
          enabled = true;
          settings = {
            searchOnly = true;
          };
        };
      };

      soulseek = {
        apiKeyFile = "/run/keys/slskd";
        downloads = "/srv/slskd/complete";
        slskdPort = 5030;
      };

      automation = {
        enable = true;
        mode = "seed";
        destinationsMode = "managed";
        librivoxTier = true;
        settings = {
          book_request_auto_grab_enabled = true;
          book_request_auto_grab_min_score = 85;
        };
      };

      metadataProviders = {
        audioSilo.enable = true;
        crossref = {
          enable = true;
          openAlex = true;
        };
        openStax.enable = true;
        port = 6063;
        registrationMode = "seed";
        fieldRulesMode = "managed";
        fieldRules = {
          narrators.providers = [
            "audiosilo-recordings"
            "audible"
          ];
          genres = {
            enabled = true;
            mergeStrategy = "fillMissing";
            providers = [
              "openstax"
              "crossref-books"
            ];
          };
        };
      };

      integrations.qbittorrent = {
        enable = true;
        directory = "/srv/downloads/torrents/bookorbit";
      };
      # For local integrations.sabnzbd, enable services.sabnzbd (requires unfree unrar).
      connections = {
        mode = "managed";
        apiKeyFile = "/run/keys/bookorbit-provisioner";
        clients = {
          qBittorrent = {
            adapterType = "qbittorrent";
            baseUrl = "http://127.0.0.1:8080";
            username = "reader";
            passwordFile = "/run/keys/qbittorrent";
            allowPrivateAddress = true;
            pathMappings = [ { remotePath = "/srv/downloads/torrents/bookorbit"; } ];
          };
          SABnzbd = {
            mode = "seed";
            adapterType = "sabnzbd";
            baseUrl = "https://news.example.org";
            passwordFile = "/run/keys/sabnzbd-api-key";
            pathMappings = [
              {
                remotePath = "/downloads/complete/bookorbit";
                localPath = "/mnt/usenet/bookorbit";
              }
            ];
          };
        };
      };

      readAloud.enable = true;
    };
  };
}
