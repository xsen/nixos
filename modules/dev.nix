{ username, pkgs, ... }:
let
  vHosts = import ./dev-hosts.nix;
in
{
  users.users."${username}".extraGroups = [
    "docker"
  ];

  virtualisation = {
    docker = {
      enable = true;
    };
  };

  networking.hosts = vHosts.hosts;

  services = {
    nginx = {
      enable = true;
      virtualHosts = vHosts.virtualHosts;
    };
    ollama = {
      enable = false;
      package = pkgs.ollama-cuda;
    };
  };

  environment.systemPackages = with pkgs; [
    nil
    nixd
    glib
    net-tools
    hunk
    herdr
    mkcert
    php83
    php83Packages.composer
    antigravity-ide
    nodejs
    bun
    pkg-config
    openssl
    openssl.dev
    lazygit
    lazydocker
    neovim
    claude-code
    opencode
    pi-coding-agent
    codex
    llmfit
    (llama-cpp.override { cudaSupport = true; })
    cargo
    rustc
    rustfmt
    rust-analyzer
    gcc
    clippy
    python3
    uv
    beekeeper-studio
    zed-editor
  ];
}
