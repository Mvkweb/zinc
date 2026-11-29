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
}:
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

  meta = {
    description = "Terminal emulator written in Zig from scratch";
    mainProgram = "zinc";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
  };
}
