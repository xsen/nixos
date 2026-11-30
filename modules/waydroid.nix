{
  inputs,
  pkgs,
  config,
  ...
}:
let
  waydroidGbinderConf = pkgs.writeText "waydroid.conf" ''
    [Protocol]
    /dev/binder = aidl2
    /dev/vndbinder = aidl2
    /dev/hwbinder = hidl

    [ServiceManager]
    /dev/binder = aidl2
    /dev/vndbinder = aidl2
    /dev/hwbinder = hidl
  '';
in
{
  imports = [
    inputs.waydroid-nvidia-nix.nixosModules.waydroid-nvidia
  ];

  services.waydroid-nvidia = {
    enable = true;
    package =
      inputs.waydroid-nvidia-nix.packages.${pkgs.stdenv.hostPlatform.system}.waydroid-nvidia-full;
    # Uses Mesa NVK Vulkan driver directly inside Android container with host's open NVIDIA kernel module (RTX 4070 / Ada Lovelace)
    mode = "nvidia-prolapse";
  };

  # Prevent container unit from failing activation before initial setup ('sudo waydroid-nvidia-setup')
  systemd.services.waydroid-container = {
    unitConfig = {
      ConditionPathExists = "/var/lib/waydroid/waydroid.cfg";
    };
  };

  # Protocol mapping for Android binder IPC
  environment.etc."gbinder.d/waydroid.conf".source = waydroidGbinderConf;

  # Ensure D-Bus finds the waydroid container service bus configuration
  services.dbus.packages = [ config.services.waydroid-nvidia.package ];

  # Network configuration for Android container
  networking.firewall.trustedInterfaces = [ "waydroid0" ];
  boot.kernel.sysctl."net.ipv4.ip_forward" = 1;

  # Kernel requirements: Pressure Stall Information (PSI) for Android memory manager
  boot.kernelParams = [ "psi=1" ];

  # Host-guest integration utilities (clipboard sharing)
  environment.systemPackages = with pkgs; [
    wl-clipboard
  ];
}
