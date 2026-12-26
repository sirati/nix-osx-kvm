# Packages kholia/OSX-KVM (macOS on QEMU/KVM) for Nix.
#
# Two derivations:
#
#   * osx-kvm-unwrapped: the pinned upstream tree, with the boot scripts
#     minimally patched so that
#       - REPO_PATH / OVMF_DIR can be redirected with OSX_KVM_DIR, keeping
#         the VM directory (disk images, writable NVRAM) separate from the
#         read-only store copy,
#       - the QEMU monitor can be moved off stdio with
#         OSX_KVM_MONITOR_MODE (needed to run the VM as a systemd service),
#         and
#       - network exposure is opt-in ("no surprises"): the upstream VNC
#         binds (0.0.0.0:590x) become OSX_KVM_VNC (default
#         127.0.0.1::5901,password=on; "none" disables VNC) and the upstream
#         SSH port forwards are removed unless OSX_KVM_SSH_FWD=<address:port>
#         is set;
#
#   * osx-kvm: wrappers around those scripts and the other upstream tools
#     that provide the required binaries (qemu, python3, dmg2img) and sane
#     defaults for the VM directory.
{
  lib,
  stdenv,
  symlinkJoin,
  writeShellScriptBin,
  fetchFromGitHub,
  coreutils,
  qemu_kvm,
  python3,
  dmg2img,
  kmod,
  procps,
  iproute2,
}:

