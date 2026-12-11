{
  lib,
  stdenv,
  zig,
  pkg-config,
  wayland,
  wayland-protocols,
  libxkbcommon,
  freetype,
  fontconfig,
  hicolor-icon-theme,
}: let
  # Schema version of the config template, read from the Zig source so that
  # the Home Manager module can never drift from it.
  configVersion = builtins.fromJSON (builtins.elemAt (builtins.elemAt (
      builtins.split "CURRENT_CONFIG_VERSION: u32 = ([0-9]+);" (builtins.readFile ../src/config/loader.zig)
    )
    1)
  0);
in
  stdenv.mkDerivation {
    pname = "zinc";
    version = "0.2.1";

    src = lib.cleanSource ../.;

    nativeBuildInputs = [
      zig.hook
      pkg-config
    ];

    buildInputs = [
      wayland
      wayland-protocols
      libxkbcommon
      freetype
      fontconfig
      hicolor-icon-theme
    ];

    zigBuildFlags = [
      "-Doptimize=ReleaseFast"
    ];

    passthru = {inherit configVersion;};

    meta = {
      description = "Terminal emulator written in Zig from scratch";
      mainProgram = "zinc";
      license = lib.licenses.mit;
      platforms = lib.platforms.linux;
    };
  }
