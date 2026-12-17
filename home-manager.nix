# Home Manager module of this fork.
#
# `programs.criickt.helix` is Home Manager's own `programs.helix` module under another
# name: the options and what they do come from the Home Manager the configuration is
# built with, and the package is the one of this flake.
#
#   imports = [ inputs.criickt-helix.homeModules.default ];
#   programs.criickt.helix.enable = true;
#
# The package is only substituted from a binary cache when this flake's inputs are left
# alone, so do not make its nixpkgs follow another one.
self:
{
  config,
  pkgs,
  modulesPath,
  ...
}@args:
let
  inherit (pkgs.stdenv.hostPlatform) system;

  modulePath =
    let
      path = modulesPath + "/programs/helix";
    in
    if builtins.pathExists (path + ".nix") then path + ".nix" else path;

  # Home Manager's module, evaluated as if `programs.helix` were `programs.criickt.helix`
  # and `pkgs.helix` the package of this flake.
  upstream = import modulePath (
    args
    // {
      pkgs = pkgs // {
        helix = self.packages.${system}.default;
      };
      config = config // {
        programs = config.programs // {
          helix = config.programs.criickt.helix;
        };
      };
    }
  );
in
{
  options.programs.criickt.helix = upstream.options.programs.helix;
  inherit (upstream) config;
}