let
  pins = import ./src.nix { inherit fetchFromGitHub; };
  src = pins.osx-kvm;

  version = "unstable-" + builtins.substring 0 7 src.rev;

  unwrapped = stdenv.mkDerivation {
    pname = "osx-kvm-unwrapped";
    inherit version src;

    # The upstream Makefile would try to download a macOS image; nothing to
    # build here.
    dontBuild = true;

    passthru.revision = src.rev;

    postPatch = ''
      # The OcBinaryData submodule is fetched separately and grafted in, so
      # that rebuilding OpenCore/OpenCore.qcow2 works.
      rm -rf resources/OcBinaryData
      mkdir resources/OcBinaryData
      cp -a ${pins.ocBinaryData}/. resources/OcBinaryData/

      # Upstream composes firmware paths as $REPO_PATH/$OVMF_DIR/..., so
      # REPO_PATH carries the (possibly absolute) VM directory and OVMF_DIR
      # stays relative. Everything else (OpenCore, BaseSystem.img,
      # mac_hdd_ng.img) is resolved relative to REPO_PATH as well.
      #
      # The -vnc/hostfwd patches implement "no surprises": VNC defaults to
      # localhost with password auth and no SSH port forward is created
      # unless OSX_KVM_SSH_FWD is set (upstream binds VNC to 0.0.0.0 and
      # forwards host port 2222 to guest SSH on every boot).
      for f in ${lib.concatStringsSep " " bootScripts}; do
        sed -i \
          -e 's|^REPO_PATH=.*|REPO_PATH="''${OSX_KVM_DIR:-.}"|' \
          -e 's|^OVMF_DIR=.*|OVMF_DIR="."|' \
          -e 's|^\( *\)-monitor stdio$|\1-monitor ''${OSX_KVM_MONITOR_MODE:-stdio}|' \
          -e 's|user,id=net0,hostfwd=tcp::[0-9]*-:22|user,id=net0"''${OSX_KVM_SSH_FWD:+,hostfwd=tcp:$OSX_KVM_SSH_FWD-:22}"|' \
          -e 's|-vnc 0\.0\.0\.0:1,password[=a-z]*|-vnc "''${OSX_KVM_VNC:-127.0.0.1::5901,password=on}"|' \
          "$f"
      done
    '';

    installPhase = ''
      runHook preInstall
      mkdir -p "$out/share/osx-kvm"
      cp -a . "$out/share/osx-kvm"
      runHook postInstall
    '';

    doInstallCheck = true;
    installCheckPhase = ''
      for f in ${lib.concatStringsSep " " bootScripts}; do
        test -e "$f"
        bash -n "$f"
        grep -q 'REPO_PATH="''${OSX_KVM_DIR:-.}"' "$f" \
          || { echo "missing OSX_KVM_DIR override in $f" >&2; exit 1; }
        grep -q '^OVMF_DIR="\."$' "$f" \
          || { echo "OVMF_DIR not relative in $f" >&2; exit 1; }
        # No hardcoded listeners may survive (ignoring comments): VNC binds
        # and SSH port forwards must go through OSX_KVM_VNC / OSX_KVM_SSH_FWD.
        if grep -vE '^[[:space:]]*#' "$f" | grep -qE '0\.0\.0\.0:1|hostfwd=tcp::'; then
          echo "hardcoded network listener left in $f" >&2
          exit 1
        fi
      done
      grep -q 'OSX_KVM_MONITOR_MODE' OpenCore-Boot.sh \
        || { echo "missing monitor-mode override in OpenCore-Boot.sh" >&2; exit 1; }
      grep -q 'OSX_KVM_VNC' boot-macOS-headless.sh \
        || { echo "missing VNC override in boot-macOS-headless.sh" >&2; exit 1; }
      grep -q 'OSX_KVM_VNC' boot-passthrough.sh \
        || { echo "missing VNC override in boot-passthrough.sh" >&2; exit 1; }
      grep -q 'OSX_KVM_SSH_FWD' boot-macOS-headless.sh \
        || { echo "missing SSH-forward override in boot-macOS-headless.sh" >&2; exit 1; }
      # Defaults must be safe: VNC on localhost only.
      grep -q '127.0.0.1::5901,password=on' boot-macOS-headless.sh \
        || { echo "VNC default is not localhost-restricted" >&2; exit 1; }
      # Verify the path composition: REPO_PATH/OVMF_DIR must resolve inside
      # the VM directory for an absolute OSX_KVM_DIR.
      tmp=$(mktemp -d)
      sed -n -e 's/^\(REPO_PATH=.*\)/\1/p' -e 's/^\(OVMF_DIR=.*\)/\1/p' \
        OpenCore-Boot.sh > "$tmp/vars.sh"
      OSX_KVM_DIR="$tmp" bash -c \
        'source "$1/vars.sh"; test "$REPO_PATH/$OVMF_DIR/OVMF_CODE_4M.fd" = "$1/./OVMF_CODE_4M.fd"' \
        bash "$tmp" \
        || { echo "path composition check failed" >&2; rm -rf "$tmp"; exit 1; }
      rm -rf "$tmp"
      echo "install check passed"
    '';

    meta = {
      description = "kholia/OSX-KVM source tree with Nix-friendliness patches (scripts)";
      platforms = lib.platforms.linux;
    };
  };

  share = "${unwrapped}/share/osx-kvm";

  # Boot scripts that receive the OSX_KVM_DIR / monitor-mode patches.
  bootScripts = [
    "OpenCore-Boot.sh"
    "boot-macOS-headless.sh"
    "OpenCore-Boot-CD.sh"
    "boot-passthrough.sh"
    "boot-passthrough-windows.sh"
    "boot-windows.sh"
    "boot-linux-for-debugging.sh"
    "customized/boot-macOS-headless.sh"
  ];

  # Tools the wrapped scripts need at runtime.
  binPath = lib.makeBinPath [
    coreutils
    qemu_kvm
    python3
    dmg2img
  ];

  # Common wrapper prologue.
  preamble = ''
    export PATH="${binPath}:''$PATH"
  '';

  # Wrapper for an upstream boot script: prepare the VM directory, then exec
  # the script inside it.
  mkBoot =
    name: script:
    writeShellScriptBin name ''
      ${preamble}
      set -euo pipefail
      dir="''${OSX_KVM_DIR:-$PWD}"
      export OSX_KVM_DIR="$dir"
      "${osxKvmSetupBin}/bin/osx-kvm-vm-setup" --quiet "$dir"
      cd "$dir"
      exec bash "${share}/${script}" "$@"
    '';

  osxKvmSetupBin = writeShellScriptBin "osx-kvm-vm-setup" ''
    ${preamble}
    set -euo pipefail
    quiet=0
    if [ "''${1:-}" = "--quiet" ]; then quiet=1; shift; fi
    dir="''${1:-''${OSX_KVM_DIR:-$PWD}}"
    mkdir -p "$dir"
    share="${share}"

    # The OpenCore boot image is opened with snapshot=on, so a symlink into
    # the read-only store is fine (and updates with the package).
    ln -sfnT "$share/OpenCore" "$dir/OpenCore"

    # UEFI firmware. OVMF_CODE is only ever read by QEMU, so refresh it on
    # every setup; OVMF_VARS holds the guest NVRAM and is written by QEMU, so
    # it must be a real file and is created once.
    install -m 0444 "$share/OVMF_CODE_4M.fd" "$dir/OVMF_CODE_4M.fd"
    for vars in OVMF_VARS-1920x1080.fd OVMF_VARS-1024x768.fd OVMF_VARS.fd; do
      if [ ! -e "$dir/$vars" ]; then
        install -m 0644 "$share/$vars" "$dir/$vars"
        if [ "$quiet" != 1 ]; then echo "osx-kvm-vm-setup: created $dir/$vars"; fi
      fi
    done

    # Some upstream scripts reference OVMF_CODE.fd, which this checkout does
    # not ship; the 4 MB variant it does ship is the same firmware build, so
    # link that name to it.
    ln -sfnT OVMF_CODE_4M.fd "$dir/OVMF_CODE.fd"

    if [ "$quiet" != 1 ]; then
      echo "osx-kvm-vm-setup: VM directory ready at $dir"
      echo "next: osx-kvm fetch --shortname sonoma   # then convert, disk, boot"
    fi
  '';

  osxKvmFetchBin = writeShellScriptBin "osx-kvm-fetch-macos" ''
    ${preamble}
    set -euo pipefail
    dir="''${OSX_KVM_DIR:-$PWD}"
    cd "$dir"
    exec python3 "${share}/fetch-macOS-v2.py" "$@"
  '';

  osxKvmDmg2ImgBin = writeShellScriptBin "osx-kvm-dmg2img" ''
    ${preamble}
    set -euo pipefail
    dir="''${OSX_KVM_DIR:-$PWD}"
    cd "$dir"
    if [ ! -f BaseSystem.dmg ]; then
      echo "error: $dir/BaseSystem.dmg not found; run osx-kvm-fetch-macos first" >&2
      exit 1
    fi
    if [ -e BaseSystem.img ]; then
      echo "error: $dir/BaseSystem.img already exists; delete it first to re-convert" >&2
      exit 1
    fi
    exec dmg2img -i BaseSystem.dmg BaseSystem.img
  '';

  osxKvmCreateDiskBin = writeShellScriptBin "osx-kvm-create-disk" ''
    ${preamble}
    set -euo pipefail
    size="''${1:-256G}"
    dir="''${OSX_KVM_DIR:-$PWD}"
    cd "$dir"
    if [ -e mac_hdd_ng.img ] && [ "''${FORCE:-}" != 1 ]; then
      echo "error: $dir/mac_hdd_ng.img already exists; set FORCE=1 to overwrite" >&2
      exit 1
    fi
    exec qemu-img create -f qcow2 mac_hdd_ng.img "$size"
  '';

  osxKvmDiagnosticsBin = writeShellScriptBin "osx-kvm-diagnostics" ''
    export PATH="${lib.makeBinPath [
      kmod
      procps
      iproute2
      coreutils
    ]}:''$PATH"
    exec bash "${share}/run-diagnostics.sh" "$@"
  '';

  osxKvmLibvirtXmlBin = writeShellScriptBin "osx-kvm-libvirt-xml" ''
    ${preamble}
    set -euo pipefail
    dir="''${1:-''${OSX_KVM_DIR:-$PWD}}"
    python3 - "${share}/macOS-libvirt-Catalina.xml" "$dir/macos-libvirt.xml" "$dir" <<'PY'
