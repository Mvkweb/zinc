{
  description = "Zinc - terminal emulator written in zig from scratch";

  nixConfig = {
    extra-substituters = [
      "https://zinc-term.cachix.org"
    ];
    extra-trusted-public-keys = [
      "zinc-term.cachix.org-1:k/Cn7QenBiSTdY89Ns2c31aXskKvb3M7i3QPq6uAkaY="
    ];
  };

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
  };

  outputs = {
    self,
    nixpkgs,
  }: let
    systems = [
      "x86_64-linux"
      "aarch64-linux"
    ];
    forEachSystem = f:
      nixpkgs.lib.genAttrs systems (
        system:
          f (import nixpkgs {inherit system;})
      );
  in {
    packages = forEachSystem (pkgs: let
      zinc = pkgs.callPackage ./nix/package.nix {};
    in {
      default = zinc;
      inherit zinc;
    });

    devShells = forEachSystem (pkgs: {
      default = pkgs.mkShell {
        packages = with pkgs; [
          zig
          zls
          pkg-config
          wayland
          libxkbcommon
          freetype
          fontconfig
          hicolor-icon-theme
        ];
        LD_LIBRARY_PATH = pkgs.lib.makeLibraryPath (with pkgs; [
          wayland
          libxkbcommon
          freetype
          fontconfig
        ]);
      };
    });

    homeManagerModules.default = import ./nix/hm-module.nix self;
    homeManagerModules.zinc = self.homeManagerModules.default;

    overlays = {
      default = final: prev: {
        zinc = self.packages.${prev.stdenv.hostPlatform.system}.zinc;
      };
      zinc = self.overlays.default;
    };
  };
}
