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

      setupAntigravityCliSettings = lib.hm.dag.entryAfter [ "linkGeneration" ] ''
        if [ -z "''${DRY_RUN:-}" ]; then
          (
            target="$HOME/.gemini/antigravity-cli/settings.json"
            template="${./antigravity/cli-settings.json}"
            mkdir -p "$HOME/.gemini/antigravity-cli"

            tmp_existing="$(mktemp)"
            tmp_out="$(mktemp "$HOME/.gemini/antigravity-cli/settings.json.tmp.XXXXXX")"
            trap 'rm -f "$tmp_existing" "$tmp_out"' EXIT

            if [ -e "$target" ] && ${pkgs.jq}/bin/jq -e 'type == "object"' "$target" >/dev/null 2>&1; then
              cp "$target" "$tmp_existing"
            else
              printf '{}\n' > "$tmp_existing"
            fi

            if ${pkgs.jq}/bin/jq -n \
              --slurpfile template "$template" \
              --slurpfile existing "$tmp_existing" \
              '($existing[0] // {}) as $cur
               | $template[0]
               | if ($cur.trustedWorkspaces | type) == "array" then .trustedWorkspaces = $cur.trustedWorkspaces else . end
               | if ($cur.model | type) == "string" and ($cur.model | length) > 0 then .model = $cur.model else . end' \
              > "$tmp_out" && [ -s "$tmp_out" ]; then
              chmod 600 "$tmp_out"
              mv -f "$tmp_out" "$target"
            fi
          )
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
