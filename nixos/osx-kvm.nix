# NixOS module for kholia/OSX-KVM.
#
# Covers every host-side setup step from the upstream README that can be done
# declaratively on NixOS:
#
#   * kvm module options (kvm.conf / kvm_amd.conf → modprobe configuration)
#   * the ignore_msrs sysfs tweak
#   * user group membership (kvm, input, libvirtd)
#   * udev rules (vfio-kvm.rules, USB device rules)
#   * libvirt/virt-manager support (virtualisation.libvirtd + XML template)
#   * a ready-to-use VM directory (firmware copies + OpenCore via tmpfiles)
#   * optional one-shot setup (fetch macOS recovery, convert, create disk) and
#     an optional headless VM service (VNC on :5901, SSH forwarded to :2222)
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.virtualisation.osx-kvm;

  hs = cfg.headlessService;

  kvmConf =
    let
      file = if cfg.cpuVendor == "amd" then "kvm_amd.conf" else "kvm.conf";
    in
    lib.readFile "${cfg.package}/share/osx-kvm/${file}";

  # Upstream's libvirt XML with its CHANGEME placeholder resolved to the VM
  # directory.
  libvirtXml = pkgs.runCommand "macos-libvirt.xml" { } ''
    substitute "${cfg.package}/share/osx-kvm/macOS-libvirt-Catalina.xml" "$out" \
      --replace "/home/CHANGEME/OSX-KVM" "${cfg.vmDir}"
  '';
