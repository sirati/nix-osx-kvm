{
  lib,
  stdenvNoCC,
  makeWrapper,
  python3,
  qemu_kvm,
  openssh,
  systemd,
  coreutils,
  memoryMax ? 10000000000,
  sliceName ? "osx-kvm-vms.slice",
}:

assert lib.assertMsg (builtins.isInt memoryMax && memoryMax > 0) "memoryMax must be a positive byte count";
assert lib.assertMsg (builtins.match "[A-Za-z0-9_.-]+\\.slice" sliceName != null) "sliceName must name a systemd slice";

stdenvNoCC.mkDerivation {
  pname = "osx-kvm-manager";
  version = "0.1.0";
  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [ ./manager.py ./test-manager.py ];
  };
  nativeBuildInputs = [ makeWrapper ];
  nativeCheckInputs = [ python3 qemu_kvm ];
  dontBuild = true;
  doCheck = true;
  checkPhase = ''
    runHook preCheck
    export PYTHONDONTWRITEBYTECODE=1
    export OSX_KVM_VM_TEST_TMPDIR="$TMPDIR"
    python3 test-manager.py
    runHook postCheck
  '';
  installPhase = ''
    runHook preInstall
    install -Dm444 manager.py "$out/libexec/osx-kvm/manager.py"
    makeWrapper ${python3}/bin/python3 "$out/bin/osx-kvm-manager" \
      --add-flags "$out/libexec/osx-kvm/manager.py" \
      --prefix PATH : ${lib.makeBinPath [ qemu_kvm openssh systemd coreutils ]} \
      --set-default OSX_KVM_MEMORY_MAX ${lib.escapeShellArg (toString memoryMax)} \
      --set-default OSX_KVM_VM_SLICE ${lib.escapeShellArg sliceName}
    runHook postInstall
  '';
  meta = {
    description = "Manage private macOS QEMU templates, overlays and capped user services";
    platforms = [ "x86_64-linux" ];
    mainProgram = "osx-kvm-manager";
  };
}
