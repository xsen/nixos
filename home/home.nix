{
  lib,
  pkgs,
  inputs,
  config,
  ...
}:
let
  mkJsonSync =
    {
      target,
      template,
      jqExpr,
    }:
    lib.hm.dag.entryAfter [ "linkGeneration" ] ''
      if [ -z "''${DRY_RUN:-}" ]; then
        (
          target="${target}"
          template="${template}"
          mkdir -p "$(dirname "$target")"

          tmp_existing="$(mktemp)"
          tmp_out="$(mktemp "$target.tmp.XXXXXX")"
          trap 'rm -f "$tmp_existing" "$tmp_out"' EXIT

          if [ -e "$target" ] && ${pkgs.jq}/bin/jq -e 'type == "object"' "$target" >/dev/null 2>&1; then
            cp "$target" "$tmp_existing"
          else
            printf '{}\n' > "$tmp_existing"
          fi

          if ${pkgs.jq}/bin/jq -n \
            --slurpfile template "$template" \
            --slurpfile existing "$tmp_existing" \
            ${lib.escapeShellArg jqExpr} \
            > "$tmp_out" && [ -s "$tmp_out" ]; then
            chmod 600 "$tmp_out"
            mv -f "$tmp_out" "$target"
          fi
        )
      fi
    '';
in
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

      setupAntigravityCliSettings = mkJsonSync {
        target = "$HOME/.gemini/antigravity-cli/settings.json";
        template = ./antigravity/cli-settings.json;
        jqExpr = ''
          ($existing[0] // {}) as $cur
          | $template[0]
          | if ($cur.trustedWorkspaces | type) == "array" then .trustedWorkspaces = $cur.trustedWorkspaces else . end
          | if ($cur.model | type) == "string" and ($cur.model | length) > 0 then .model = $cur.model else . end
        '';
      };

      setupPiModels = mkJsonSync {
        target = "$HOME/.pi/agent/models.json";
        template = ./pi/models.json;
        jqExpr = ''
          ($existing[0] // {}) as $cur
          | (if ($cur.providers | type) == "object" then $cur.providers else {} end) as $curProviders
          | ($template[0].providers // {}) as $tplProviders
          | ($template[0] * $cur)
          | .providers = (
              $curProviders * $tplProviders
              | if ($curProviders["local-llama"] | type) == "object"
                   and ($curProviders["local-llama"].models | type) == "array"
                   and ($tplProviders["local-llama"].models | type) == "array" then
                  .["local-llama"].models = (
                    ($curProviders["local-llama"].models | map(select((type == "object") and (.id | type) == "string")) | INDEX(.id)) as $curById
                    | ($tplProviders["local-llama"].models | map(.id)) as $tplIds
                    | [
                        ($tplProviders["local-llama"].models[] | . * ($curById[.id] // {})),
                        ($curProviders["local-llama"].models[] | select((type == "object") and (.id | type) == "string") | select(.id as $id | ($tplIds | index($id)) == null))
                      ]
                  )
                else . end
            )
        '';
      };

      setupPiSettings = mkJsonSync {
        target = "$HOME/.pi/agent/settings.json";
        template = ./pi/settings.json;
        jqExpr = ''
          $template[0] * ($existing[0] // {})
        '';
      };

      setupOpenCodeConfig = mkJsonSync {
        target = "$HOME/.config/opencode/opencode.json";
        template = ./opencode/opencode.json;
        jqExpr = ''
          ($existing[0] // {}) as $cur
          | (if ($cur.provider | type) == "object" then $cur.provider else {} end) as $curProvider
          | (if ($cur.mcp | type) == "object" then $cur.mcp else {} end) as $curMcp
          | ($template[0] * $cur)
          | .provider = (
              $curProvider * ($template[0].provider // {})
              | if ($curProvider["local-llama"] | type) == "object"
                   and ($curProvider["local-llama"].models | type) == "object" then
                  .["local-llama"].models = (($template[0].provider["local-llama"].models // {}) * $curProvider["local-llama"].models)
                else . end
            )
          | .mcp = (($template[0].mcp // {}) * $curMcp)
        '';
      };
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
