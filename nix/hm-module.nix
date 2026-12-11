self: {
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkEnableOption mkIf mkOption types;
  cfg = config.programs.zinc;

  # Zinc uses a flat `key = value` format. Strings are enclosed in quotes (the parser removes them);
  # lists are repeated keys WITHOUT quotes (e.g., `palette = 0=#1e1e2e`).
  fmtScalar = v:
    if lib.isBool v
    then lib.boolToString v
    else if lib.isString v
    then ''"${v}"''
    else toString v;

  fmtLine = k: v:
    if lib.isList v
    then lib.concatMapStringsSep "\n" (x: "${k} = ${x}") v
    else "${k} = ${fmtScalar v}";

  version = cfg.package.configVersion or null;

  # Immutable mode: The entire file is a symlink to the store.
  immutableText =
    lib.optionalString (version != null) "config-version = ${toString version}\n"
    + lib.concatStringsSep "\n" (lib.mapAttrsToList fmtLine cfg.settings)
    + "\n";

  # Mutable mode: Only the declared keys are passed; a script merges them into the actual file.
  spec = pkgs.writeText "zinc-hm-spec.json" (builtins.toJSON {
    settings =
      lib.mapAttrsToList (k: v: {
        key = k;
        list = lib.isList v;
        values =
          if lib.isList v
          then v
          else [(fmtScalar v)];
      })
      cfg.settings;
  });
in {
  options.programs.zinc = {
    enable = mkEnableOption "Zinc terminal emulator";

    package = mkOption {
      type = types.package;
      default = self.packages.${pkgs.stdenv.hostPlatform.system}.zinc;
      defaultText = "zinc flake package";
      description = "zinc package to be installed.";
    };

    settings = mkOption {
      type = with types;
        attrsOf (oneOf [bool int float str (listOf str)]);
      default = {};
      example = {
        font-family = "JetBrainsMono Nerd Font";
        font-size = 12.0;
        cursor-glide = true;
        palette = ["0=#1e1e2e" "1=#f38ba8"];
      };
      description = "Keys in `~/.config/zinc/config`, with the same names as those used by zinc.";
    };

    mutable = mkOption {
      type = types.bool;
      default = true;
      description = ''
        true: `~/.config/zinc/config` is a normal, editable file (settings GUI,
        "Open config", your editor). Each `home-manager switch` only rewrites
        the keys you declare in `settings`; the rest of the file remains untouched.
        Removing a key from `settings` does not delete it from the file.
        The file must already exist: launch zinc once to generate it.

        false: the file is a symlink to the Nix store (fully declarative).
        Saving from zinc's settings GUI replaces that symlink with a regular
        file, and the next `home-manager switch` then fails because it would
        clobber it. Avoid saving from the GUI in this mode, or set
        `home-manager.backupFileExtension`. Switching from `true` to `false`
        hits the same error while a regular file is in place: delete or back
        it up first.
      '';
    };
  };

  config = mkIf cfg.enable {
    home.packages = [cfg.package];

    xdg.configFile."zinc/config" = mkIf (!cfg.mutable) {
      text = immutableText;
    };

    home.activation.zincConfig = mkIf cfg.mutable (lib.hm.dag.entryAfter ["writeBoundary"] ''
      run ${pkgs.python3}/bin/python3 ${./zinc-merge.py} \
        "${config.xdg.configHome}/zinc/config" ${spec}
    '');
  };
}
