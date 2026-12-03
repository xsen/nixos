{ pkgs, inputs, ... }:
{
  programs = {
    ssh.startAgent = true;
    fish.enable = true;
    zsh.enable = true;
    command-not-found.enable = false;
    hyprland = {
      enable = true;
      withUWSM = true;
      xwayland.enable = true;
    };
    throne = {
      enable = true;
      tunMode = {
        enable = true;
        setuid = true;
      };
    };
  };

  environment.systemPackages = with pkgs; [
    localsend
    throne
    home-manager
    pciutils
    nixfmt
    wget
    curl
    git
    vim
    zip
    p7zip
    zoxide
    yazi
    bottom
    ncdu
    fastfetch
    eza
    fzf
    bat
    libcap
    lm_sensors
    ripgrep
    tldr
    unzip
    ghostty
    libnotify
    wl-clipboard
    pcmanfm-qt
    peazip
    libva-utils
    vulkan-tools
    nextcloud-client
    yandex-browser-stable
    hyprcursor
    hyprsunset
    hyprpaper
    tor-browser
    hyprshot
    hyprlock
    hypridle
    satty
    telegram-desktop
    google-chrome
    firefox
    blueman
    keepassxc
    ticktick
    discord
    libreoffice-qt
    koreader
    figma-linux
    haruna
    qbittorrent
    viewnior
    jq
    nh
    # openshot-qt
    ffmpeg_6-full
    # Pin Electron 43 for Obsidian 1.15.1: Electron 45 omits details.frame on worker
    # webRequest.onBeforeRequest (app://obsidian.md/worker.js), crashing main.js.
    # Remove once Obsidian handles missing details.frame or nixpkgs pins a compatible Electron.
    (obsidian.override {
      electron = electron_43;
      commandLineArgs = "--disable-gpu-compositing";
    })
  ];
}
