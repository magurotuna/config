# Common NixOS configuration shared across all machines
{ config, pkgs, ... }:

{
  # Bootloader
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  # Use NixOS' default kernel; linuxPackages_latest exposed iwlwifi instability on this host.
  boot.kernelPackages = pkgs.linuxPackages;

  # Networking
  networking.networkmanager.enable = true;
  networking.networkmanager.wifi.powersave = false;

  # iwlwifi: use CAM (Continuously Active Mode) for better throughput
  boot.extraModprobeConfig = "options iwlmvm power_scheme=1";

  # Timezone and locale
  time.timeZone = "Asia/Tokyo";

  i18n.defaultLocale = "en_US.UTF-8";

  i18n.extraLocaleSettings = {
    LC_ADDRESS = "en_US.UTF-8";
    LC_IDENTIFICATION = "en_US.UTF-8";
    LC_MEASUREMENT = "en_US.UTF-8";
    LC_MONETARY = "en_US.UTF-8";
    LC_NAME = "en_US.UTF-8";
    LC_NUMERIC = "en_US.UTF-8";
    LC_PAPER = "en_US.UTF-8";
    LC_TELEPHONE = "en_US.UTF-8";
    LC_TIME = "en_US.UTF-8";
  };

  # Japanese input method
  i18n.inputMethod = {
    enable = true;
    type = "fcitx5";
    fcitx5.addons = with pkgs; [
      fcitx5-mozc
      fcitx5-gtk
    ];
    fcitx5.waylandFrontend = true;
    fcitx5.settings.inputMethod = {
      GroupOrder."0" = "Default";
      "Groups/0" = {
        Name = "Default";
        "Default Layout" = "us";
        DefaultIM = "mozc";
      };
      "Groups/0/Items/0".Name = "keyboard-us";
      "Groups/0/Items/1".Name = "mozc";
    };
  };

  # X server and keyboard
  services.xserver = {
    enable = true;
    autoRepeatDelay = 50;
    autoRepeatInterval = 10;
  };

  services.xserver.xkb = {
    layout = "us";
    variant = "";
  };

  # KDE Plasma Desktop Environment
  services.displayManager.sddm.enable = true;
  services.displayManager.sddm.wayland.enable = true;
  services.desktopManager.plasma6.enable = true;

  # Portal for screen capture, file picker, etc.
  xdg.portal = {
    enable = true;
    extraPortals = [ pkgs.kdePackages.xdg-desktop-portal-kde ];
  };

  # Touchpad support
  services.libinput.enable = true;

  # Sound with PipeWire
  services.pulseaudio.enable = false;
  security.rtkit.enable = true;
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
    # Prevent auto-switching to low-quality HSP/HFP headset profile when an app starts recording
    wireplumber.extraConfig."11-bluetooth-policy" = {
      "wireplumber.settings" = {
        "bluetooth.autoswitch-to-headset-profile" = false;
      };
    };
  };

  # Bluetooth
  hardware.bluetooth.enable = true;
  hardware.bluetooth.powerOnBoot = true;

  # Enable uinput for xremap
  hardware.uinput.enable = true;
  services.udev.extraRules = ''
    KERNEL=="event*", SUBSYSTEM=="input", GROUP="input", MODE="0660"
  '';

  # Docker
  virtualisation.docker.enable = true;

  # Trust Docker bridge interfaces so containers can reach host services
  networking.firewall.trustedInterfaces = [ "docker0" "br-+" ];

  # KVM/QEMU virtualization
  virtualisation.libvirtd.enable = true;
  programs.virt-manager.enable = true;

  # Tailscale
  services.tailscale = {
    enable = true;
    extraSetFlags = [ "--ssh" ];
  };

  # Wireshark (allow non-root packet capture)
  programs.wireshark = {
    enable = true;
    package = pkgs.wireshark; # use the GUI version from home.nix
  };

  # SSH
  services.openssh.enable = true;

  # Disable suspend/sleep
  systemd.targets.sleep.enable = false;
  systemd.targets.suspend.enable = false;
  systemd.targets.hibernate.enable = false;
  systemd.targets.hybrid-sleep.enable = false;

  # User account
  users.users.yusuke = {
    isNormalUser = true;
    description = "Yusuke Tanaka";
    extraGroups = [ "networkmanager" "wheel" "input" "uinput" "docker" "libvirtd" "wireshark" ];
    shell = pkgs.zsh;
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICvQDA+7nwBLvGR2chGwQy+T4YawJTVe8IJYJvoURLdi yusuke@Yusukes-MacBook-Pro.local"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKI5RlnfeT4E76A2nKNxSDyR47ceT6X5fPvhBwwxhaG8 yusuktan@maguro.dev"
    ];
  };

  # nix-ld: run unpatched dynamic binaries
  programs.nix-ld.enable = true;

  # Programs
  programs.firefox.enable = true;
  programs.zsh.enable = true;
  programs._1password.enable = true;
  programs._1password-gui.enable = true;

  # Allow unfree packages
  nixpkgs.config.allowUnfree = true;

  # System packages
  environment.systemPackages = with pkgs; [
    vim
    neovim
    wget
    git
    lsof
    bubblewrap
    iw
    pciutils
  ];

  # Fonts
  fonts = {
    packages = with pkgs; [
      nerd-fonts.jetbrains-mono
      noto-fonts-cjk-sans
      (google-fonts.override { fonts = [ "Google Sans Code" ]; })
    ];

    fontconfig.defaultFonts = {
      sansSerif = [ "Noto Sans CJK JP" ];
      serif = [ "Noto Serif CJK JP" ];
    };
  };

  # Enable flakes
  nix.settings.experimental-features = [ "nix-command" "flakes" ];

  # Garbage collection
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 14d";
  };
}
