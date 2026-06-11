# NixOS module for lian-li-linux.
#
# Translates the Arch packaging (packaging/ + lianli-linux.install) into
# declarative NixOS config:
#   - loads the evdi kernel module (desktop-mode LCDs)
#   - installs the udev rules (USB/hidraw/drm permissions)
#   - runs lianli-daemon as a per-user systemd service on graphical login
#
# Usage in a NixOS configuration:
#   imports = [ inputs.lianli.nixosModules.default ];
#   services.lianli-linux.enable = true;
self:
{ config, lib, pkgs, ... }:
let
  cfg = config.services.lianli-linux;
  system = pkgs.stdenv.hostPlatform.system;
  defaultPkg = self.packages.${system}.default;
in
{
  options.services.lianli-linux = {
    enable = lib.mkEnableOption "Lian Li device control (fan/RGB/LCD) daemon and tooling";

    package = lib.mkOption {
      type = lib.types.package;
      default = defaultPkg;
      defaultText = lib.literalExpression "lianli-linux.packages.\${system}.default";
      description = "The lian-li-linux package to use.";
    };

    enableEvdi = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Load the evdi kernel module and grant user access, required for
        desktop-mode LCD devices (HydroShift II, Lancool 207, Universal
        Screen 8.8"). Disable if you only use USB fan/RGB devices.
      '';
    };

    enableUserService = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Enable the lianli-daemon systemd *user* service for all users, so it
        auto-starts on graphical login (mirrors the Arch global-enable hook).
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ cfg.package ];

    # USB / hidraw / drm permission rules from packaging/udev/99-lianli.rules.
    services.udev.packages = [ cfg.package ];

    # evdi: kernel module + auto-load at boot (PKGBUILD installs modules-load.d
    # + evdi-dkms; on NixOS the module comes from the running kernel package).
    boot.extraModulePackages = lib.mkIf cfg.enableEvdi [
      config.boot.kernelPackages.evdi
    ];
    boot.kernelModules = lib.mkIf cfg.enableEvdi [ "evdi" ];

    # Per-user daemon. The upstream unit targets the graphical session; we
    # point ExecStart at the wrapped store binary instead of /usr/bin.
    systemd.user.services.lianli-daemon = lib.mkIf cfg.enableUserService {
      description = "Lian Li Device Daemon";
      after = [ "graphical-session.target" ];
      partOf = [ "graphical-session.target" ];
      wantedBy = [ "graphical-session.target" ];
      serviceConfig = {
        Type = "simple";
        ExecStart = "${cfg.package}/bin/lianli-daemon";
        Restart = "on-failure";
        RestartSec = 5;
      };
    };
  };
}