import pathlib
import sys

src, dst, target = sys.argv[1:4]
text = pathlib.Path(src).read_text(encoding="utf-8")
pathlib.Path(dst).write_text(text.replace("/home/CHANGEME/OSX-KVM", target), encoding="utf-8")
PY
    echo "wrote $dir/macos-libvirt.xml (paths point at $dir)"
  '';

  osxKvmLibvirtDefineBin = writeShellScriptBin "osx-kvm-libvirt-define" ''
    ${preamble}
    set -euo pipefail
    dir="''${OSX_KVM_DIR:-$PWD}"
    "${osxKvmLibvirtXmlBin}/bin/osx-kvm-libvirt-xml" "$dir"
    exec virsh define "$dir/macos-libvirt.xml"
  '';

  # The top-level dispatcher: `osx-kvm <command>`.
  osxKvmDispatcher = writeShellScriptBin "osx-kvm" ''
    ${preamble}
    set -euo pipefail
    cmd="''${1:-help}"
    if [ "$#" -gt 0 ]; then shift; fi
    case "$cmd" in
      setup) exec "${osxKvmSetupBin}/bin/osx-kvm-vm-setup" "$@" ;;
      fetch) exec "${osxKvmFetchBin}/bin/osx-kvm-fetch-macos" "$@" ;;
      convert|dmg2img) exec "${osxKvmDmg2ImgBin}/bin/osx-kvm-dmg2img" "$@" ;;
      disk|create-disk) exec "${osxKvmCreateDiskBin}/bin/osx-kvm-create-disk" "$@" ;;
      boot|install) exec "${mkBoot "osx-kvm-boot" "OpenCore-Boot.sh"}/bin/osx-kvm-boot" "$@" ;;
      headless) exec "${mkBoot "osx-kvm-boot-headless" "boot-macOS-headless.sh"}/bin/osx-kvm-boot-headless" "$@" ;;
      cd) exec "${mkBoot "osx-kvm-boot-cd" "OpenCore-Boot-CD.sh"}/bin/osx-kvm-boot-cd" "$@" ;;
      passthrough) exec "${mkBoot "osx-kvm-boot-passthrough" "boot-passthrough.sh"}/bin/osx-kvm-boot-passthrough" "$@" ;;
      passthrough-windows) exec "${mkBoot "osx-kvm-boot-passthrough-windows" "boot-passthrough-windows.sh"}/bin/osx-kvm-boot-passthrough-windows" "$@" ;;
      windows) exec "${mkBoot "osx-kvm-boot-windows" "boot-windows.sh"}/bin/osx-kvm-boot-windows" "$@" ;;
      linux-debug) exec "${mkBoot "osx-kvm-boot-linux-debug" "boot-linux-for-debugging.sh"}/bin/osx-kvm-boot-linux-debug" "$@" ;;
      diagnostics) exec "${osxKvmDiagnosticsBin}/bin/osx-kvm-diagnostics" "$@" ;;
      libvirt-xml) exec "${osxKvmLibvirtXmlBin}/bin/osx-kvm-libvirt-xml" "$@" ;;
      libvirt-define) exec "${osxKvmLibvirtDefineBin}/bin/osx-kvm-libvirt-define" "$@" ;;
      help|*)
        if [ "$cmd" != help ]; then echo "unknown command: $cmd" >&2; fi
        cat <<'EOF'
