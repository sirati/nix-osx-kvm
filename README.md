# nix-osx-kvm

Nix packaging and NixOS configuration for [kholia/OSX-KVM](https://github.com/kholia/OSX-KVM)
(macOS on QEMU/KVM, no Mac hardware required).

The upstream checkout is **pinned by revision and NAR hash** (`pkgs/osx-kvm/src.nix`), so
builds are reproducible and tamper-evident. Everything the upstream README can set up on
the host today is covered by Nix expressions: kernel module settings, the `ignore_msrs`
tweak, user groups, udev rules, libvirt integration, a ready-to-use VM directory, and an
optional headless VM service.

## Layout

```
flake.nix                 packages, apps, devShell, NixOS module, checks
pkgs/osx-kvm/src.nix      the pin: upstream rev + hash, plus the OcBinaryData submodule rev
pkgs/osx-kvm/default.nix  the package (patched scripts + wrappers)
nixos/osx-kvm.nix         the NixOS module
pkgs/vm-manager/         Python template/instance manager and synthetic tests
nixos/vm-manager.nix     optional capped user-session manager configuration
```

The `resources/OcBinaryData` git submodule is pinned separately (it is needed to rebuild
`OpenCore/OpenCore.qcow2`) and grafted into the tree at build time; fetching plain GitHub
tarballs is much more reliable than cloning submodules inside a Nix fixed-output
derivation.

## Quick start (any Linux with Nix)

```sh
mkdir ~/macos-vm && cd ~/macos-vm
nix run /path/to/this/flake -- setup    # firmware + OpenCore into the VM directory
nix run /path/to/this/flake -- fetch --shortname sonoma   # download recovery (~700 MB)
nix run /path/to/this/flake -- convert  # dmg2img BaseSystem.dmg -> BaseSystem.img
nix run /path/to/this/flake -- disk 256G  # create mac_hdd_ng.img
nix run /path/to/this/flake -- boot     # install & daily use (interactive)
```

Or install the package once (`nix profile install .#osx-kvm`, or via the provided
overlay) and use the short forms: `osx-kvm setup`, `osx-kvm fetch --shortname sonoma`, …

### Commands

| command | purpose |
|---|---|
| `setup` | initialise the VM directory (OVMF firmware copies, writable NVRAM, OpenCore link) |
| `fetch [args…]` | upstream `fetch-macOS-v2.py` (`--shortname high-sierra…tahoe`) |
| `convert` | `dmg2img -i BaseSystem.dmg BaseSystem.img` |
| `disk [SIZE]` | `qemu-img create -f qcow2 mac_hdd_ng.img` (default 256G, refuses to overwrite) |
| `boot` | `OpenCore-Boot.sh` — install and daily use |
| `headless` | `boot-macOS-headless.sh` — VNC on 127.0.0.1:5901 (password required), no port forwards |
| `cd`, `passthrough`, `passthrough-windows`, `windows`, `linux-debug` | the remaining upstream boot scripts |
| `diagnostics` | upstream `run-diagnostics.sh` |
| `libvirt-xml` / `libvirt-define` | write / `virsh define` the upstream libvirt XML with paths resolved |

The **VM directory** holds everything mutable (disk images, recovery image, writable
NVRAM) and defaults to the current working directory; override with `OSX_KVM_DIR=/path`.
The read-only upstream tree (scripts, OpenCore, firmware) stays in the Nix store.

### Managed templates and instances

`nix run .#manager -- --help` runs the Python manager with QEMU, OpenSSH and
systemd tools supplied by Nix. `nix build .#osx-kvm-manager` builds and tests
that package. The existing default application and boot commands remain available.

The manager imports a cleanly stopped, prepared installation as an immutable
template, creates copy-on-write instances with distinct ports/MACs/UUIDs, and
supports start, SSH shutdown, snapshot, reset, recovery and disk-chain checks.
Its runtime store defaults to `$XDG_DATA_HOME/osx-kvm`, or
`~/.local/share/osx-kvm`. Set `OSX_KVM_VM_ROOT` or pass `--root` to use a
different store. Templates, overlays, firmware state and guest SSH credentials
stay in that private runtime directory. No VM disk images are stored in Git
or included in the manager package.

On NixOS, enable its user-session memory slice and package with:

```nix
virtualisation.osx-kvm.manager = {
  enable = true;
  memoryMax = 10000000000;
};
```

This option is available through `nixosModules.default`, or the standalone
`nixosModules.vm-manager`. Each VM runs as a foreground process in a user
service under `osx-kvm-vms.slice`. The shared memory cap includes overhead;
swap is disabled. Launch refuses a missing or mismatched slice. No NixOS
configuration is switched by running the CLI.

For an existing prepared installation:

```sh
nix run .#manager -- --root /path/to/private-store import /path/to/prepared-vm clean --clean-shutdown
nix run .#manager -- --root /path/to/private-store clone test --template clean
nix run .#manager -- --root /path/to/private-store start test
nix run .#manager -- --root /path/to/private-store stop test
```

Import moves the stopped `mac_hdd_ng.img` into the store, so source and store
must be on the same filesystem. It also requires writable NVRAM input,
`OVMF_CODE_4M.fd`, a guest-access `credentials.json` naming the SSH user,
`id_ed25519` and `id_ed25519.pub`, and an OpenCore image under
`OpenCore/OpenCore.qcow2`. The older `helpers/OpenCore-debug.qcow2` layout
is also accepted. These private inputs are prepared outside this repository;
the manager does not install macOS or configure guest login automatically.

`snapshot` and `reset` require a clean shutdown and refuse open disks.
Interrupted disk/NVRAM transitions retain a recovery journal. Tests exercise
these operations using small synthetic qcow2 files; they never boot a macOS
guest or use existing VM images.

### Network exposure is opt-in (no surprises)

Upstream binds VNC to `0.0.0.0:5901` in its headless/passthrough scripts and forwards
host port 2222 to guest SSH on *every* boot. This package does neither unless you ask:

| env var | default | effect |
|---|---|---|
| `OSX_KVM_DIR` | current directory | VM directory (images, writable NVRAM) |
| `OSX_KVM_VNC` | `127.0.0.1::5901,password=on` | QEMU `-vnc` spec for headless/passthrough boots; `none` disables VNC; `address::port` sets the port explicitly, e.g. `0.0.0.0::5902` to expose it |
| `OSX_KVM_SSH_FWD` | *unset* (no forward) | `address:port` forwarded to guest SSH (22), e.g. `127.0.0.1:2222` |
| `OSX_KVM_MONITOR_MODE` | `stdio` | QEMU monitor location (e.g. a unix socket for service use) |

On NixOS the module puts users into the `kvm` group for you; on other distros add
yourself to `kvm`/`input` (`libvirtd` for libvirt) and re-login, as upstream requires.

## NixOS module

```nix
# flake.nix
{
  inputs.nix-osx-kvm.url = "github:<you>/nix-osx-kvm";  # or any local path / git+file:// URL

  outputs = { self, nixpkgs, nix-osx-kvm }: {
    nixosConfigurations.myhost = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [ ./configuration.nix nix-osx-kvm.nixosModules.default ];
    };
  };
}
```

```nix
# configuration.nix — every host-side step from the upstream README, declaratively
virtualisation.osx-kvm = {
  enable = true;
  users = [ "alice" ];       # kvm, input (+ libvirtd) groups
  cpuVendor = "intel";       # or "amd" — picks kvm.conf / kvm_amd.conf
  vmDir = "/var/lib/osx-kvm";

  # optional one-shot boot-time setup: fetch recovery, dmg2img, create disk
  autoSetup = true;
  macosShortname = "sonoma";
  diskSize = "256G";

  # optional headless VM as a systemd service — VNC and SSH are opt-in
  headlessService.enable = true;
  # headlessService.vnc.address = "0.0.0.0";        # default 127.0.0.1 (localhost only)
  # headlessService.vnc.openFirewall = true;        # firewall hole for this VNC port
  # headlessService.sshForward.enable = true;       # default off; binds 127.0.0.1:2222
  # headlessService.sshForward.openFirewall = true; # firewall hole for the forwarded port

  # optional upstream integrations
  libvirt.enable = true;     # virtualisation.libvirtd + resolved XML in the VM dir
  passthroughRules = true;   # vfio-kvm.rules
  usbDeviceRules = true;     # USB sound-dongle / USB-disk rules
};
```

What the module maps to upstream:

| upstream step | NixOS equivalent |
|---|---|
| copy `kvm.conf` / `kvm_amd.conf` to `/etc/modprobe.d/` | `boot.extraModprobeConfig` (read from the pinned checkout) |
| `echo 1 > /sys/module/kvm/parameters/ignore_msrs` | `osx-kvm-kvm-tweaks.service` |
| add user to `kvm`, `libvirt`, `input` | `users.groups.{kvm,input,libvirtd}.members` |
| `vfio-kvm.rules`, USB rules | `services.udev.extraRules` |
| `virt-manager` / libvirt flow | `virtualisation.libvirtd` + `macos-libvirt.xml` in the VM dir |
| working-directory setup | tmpfiles rules create the VM dir, firmware copies and the OpenCore link |
| VNC on `0.0.0.0` / SSH forward 2222 | opt-in via `headlessService.vnc` / `headlessService.sshForward` — localhost-bound, off by default |

With `headlessService.enable`, the monitor is available at
`/run/osx-kvm/monitor.sock` — set the VNC password with:

```sh
nix shell nixpkgs#socat -c socat - UNIX-CONNECT:/run/osx-kvm/monitor.sock <<< 'change vnc password'
```

The first macOS install still needs the interactive Disk Utility partition (APFS) inside
the VM — see the [upstream README](https://github.com/kholia/OSX-KVM#readme) for the
in-guest steps, passthrough notes, and `notes.md` tweaks.

## Updating the pin

```sh
nix run .#update-osx-kvm   # resolves upstream HEAD + submodule rev, rewrites src.nix
nix build                  # verify
```

## Development

`nix develop` provides the wrappers plus `guestfish` (libguestfs) to rebuild
`OpenCore/OpenCore.qcow2` via the upstream `opencore-image-ng.sh`, `jq`,
`nix-prefetch-git` and `socat`.

To tweak VM parameters the upstream scripts hard-code (`ALLOCATED_RAM`, `CPU_CORES`, the
`-cpu` line, `MY_OPTIONS`, …), override the derivation:

```nix
osx-kvm.overrideAttrs (old: {
  postPatch = (old.postPatch or "") + ''
    sed -i 's/ALLOCATED_RAM="4096"/ALLOCATED_RAM="8192"/' OpenCore-Boot.sh
  '';
})
```

## Checks

`nix flake check` builds the package and runs: script syntax/patch assertions plus a
path-composition check, a sandboxed smoke test of the wrapper flow (no KVM needed), and a
full evaluation of the NixOS module with every option enabled.

## Notes

* Requires a CPU with VT-x/AMD-V; SSE4.1 (macOS Sierra+) and AVX2 (Ventura+) per upstream.
* No GPU acceleration — `vmware-svga` only. Passthrough setups exist upstream.
* `OVMF_CODE.fd` (referenced by several upstream scripts but not shipped by this
  checkout) is provided as a link to the shipped `OVMF_CODE_4M.fd` build.
* macOS is proprietary; running it on non-Apple hardware is between you and the Apple
  EULA. The upstream README discusses the OSK string and legality questions — assess them
  yourself.
