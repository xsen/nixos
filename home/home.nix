{
  lib,
  pkgs,
  inputs,
  config,
  ...
}:
{
  imports = [
    ./packages.nix
    ./hypr/hypr-config.nix
    ./swaync.nix
    ./mime.nix
    ./files.nix
    ./browser-dispatcher.nix
  ];

  wayland.windowManager.hyprland.systemd.enable = false;

  catppuccin = {
    enable = true;
    autoEnable = true;
    flavor = "mocha";
    gtk.icon.enable = true;

    cursors = {
      enable = true;
      accent = "blue";
    };
  };

  qt = {
    enable = true;
    style.name = "kvantum";
    platformTheme.name = "kvantum";
  };

  gtk = {
    enable = true;
    theme = {
      name = "catppuccin-mocha-blue-standard+rimless";
      package = pkgs.catppuccin-gtk.override {
        accents = [ "blue" ];
        size = "standard";
        tweaks = [ "rimless" ];
        variant = "mocha";
      };
    };
    gtk4.theme = null;
  };

  dconf.settings = {
    "org/gnome/desktop/interface" = {
      gtk-enable-primary-paste = true;
    };
  };

  xdg = {
    desktopEntries."ghostty-yazi" = {
      name = "Yazi File Manager (Ghostty)";
      exec = "ghostty -e yazi %f";
      terminal = false;
      mimeType = [ "inode/directory" ];
    };

    desktopEntries."herdr" = {
      name = "Herdr Workspace";
      comment = "Terminal workspace manager for AI coding agents";
      exec = "ghostty --config-file=${config.home.homeDirectory}/.config/ghostty/herdr.conf -e herdr";
      icon = "utilities-terminal";
      terminal = false;
      categories = [
        "Development"
        "System"
        "TerminalEmulator"
      ];
    };
  };

  home = {
    pointerCursor.enable = true;
    enableNixpkgsReleaseCheck = false;
    activation = {
      setupWallpapers = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        mkdir -p ~/.wallpapers

        if [ ! -f ~/.wallpapers/default.png ]; then
          cp --no-clobber "${./images/wallpaper-default.png}" ~/.wallpapers/default.png
        fi

        if [ ! -e ~/.wallpapers/current.png ]; then
          ln -sf "${./images/wallpaper-default.png}" ~/.wallpapers/current.png
        fi
      '';
    };
    sessionVariables = {
      EDITOR = "vim";
      BROWSER = "browser-dispatcher";
      TERMINAL = "ghostty";
      NH_FLAKE = "$HOME/.nix-config";
    };
    sessionPath = [
      "$HOME/.scripts"
      "$HOME/.npm-packages/bin"
      "$HOME/.local/share/JetBrains/Toolbox/scripts"
      "$HOME/.config/composer/vendor/bin"
    ];
  };
}
