{ pkgs, ... }: {
  languages.zig.enable = true;

  packages = with pkgs; [
    wayland
    libxkbcommon
    freetype
    fontconfig
    hicolor-icon-theme
  ];

}
