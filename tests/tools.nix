{
  pkgs,
  tools,
}:
pkgs.runCommand "bookorbit-tools-check"
  {
    nativeBuildInputs = [
      tools.library
      tools.downloads
      pkgs.jq
    ];
  }
  ''
    bookorbit-library --help >/dev/null
    mkdir profile
    echo '{"music":{"save_path":"/music"}}' > profile/categories.json
    bookorbit-downloads qbittorrent profile "$PWD/books"
    jq -e --arg path "$PWD/books" '.music.save_path == "/music" and .bookorbit.save_path == $path' profile/categories.json
    bookorbit-downloads shelfmark shelfmark https://books.example.org /srv/library
    jq -e '.DESTINATION == "/srv/library/book-dock" and .DESTINATION_AUDIOBOOK == "/srv/library/audiobooks"' shelfmark/plugins/downloads.json
    touch "$out"
  ''
