# The pinned tools agents and shells work with, in one bin directory:
# tools on PATH and no compiler, library or variable, so what they build
# links against the host's libraries and runs on its drivers.
{
  lib,
  pkgs,
  rustToolchain,
}:
pkgs.buildEnv {
  name = "romacs-agent-tools";
  pathsToLink = [ "/bin" ];
  paths = [
    rustToolchain
    pkgs.cargo-nextest
  ]
  # The display tests' private compositors, their input and screenshots.
  ++ lib.optionals pkgs.stdenv.hostPlatform.isLinux [
    pkgs.weston
    pkgs.labwc
    pkgs.wlr-randr
    pkgs.wtype
    pkgs.grim
    pkgs.xvfb
    pkgs.xauth
    pkgs.xdpyinfo
  ];
}
