{
  lib,
  pkgs,
}:
let
  baseBuildInputs =
    with pkgs;
    [
      ncurses
      gnutls
      zlib
      libxml2
      fontconfig
      freetype
      harfbuzz
      cairo
      pango
      glib
      libsoup_3
      glib-networking
      libjpeg
      libtiff
      giflib
      libpng
      librsvg
      libwebp
      poppler
      dbus
      sqlite
      tree-sitter
      gmp
    ]
    ++ lib.optionals pkgs.stdenv.hostPlatform.isLinux (
      with pkgs;
      [
        # Rust dependencies may link C++ libraries even though Romacs itself
        # is Rust. Keep libstdc++ in both the package and development runtime
        # closure so freshly linked bootstrap executables are runnable.
        stdenv.cc.cc.lib
        libotf
        alsa-lib
        libselinux
        libGL
        vulkan-loader
        libxkbcommon
        mesa
        libdrm
        libgbm
        wayland
        wayland-protocols
        libx11
        libxpm
        libxcursor
        libxrandr
        libxi
        libxinerama
      ]
    );
in
{
  inherit baseBuildInputs;

  # Exercise the optional player in development without linking the editor
  # against libmpv. Weston hosts the display tests' headless sessions.
  developmentBuildInputs =
    baseBuildInputs
    ++ [ pkgs.mpv-unwrapped ]
    ++ lib.optionals pkgs.stdenv.hostPlatform.isLinux [
      pkgs.weston
      pkgs.libva
    ];
}