osx-kvm <command> [args...]

macOS on QEMU/KVM (kholia/OSX-KVM), packaged for Nix.

The VM directory holds disk images and writable NVRAM; it defaults to the
current working directory and can be overridden with OSX_KVM_DIR=<dir>.

commands:
  setup                initialise the VM directory (firmware + OpenCore)
  fetch [args...]      download macOS recovery (fetch-macOS-v2.py,
                       e.g. --shortname sonoma)
  convert              convert BaseSystem.dmg to BaseSystem.img (dmg2img)
  disk [SIZE]          create mac_hdd_ng.img (default 256G)
  boot                 boot the VM (install and daily use; interactive)
  headless             boot headless (VNC bound to localhost by default,
                       password required; no port forwards)
  cd                   boot from an ISO (OpenCore-Boot-CD.sh)
  passthrough          boot with the upstream GPU passthrough config
  passthrough-windows  boot Windows with the upstream passthrough config
  windows              boot Windows
  linux-debug          boot Linux (upstream kernel-debugging config)
  diagnostics          run upstream run-diagnostics.sh
  libvirt-xml          write macos-libvirt.xml into the VM directory
  libvirt-define       define the VM in libvirt (virsh define)

environment (no surprises: nothing listens beyond localhost and no port
forwards are created unless you ask for them):
  OSX_KVM_DIR=<dir>        VM directory (default: the current directory)
  OSX_KVM_VNC=<spec>       QEMU -vnc spec for headless/passthrough boots
                           (default: 127.0.0.1::5901,password=on — localhost,
                           port 5901; "none" disables VNC; use ::port for an
                           explicit port, e.g. 0.0.0.0::5902)
  OSX_KVM_SSH_FWD=<a:p>    forward host address:port to guest SSH (22), e.g.
                           127.0.0.1:2222; unset by default (upstream
                           forwards port 2222 on every boot)
  OSX_KVM_MONITOR_MODE=<m> QEMU monitor location (default: stdio)

