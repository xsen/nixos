{ config, ... }:
let
  nixConfigDir = "${config.home.homeDirectory}/Code/nixos/xsen";
in
{
  home.file = {
    ".npmrc".source = ./npmrc;

    # Out-of-store symlinks for mutable configuration files (accessible for agents/user without rebuilding)
    ".config/zed/settings.json".source =
      config.lib.file.mkOutOfStoreSymlink "${nixConfigDir}/home/zed/settings.json";
    ".config/zed/keymap.json".source =
      config.lib.file.mkOutOfStoreSymlink "${nixConfigDir}/home/zed/keymap.json";
    ".config/zed/tasks.json".source =
      config.lib.file.mkOutOfStoreSymlink "${nixConfigDir}/home/zed/tasks.json";

    ".config/ghostty/herdr.conf".source =
      config.lib.file.mkOutOfStoreSymlink "${nixConfigDir}/home/ghostty/herdr.conf";
    ".config/herdr/config.toml".source =
      config.lib.file.mkOutOfStoreSymlink "${nixConfigDir}/home/herdr/config.toml";

    ".local/share/vicinae/extensions/cheatsheet".source =
      config.lib.file.mkOutOfStoreSymlink "${nixConfigDir}/home/vicinae/extensions/cheatsheet";

    # OpenCode configuration & skills (adapted from antigravity skills)
    ".config/opencode/AGENTS.md" = {
      source = config.lib.file.mkOutOfStoreSymlink "${nixConfigDir}/home/opencode/AGENTS.md";
      force = true;
    };
    ".config/opencode/skills/code-review".source =
      config.lib.file.mkOutOfStoreSymlink "${nixConfigDir}/home/opencode/skills/code-review";

    # Pi coding agent instructions
    ".pi/agent/AGENTS.md" = {
      source = config.lib.file.mkOutOfStoreSymlink "${nixConfigDir}/home/pi/AGENTS.md";
      force = true;
    };

    ".gemini/config/AGENTS.md".source =
      config.lib.file.mkOutOfStoreSymlink "${nixConfigDir}/home/antigravity/AGENTS.md";
    ".gemini/config/mcp_config.json" = {
      source = config.lib.file.mkOutOfStoreSymlink "${nixConfigDir}/home/antigravity/mcp_config.json";
      force = true;
    };
    ".gemini/config/skills".source =
      config.lib.file.mkOutOfStoreSymlink "${nixConfigDir}/home/antigravity/skills";
    ".gemini/config/scripts" = {
      source = config.lib.file.mkOutOfStoreSymlink "${nixConfigDir}/home/antigravity/scripts";
      force = true;
    };
    ".gemini/settings.json" = {
      source = config.lib.file.mkOutOfStoreSymlink "${nixConfigDir}/home/antigravity/settings.json";
      force = true;
    };
    ".gemini/antigravity-cli/mcp_config.json" = {
      source = config.lib.file.mkOutOfStoreSymlink "${nixConfigDir}/home/antigravity/mcp_config.json";
      force = true;
    };
    ".gemini/antigravity-cli/statusline-command.sh".source =
      config.lib.file.mkOutOfStoreSymlink "${nixConfigDir}/home/antigravity/statusline-command.sh";

    ".scripts/smart-screenshot.sh" = {
      source = ./scripts/smart-screenshot.sh;
      executable = true;
    };
    ".scripts/switch-layout" = {
      source = ./scripts/switch-layout.sh;
      executable = true;
    };
    ".scripts/launch-apps" = {
      source = ./scripts/launch-apps.sh;
      executable = true;
    };
    ".scripts/change-wallpaper" = {
      source = ./scripts/change-wallpaper.sh;
      executable = true;
    };
    ".scripts/hypridle-toggle" = {
      source = ./scripts/hypridle.sh;
      executable = true;
    };
    ".scripts/hypridle.sh" = {
      source = ./scripts/hypridle.sh;
      executable = true;
    };
    ".scripts/nh-check" = {
      source = ./scripts/nh-check.py;
      executable = true;
    };

    ".local/bin/ai-local" = {
      source = ./scripts/ai-local.sh;
      executable = true;
      force = true;
    };
    ".local/bin/local-ai" = {
      source = ./scripts/ai-local.sh;
      executable = true;
      force = true;
    };
    ".local/bin/ai-ab" = {
      source = ./scripts/ai-ab.sh;
      executable = true;
      force = true;
    };

    ".local/share/icons/start-apps-icon.png".source = ./images/start-apps-icon.png;
    ".local/share/applications/launch-apps.desktop".text = ''
      [Desktop Entry]
      Version=1.0
      Type=Application
      Name=Launch Apps
      Comment=Launches common applications
      Icon=${config.home.homeDirectory}/.local/share/icons/start-apps-icon.png
      Exec=${config.home.homeDirectory}/.scripts/launch-apps
      StartupNotify=false
    '';
  };
}
