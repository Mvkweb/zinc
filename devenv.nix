{ pkgs, ... }: {
  languages.zig.enable = true;

  packages = with pkgs; [
    wayland
    libxkbcommon
    freetype
    fontconfig
    hicolor-icon-theme
  ];

  cachix = {
    enable = true;
    push = "zinc-term";
    pull = ["zinc-term"];
  };
}