typical first run:
  mkdir ~/macos-vm && cd ~/macos-vm
  osx-kvm setup
  osx-kvm fetch --shortname sonoma
  osx-kvm convert
  osx-kvm disk 256G
  osx-kvm boot
EOF
        ;;
    esac
  '';

  wrappers = [
    osxKvmSetupBin
    osxKvmFetchBin
    osxKvmDmg2ImgBin
    osxKvmCreateDiskBin
    osxKvmDiagnosticsBin
    osxKvmLibvirtXmlBin
    osxKvmLibvirtDefineBin
    (mkBoot "osx-kvm-boot" "OpenCore-Boot.sh")
    (mkBoot "osx-kvm-boot-headless" "boot-macOS-headless.sh")
    (mkBoot "osx-kvm-boot-cd" "OpenCore-Boot-CD.sh")
    (mkBoot "osx-kvm-boot-passthrough" "boot-passthrough.sh")
    (mkBoot "osx-kvm-boot-passthrough-windows" "boot-passthrough-windows.sh")
    (mkBoot "osx-kvm-boot-windows" "boot-windows.sh")
    (mkBoot "osx-kvm-boot-linux-debug" "boot-linux-for-debugging.sh")
    osxKvmDispatcher
  ];
in
symlinkJoin {
  name = "osx-kvm-${version}";
  paths = [ unwrapped ] ++ wrappers;

  passthru = {
    inherit version;
    revision = src.rev;
    osxKvmSrc = src;
    ocBinaryDataSrc = pins.ocBinaryData;
    unwrapped = unwrapped;
  };

  meta = with lib; {
    description = "macOS on QEMU/KVM (kholia/OSX-KVM), pinned and packaged for Nix";
    longDescription = ''
      Wrappers and patched scripts around kholia/OSX-KVM, pinned to a fixed
      upstream revision. Covers the upstream install flow: fetch a macOS
      recovery image, convert it with dmg2img, create the qcow2 disk and boot
      via OpenCore with QEMU/KVM.
    '';
    platforms = platforms.linux;
    mainProgram = "osx-kvm";
  };
}
