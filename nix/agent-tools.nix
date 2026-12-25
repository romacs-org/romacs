# The pinned tools agents and shells work with, in one bin directory:
# tools on PATH and no compiler, library or variable, so what they build
# links against the host's libraries and runs on its drivers. Beside it
# etc/fonts/fonts.conf has the display tests' fonts, for FONTCONFIG_FILE.
{
  lib,
  pkgs,
  rustToolchain,
}:
let
  fonts = pkgs.linkFarm "romacs-agent-fonts" {
    "etc/fonts/fonts.conf" = pkgs.makeFontsConf {
      fontDirectories = [
        pkgs.dejavu_fonts
        pkgs.ubuntu-classic
      ];
    };
  };
in
pkgs.buildEnv {
  name = "romacs-agent-tools";
  pathsToLink = [
    "/bin"
    "/etc/fonts"
  ];
  paths = [
    rustToolchain
    pkgs.cargo-nextest
    pkgs.sccache
  ]
  # The display tests' private compositors, their fonts, input and screenshots.
  ++ lib.optionals pkgs.stdenv.hostPlatform.isLinux [
    pkgs.weston
    pkgs.labwc
    pkgs.wlr-randr
    pkgs.wtype
    pkgs.grim
    pkgs.xvfb
    pkgs.xauth
    pkgs.xdpyinfo
    pkgs.imagemagick
    fonts
  ];
}