in
{
  options.virtualisation.osx-kvm = {
    enable = lib.mkEnableOption ''
      macOS KVM (kholia/OSX-KVM) support: KVM module settings, user groups,
      udev rules and an optional headless macOS VM service
    '';

    package = lib.mkOption {
      type = lib.types.package;
      description = "The osx-kvm package to use.";
    };

    users = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        Users to add to the kvm, input (and, if libvirt support is enabled,
        libvirtd) groups, as recommended by the upstream README. Users that
        are not declared elsewhere in the configuration are ignored (with a
        warning).
      '';
    };

    cpuVendor = lib.mkOption {
      type = lib.types.enum [
        "intel"
        "amd"
      ];
      default = "intel";
      description = ''
        Host CPU vendor. Selects the upstream kvm.conf (Intel) or
        kvm_amd.conf (AMD) modprobe settings (ignore_msrs, nested, ...).
      '';
    };

    vmDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/osx-kvm";
      description = ''
        VM working directory holding mac_hdd_ng.img, BaseSystem.img, the
        writable OVMF_VARS NVRAM and a link to OpenCore. Prepared
        automatically; disk images are created by
        `osx-kvm-create-disk`/`osx-kvm fetch` or by `autoSetup`.
      '';
    };

    macosShortname = lib.mkOption {
      type = lib.types.str;
      default = "sonoma";
      description = ''
        macOS version passed to fetch-macOS-v2.py by `autoSetup`
        (high-sierra, mojave, catalina, big-sur, monterey, ventura, sonoma,
        sequoia, tahoe).
      '';
    };

    diskSize = lib.mkOption {
      type = lib.types.str;
      default = "256G";
      description = "Size of mac_hdd_ng.img created by `autoSetup`.";
    };

    autoSetup = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Run a one-shot service at boot that downloads the macOS recovery
        image (`--shortname macosShortname`), converts it with dmg2img and
        creates the qcow2 disk, if those files do not exist yet.
      '';
    };

    headlessService = {
      enable = lib.mkEnableOption ''
        a systemd service that boots the macOS VM headless. The VM gets no
        display of its own; expose one through `headlessService.vnc`
        (localhost-only by default) and optionally reach the guest over the
        network via `headlessService.sshForward` (off by default). The QEMU
        monitor is always available as a unix socket at
        /run/osx-kvm/monitor.sock
      '';

      vnc = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = ''
            Give the VM a VNC display. It binds to `address` only, which is
            localhost unless changed — nothing is exposed on other
            interfaces by default.
          '';
        };
        address = lib.mkOption {
          type = lib.types.str;
          default = "127.0.0.1";
          description = ''
            Address the VNC server binds to. Set to `0.0.0.0` to expose VNC
            on all interfaces — only do this deliberately, ideally together
            with `passwordAuth` and `openFirewall`.
          '';
        };
        port = lib.mkOption {
          type = lib.types.port;
          default = 5901;
          description = ''
            TCP port for the VNC server, passed to QEMU as an explicit port
            (`-vnc address::port`).
          '';
        };
        passwordAuth = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = ''
            Require a VNC password. Set it through the monitor socket:
            `change vnc password`.
          '';
        };
        openFirewall = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Open the firewall for this VNC server's port. Only takes effect
            while `headlessService` is enabled and `vnc.enable` is true; the
            bind address still governs actual exposure (a loopback bind is
            unreachable from outside anyway).
          '';
        };
      };

      sshForward = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Forward a host port to the guest's SSH port (22). Off by default
            (upstream creates this forward on every boot).
          '';
        };
        address = lib.mkOption {
          type = lib.types.str;
          default = "127.0.0.1";
          description = "Address the forwarded port binds to on the host.";
        };
        hostPort = lib.mkOption {
          type = lib.types.port;
          default = 2222;
          description = "Host port that forwards to guest SSH.";
        };
        openFirewall = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Open the firewall for the forwarded host port. Only takes effect
            while `headlessService` is enabled and `sshForward.enable` is
            true; the bind address still governs actual exposure.
          '';
        };
      };
    };

    libvirt = {
      enable = lib.mkEnableOption ''
        libvirt/virt-manager integration: enables virtualisation.libvirtd and
        installs an upstream macOS-libvirt-Catalina.xml with paths resolved
        to the VM directory as macos-libvirt.xml
      '';
    };

    passthroughRules = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Install the upstream vfio-kvm.rules udev rule (GPU passthrough).";
    };

    usbDeviceRules = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Install the upstream 98-sound-dongle.rules and 99-usb-disk.rules
        udev rules (0666 access for specific USB sound cards / disk
        adapters that the boot scripts can pass through).
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    warnings =
      lib.optionals (hs.enable && !cfg.autoSetup) [
        "virtualisation.osx-kvm: headlessService is enabled but autoSetup is not; make sure BaseSystem.img and mac_hdd_ng.img exist in ${cfg.vmDir}."
      ]
      ++ map
        (
          name:
          "virtualisation.osx-kvm: user '${name}' is not declared anywhere in the configuration; it will be listed as a kvm/input/libvirtd group member but has no account."
        )
        (lib.filter (name: !config.users.users ? ${name}) cfg.users)
      ++ lib.optionals (!hs.enable && hs.vnc.enable && hs.vnc.openFirewall) [
        "virtualisation.osx-kvm: headlessService.vnc.openFirewall is set but headlessService is disabled; no VNC firewall port will be opened."
      ]
      ++ lib.optionals (!hs.enable && hs.sshForward.enable && hs.sshForward.openFirewall) [
        "virtualisation.osx-kvm: headlessService.sshForward.openFirewall is set but headlessService is disabled; no SSH-forward firewall port will be opened."
      ];

    environment.systemPackages = [
      cfg.package
    ] ++ lib.optionals cfg.libvirt.enable [ pkgs.libvirt ];

    # Upstream kvm.conf / kvm_amd.conf, verbatim from the pinned checkout.
    boot.extraModprobeConfig = kvmConf;

    # The README's `echo 1 > /sys/module/kvm/parameters/ignore_msrs` runtime
    # tweak, in case the module was already loaded before modprobe config
    # applied.
    systemd.services.osx-kvm-kvm-tweaks = {
      description = "OSX-KVM KVM module tweaks (ignore_msrs)";
      wantedBy = [ "multi-user.target" ];
      after = [ "system-modules-load.service" ];
      path = [ pkgs.kmod ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        modprobe kvm 2>/dev/null || true
        if [ -d /sys/module/kvm/parameters ]; then
          echo 1 > /sys/module/kvm/parameters/ignore_msrs
          echo 0 > /sys/module/kvm/parameters/report_ignored_msrs
        fi
      '';
    };

    # Group membership via users.groups.<name>.members rather than
    # users.users.<name>.extraGroups: this option is disjoint from
    # users.users, so names that are not declared as users anywhere simply
    # end up (harmlessly) as group members instead of creating users — and
    # reading config.users.users here would self-recurse.
    users.groups = {
      kvm.members = cfg.users;
      input.members = cfg.users;
    } // lib.optionalAttrs cfg.libvirt.enable {
      libvirtd.members = cfg.users;
    };

    services.udev.extraRules =
      lib.optionalString cfg.passthroughRules
        (lib.readFile "${cfg.package}/share/osx-kvm/vfio-kvm.rules")
      + lib.optionalString cfg.usbDeviceRules (
        lib.readFile "${cfg.package}/share/osx-kvm/98-sound-dongle.rules"
        + lib.readFile "${cfg.package}/share/osx-kvm/99-usb-disk.rules"
      );

    virtualisation.libvirtd.enable = lib.mkIf cfg.libvirt.enable true;

    systemd.tmpfiles.rules = [
      "d ${cfg.vmDir} 0770 root kvm - -"
      "L+ ${cfg.vmDir}/OpenCore - - - - ${cfg.package}/share/osx-kvm/OpenCore"
      "C  ${cfg.vmDir}/OVMF_CODE_4M.fd 0444 root root - ${cfg.package}/share/osx-kvm/OVMF_CODE_4M.fd"
      "C  ${cfg.vmDir}/OVMF_VARS-1920x1080.fd 0644 root root - ${cfg.package}/share/osx-kvm/OVMF_VARS-1920x1080.fd"
      "C  ${cfg.vmDir}/OVMF_VARS-1024x768.fd 0644 root root - ${cfg.package}/share/osx-kvm/OVMF_VARS-1024x768.fd"
      "C  ${cfg.vmDir}/OVMF_VARS.fd 0644 root root - ${cfg.package}/share/osx-kvm/OVMF_VARS.fd"
      "L+ ${cfg.vmDir}/OVMF_CODE.fd - - - - ${cfg.vmDir}/OVMF_CODE_4M.fd"
    ] ++ lib.optionals cfg.libvirt.enable [
      "L+ ${cfg.vmDir}/macos-libvirt.xml - - - - ${libvirtXml}"
    ];

    systemd.services.osx-kvm-prepare = lib.mkIf cfg.autoSetup {
      description = "Fetch macOS recovery image and create OSX-KVM disk";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        WorkingDirectory = cfg.vmDir;
        UMask = "0007";
      };
      script = ''
        if [ ! -f BaseSystem.dmg ]; then
          "${cfg.package}/bin/osx-kvm-fetch-macos" --shortname "${cfg.macosShortname}"
        fi
        if [ ! -f BaseSystem.img ]; then
          "${cfg.package}/bin/osx-kvm-dmg2img"
        fi
        if [ ! -f mac_hdd_ng.img ]; then
          "${cfg.package}/bin/osx-kvm-create-disk" "${cfg.diskSize}"
        fi
      '';
    };

    systemd.services.osx-kvm-vm = lib.mkIf hs.enable {
      description = "macOS VM (OSX-KVM, headless)";
      wantedBy = [ "multi-user.target" ];
      after =
        [ "network.target" "osx-kvm-kvm-tweaks.service" ]
        ++ lib.optionals cfg.autoSetup [ "osx-kvm-prepare.service" ];
      wants = lib.optionals cfg.autoSetup [ "osx-kvm-prepare.service" ];
      # No surprises: VNC binds to hs.vnc.address (localhost by default) or
      # is disabled, and no SSH port forward exists unless explicitly
      # enabled.
      environment = {
        OSX_KVM_DIR = cfg.vmDir;
        OSX_KVM_MONITOR_MODE = "unix:/run/osx-kvm/monitor.sock,server,nowait";
        OSX_KVM_VNC =
          if !hs.vnc.enable then
            "none"
          else
            "${hs.vnc.address}::${toString hs.vnc.port}"
            + lib.optionalString hs.vnc.passwordAuth ",password=on";
      } // lib.optionalAttrs hs.sshForward.enable {
        OSX_KVM_SSH_FWD = "${hs.sshForward.address}:${toString hs.sshForward.hostPort}";
      };
      serviceConfig = {
        Type = "simple";
        ExecStart = "${cfg.package}/bin/osx-kvm-boot-headless";
        WorkingDirectory = cfg.vmDir;
        Restart = "on-failure";
        RuntimeDirectory = "osx-kvm";
        UMask = "0007";
      };
    };

    # Per-feature firewall switches: each port opens only if that feature is
    # enabled and its own openFirewall is set.
    networking.firewall.allowedTCPPorts = lib.mkIf hs.enable (
      lib.optionals (hs.vnc.enable && hs.vnc.openFirewall) [ hs.vnc.port ]
      ++ lib.optionals (hs.sshForward.enable && hs.sshForward.openFirewall) [ hs.sshForward.hostPort ]
    );
  };
}
