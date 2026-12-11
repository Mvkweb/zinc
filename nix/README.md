# Zinc on Nix

Zinc ships a flake with a package, an overlay and a Home Manager module.

- [Try it](#try-it)
- [Binary cache](#binary-cache)
- [Install declaratively (flake)](#install-declaratively-flake)
- [Home Manager module](#home-manager-module)

## Try it

```sh
nix run github:Mvkweb/zinc
```

## Binary cache
 
Building Zinc needs the Zig toolchain. A Cachix cache avoids that:
 
| | |
|---|---|
| Substituter | `https://zinc-term.cachix.org` |
| Public key | `zinc-term.cachix.org-1:k/Cn7QenBiSTdY89Ns2c31aXskKvb3M7i3QPq6uAkaY=` |
 
**Imperative:** the flake declares the cache in `nixConfig`, so Nix asks
whether to trust it the first time you use the flake. Answer `y` to both
`extra-substituters` and `extra-trusted-public-keys`.
 
**Declarative (NixOS):** add it to your system config so there is no prompt:
 
```nix
nix.settings = {
  extra-substituters = [ "https://zinc-term.cachix.org" ];
  extra-trusted-public-keys = [
    "zinc-term.cachix.org-1:k/Cn7QenBiSTdY89Ns2c31aXskKvb3M7i3QPq6uAkaY="
  ];
};
```
 
> **Do not** use `inputs.zinc.inputs.nixpkgs.follows = "nixpkgs"`. Zinc is built
> against its own pinned nixpkgs; overriding it changes the derivation, the
> cache no longer matches and you compile Zinc locally.

## Install declaratively (flake)
 
```nix
# flake.nix
{
  inputs.zinc.url = "github:Mvkweb/zinc";
 
  outputs = { nixpkgs, zinc, ... }: {
    nixosConfigurations.myhost = nixpkgs.lib.nixosSystem {
      modules = [
        ({ pkgs, ... }: {
          environment.systemPackages = [ zinc.packages.${pkgs.stdenv.hostPlatform.system}.default ];
        })
      ];
    };
  };
}
```
 
With the overlay (`pkgs.zinc`):
 
```nix
nixpkgs.overlays = [ zinc.overlays.default ];
environment.systemPackages = [ pkgs.zinc ];
```

## Home Manager module
 
The module installs Zinc and manages `~/.config/zinc/config` from Nix.
 
### Enable it
 
Import the module once (for every user, or just one):
 
```nix
home-manager.sharedModules = [ inputs.zinc.homeManagerModules.default ];
# or
home-manager.users.<name>.imports = [ inputs.zinc.homeManagerModules.default ];
```
 
Standalone Home Manager: add it to `imports` in your `home.nix` instead.
 
### Configure it
 
`settings` takes the **same keys as the Zinc config file**
(see the [default config](../README.md) or the `config` file Zinc generates on
first launch).
 
```nix
programs.zinc = {
  enable = true;
  settings = {
    font-family = "JetBrainsMono Nerd Font";
    font-size = 13.0;
    padding-x = 25;
    padding-y = 25;
    background-opacity = 0.78;
    cursor-style = "bar";
    cursor-glide = true;
 
    # repeated keys are lists
    palette = [ "0=#1e1e2e" "1=#f38ba8" ];
  };
};
```
 
| Nix type | Written as |
|---|---|
| `string` | `key = "value"` |
| `bool` / `int` / `float` | `key = true` / `key = 25` / `key = 13.000000` |
| `list of string` | one `key = entry` line per entry (no quotes), e.g. `palette` |
 
### Options
 
| Option | Default | Description |
|---|---|---|
| `programs.zinc.settings` | `{}` | Config keys, see above. |
| `programs.zinc.mutable` | `true` | Keep the config file writable (see below). |
 
### Mutable vs. immutable
 
**`mutable = true` (default).** `~/.config/zinc/config` is a normal file, so
Zinc's settings GUI (`Ctrl+,`), "Open config" and your editor keep working.
On each `home-manager switch`, only the keys you declare in `settings` are
written; everything else in the file is left as is, including comments and
ordering.

- **Launch Zinc once first.** Zinc writes its full commented reference config
  when the file is missing. The module does not create the file, so on a fresh
  install the first `switch` only prints a reminder; launch Zinc, then run
  `switch` again.
- A declared key replaces its existing line, or is appended if it is missing.
- `palette` entries are matched by index (`0x1`, `01` and `1` are the same
  entry). Zinc also accepts `colorN` / `regularN` / `brightN` for the same
  colors; the module does not match those, so if the file already sets an
  index that way and you declare it via `palette`, both lines stay and the one
  parsed last wins. Use the same spelling in the file and in `settings`.
- If nothing changed, the file is not rewritten, so Zinc does not reload.
- Declared keys win: if you change one in the GUI, the next `switch` puts the
  Nix value back. Keys you do **not** declare are never touched.
- Removing a key from `settings` does not delete it from the file.
- Requires `python3` at activation time (pulled in automatically).

**`mutable = false`.** The file is a symlink into the Nix store: fully
declarative and reproducible. The module writes `config-version` for the
installed package, so Zinc does not drop a `config.new` next to it.

> **Do not save from Zinc's settings GUI in this mode.** The GUI saves by
> writing `config.tmp` and renaming it over `config`, which replaces the
> symlink with a regular file. The save works, but the next
> `home-manager switch` fails because it would clobber that file. Either avoid
> saving from the GUI, or set `home-manager.backupFileExtension` so Home
> Manager backs the file up and relinks it.

**Switching from `true` to `false`:** a regular file is already in place, so
the first `switch` fails with a "would be clobbered" error. Move or delete
`~/.config/zinc/config` (or set `home-manager.backupFileExtension`) and switch
again.

### Validating

Zinc ignores keys it does not know, so a typo such as `cursor-stlye` is silent.
Compare against the generated reference (`~/.config/zinc/config`, or
`config.new` after an update) if a setting does not seem to apply.
