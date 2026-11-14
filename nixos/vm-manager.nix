{ config, lib, pkgs, ... }:
let
  cfg = config.virtualisation.osx-kvm.manager;
in {
  options.virtualisation.osx-kvm.manager = {
    enable = lib.mkEnableOption "the macOS template and instance manager";
    memoryMax = lib.mkOption {
      type = lib.types.ints.positive;
      default = 10000000000;
      description = "Aggregate memory limit in bytes for all managed user-session VMs, including overhead.";
    };
    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage ../pkgs/vm-manager { memoryMax = cfg.memoryMax; };
      description = "The manager package; its memory limit must match the slice limit.";
    };
  };
  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ cfg.package ];
    systemd.user.slices.osx-kvm-vms = {
      description = "Shared memory budget for managed macOS virtual machines";
      sliceConfig = {
        MemoryAccounting = true;
        MemoryMax = cfg.memoryMax;
        MemorySwapMax = 0;
      };
    };
  };
}
