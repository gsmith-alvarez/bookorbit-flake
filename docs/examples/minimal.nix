{ ... }:
{
  services.bookorbit = {
    enable = true;
    generateSecrets = true; # new installations only
    libraryRoot = "/srv/library";
    plugins = {
      librivox.enable = true;
      project-gutenberg.enable = true;
    };
  };
}
