#!/usr/bin/env python3
"""Exercise the real qcow2 clone/snapshot/reset paths using small synthetic disks."""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
sys.dont_write_bytecode = True
from unittest import mock

SOURCE = Path(__file__).resolve().with_name("manager.py")


class VmTemplates(unittest.TestCase):
    def setUp(self):
        parent = os.environ.get("OSX_KVM_VM_TEST_TMPDIR")
        self.temp = tempfile.TemporaryDirectory(prefix="template-test-", dir=parent)
        self.path = Path(self.temp.name)
        self.root = self.path / "store"
        self.legacy = self.path / "legacy"
        (self.legacy / "helpers").mkdir(parents=True)
        subprocess.run(["qemu-img", "create", "-f", "qcow2", str(self.legacy / "mac_hdd_ng.img"), "16M"], check=True, capture_output=True)
        subprocess.run(["qemu-img", "create", "-f", "qcow2", str(self.legacy / "helpers/OpenCore-debug.qcow2"), "1M"], check=True, capture_output=True)
        for file in ["OVMF_VARS-1920x1080.fd", "OVMF_CODE_4M.fd", "id_ed25519", "id_ed25519.pub"]:
            (self.legacy / file).write_bytes(b"private-test-file")
        (self.legacy / "credentials.json").write_text('{"user":"c3r"}')
        self.cli("import", str(self.legacy), "clean", "--clean-shutdown")

    def tearDown(self):
        self.temp.cleanup()

    def cli(self, *args, success=True):
        result = subprocess.run([sys.executable, str(SOURCE), "--root", str(self.root), *args], capture_output=True, text=True)
        if success:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def io(self, disk, command):
        result = subprocess.run(["qemu-io", *(["-r"] if command.startswith("read ") else []), "-f", "qcow2", "-c", command, str(disk)], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_clone_is_small_and_private(self):
        self.cli("clone", "one", "--template", "clean")
        self.cli("clone", "two", "--template", "clean")
        first = self.root / "instances/one"
        second = self.root / "instances/two"
        a = json.loads((first / "instance.json").read_text())
        b = json.loads((second / "instance.json").read_text())
        for field in ("ssh_port", "vnc_port", "mac", "uuid"):
            self.assertNotEqual(a[field], b[field])
        self.assertLess((first / "disk.qcow2").stat().st_blocks * 512, 2 * 1024 * 1024)
        self.io(first / "disk.qcow2", "write -P 0x5a 0 512")
        self.io(second / "disk.qcow2", "read -P 0 0 512")
        self.io(self.root / "templates/clean/disk.qcow2", "read -P 0 0 512")
        (first / "OVMF_VARS.fd").write_bytes(b"changed")
        self.assertEqual((second / "OVMF_VARS.fd").read_bytes(), b"private-test-file")
        self.cli("verify", "one")

    def test_import_accepts_the_standard_osx_kvm_opencore_layout(self):
        # setUp imported its first synthetic disk. Prepare a second one,
        # using the directory layout produced by osx-kvm-vm-setup.
        subprocess.run(["qemu-img", "create", "-f", "qcow2", str(self.legacy / "mac_hdd_ng.img"), "16M"], check=True, capture_output=True)
        (self.legacy / "OpenCore").mkdir()
        boot = self.legacy / "OpenCore/OpenCore.qcow2"
        subprocess.run(["qemu-img", "create", "-f", "qcow2", str(boot), "1M"], check=True, capture_output=True)
        self.io(boot, "write -P 0x5a 0 512")
        second = self.path / "standard-store"
        result = subprocess.run([sys.executable, str(SOURCE), "--root", str(second), "import", str(self.legacy), "standard", "--clean-shutdown"], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.io(second / "support/OpenCore.qcow2", "read -P 0x5a 0 512")
        self.assertTrue(boot.exists(), "the source boot image stays intact")

    def test_named_snapshot_and_reset_preserve_prior_state(self):
        self.cli("clone", "one", "--template", "clean")
        disk = self.root / "instances/one/disk.qcow2"
        self.io(disk, "write -P 0x11 0 512")
        self.cli("snapshot", "one", "prepared")
        self.io(disk, "write -P 0x22 0 512")
        nvram = disk.with_name("OVMF_VARS.fd")
        nvram.write_bytes(b"writable-firmware")
        self.cli("reset", "one", "--to", "prepared")
        self.io(disk, "read -P 0x11 0 512")
        self.assertEqual(nvram.read_bytes(), b"private-test-file")
        archives = list(disk.parent.glob("history/*/disk.qcow2"))
        self.assertEqual(len(archives), 1)
        self.io(archives[0], "read -P 0x22 0 512")
        self.assertEqual(archives[0].with_name("OVMF_VARS.fd").read_bytes(), b"writable-firmware")
        self.cli("clone", "two", "--template", "prepared")
        self.io(self.root / "instances/two/disk.qcow2", "read -P 0x11 0 512")
        self.cli("verify")
        self.cli("verify", "one")

    def test_interrupted_reset_recovers_disk_and_nvram_together(self):
        spec = importlib.util.spec_from_file_location("macvm", SOURCE)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        real_rename = module.os.rename
        for phase in range(1, 5):
            with self.subTest(rename=phase):
                name = f"phase{phase}"
                self.cli("clone", name, "--template", "clean")
                disk = self.root / "instances" / name / "disk.qcow2"
                self.io(disk, "write -P 0x33 0 512")
                disk.with_name("OVMF_VARS.fd").write_bytes(b"old-firmware")
                count = [0]
                def interrupted(source, target):
                    real_rename(source, target)
                    count[0] += 1
                    if count[0] == phase:
                        raise OSError("simulated interruption")
                with mock.patch.object(module.os, "rename", interrupted):
                    with self.assertRaisesRegex(OSError, "simulated interruption"):
                        module.Store(self.root).reset(name, "clean")
                self.assertTrue(disk.with_name("reset-pending.json").exists())
                self.cli("recover", name)
                self.assertFalse(disk.with_name("reset-pending.json").exists())
                self.io(disk, "read -P 0 0 512")
                self.assertEqual(disk.with_name("OVMF_VARS.fd").read_bytes(), b"private-test-file")
                old = next(disk.parent.glob("history/*/disk.qcow2"))
                self.io(old, "read -P 0x33 0 512")
                self.assertEqual(old.with_name("OVMF_VARS.fd").read_bytes(), b"old-firmware")
                self.cli("verify", name)

    def test_reset_error_after_journal_commit_keeps_recovery_files(self):
        spec = importlib.util.spec_from_file_location("macvm", SOURCE)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        self.cli("clone", "journal", "--template", "clean")
        disk = self.root / "instances/journal/disk.qcow2"
        self.io(disk, "write -P 0x44 0 512")
        real_write = module.write
        def interrupted(path, value):
            real_write(path, value)
            if Path(path).name == "reset-pending.json":
                raise OSError("interrupted after journal commit")
        with mock.patch.object(module, "write", interrupted):
            with self.assertRaisesRegex(OSError, "journal commit"):
                module.Store(self.root).reset("journal", "clean")
        self.assertTrue(disk.with_name("disk.next.qcow2").exists())
        self.cli("recover", "journal")
        self.io(disk, "read -P 0 0 512")
        old = next(disk.parent.glob("history/*/disk.qcow2"))
        self.io(old, "read -P 0x44 0 512")

    def test_snapshot_recovers_all_commit_boundaries_without_manifest_rollback(self):
        spec = importlib.util.spec_from_file_location("macvm", SOURCE)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        phases = ("journal", "rename", "overlay", "template", "instance", "clean")
        for phase in phases:
            with self.subTest(phase=phase):
                name, template = "snap-" + phase, "saved-" + phase
                self.cli("clone", name, "--template", "clean")
                self.cli("configure", name, "--audio", "usb-null")
                path = self.root / "instances" / name
                self.io(path / "disk.qcow2", "write -P 0x55 0 512")
                (path / "OVMF_VARS.fd").write_bytes(b"snapshot-firmware")
                real_write, real_rename, real_overlay = module.write, module.os.rename, module.Store.overlay
                def interrupted_write(file, value):
                    real_write(file, value)
                    filename = Path(file).name
                    target = {"journal": "snapshot-pending.json", "template": "template.json", "instance": "instance.json", "clean": "clean-shutdown.json"}.get(phase)
                    if filename == target:
                        raise OSError("snapshot interruption")
                def interrupted_rename(source, target):
                    real_rename(source, target)
                    if phase == "rename" and Path(target) == self.root / "templates" / template / "disk.qcow2":
                        raise OSError("snapshot interruption")
                def interrupted_overlay(store, target, base):
                    real_overlay(store, target, base)
                    if phase == "overlay":
                        raise OSError("snapshot interruption")
                with mock.patch.object(module, "write", interrupted_write), mock.patch.object(module.os, "rename", interrupted_rename), mock.patch.object(module.Store, "overlay", interrupted_overlay):
                    with self.assertRaisesRegex(OSError, "snapshot interruption"):
                        module.Store(self.root).snapshot(name, template)
                self.assertTrue((path / "snapshot-pending.json").exists())
                self.cli("recover", name)
                self.assertFalse((path / "snapshot-pending.json").exists())
                self.assertEqual(json.loads((path / "instance.json").read_text())["template"], template)
                self.assertEqual(json.loads((self.root / "templates" / template / "template.json").read_text())["audio_profile"], "usb-null")
                self.assertEqual(json.loads((path / "instance.json").read_text())["audio_profile"], "usb-null")
                self.io(path / "disk.qcow2", "read -P 0x55 0 512")
                self.io(self.root / "templates" / template / "disk.qcow2", "read -P 0x55 0 512")
                self.assertEqual((self.root / "templates" / template / "OVMF_VARS.fd").read_bytes(), b"snapshot-firmware")
                self.assertEqual((path / "OVMF_VARS.fd").read_bytes(), b"snapshot-firmware")
                self.cli("verify", name)

    def test_snapshot_survives_process_death_after_original_disk_move(self):
        self.cli("clone", "killed", "--template", "clean")
        path = self.root / "instances/killed"
        self.io(path / "disk.qcow2", "write -P 0x66 0 512")
        script = r"""
import importlib.util, os, sys
from pathlib import Path
sys.dont_write_bytecode = True
spec=importlib.util.spec_from_file_location('macvm', sys.argv[1])
m=importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
real=m.os.rename
def killed(source,target):
    real(source,target)
    if Path(target)==Path(sys.argv[2])/'templates/killed-save/disk.qcow2': os._exit(73)
m.os.rename=killed
m.Store(sys.argv[2]).snapshot('killed','killed-save')
"""
        result = subprocess.run([sys.executable, "-c", script, str(SOURCE), str(self.root)], capture_output=True)
        self.assertEqual(result.returncode, 73)
        self.assertFalse((path / "disk.qcow2").exists())
        state = json.loads(self.cli("status").stdout)
        self.assertEqual(state["instances"][0]["pending_transaction"], "snapshot")
        self.assertIsNone(state["instances"][0]["allocated_bytes"])
        self.cli("recover", "killed")
        self.io(path / "disk.qcow2", "read -P 0x66 0 512")
        self.cli("verify", "killed")

    def test_snapshot_preserves_partial_overlay_and_recovers_original(self):
        spec = importlib.util.spec_from_file_location("macvm", SOURCE)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        self.cli("clone", "partial", "--template", "clean")
        path = self.root / "instances/partial"
        self.io(path / "disk.qcow2", "write -P 0x77 0 512")
        def broken_overlay(store, target, base):
            Path(target).write_bytes(b"interrupted new overlay")
            raise OSError("qemu-img creation interrupted")
        with mock.patch.object(module.Store, "overlay", broken_overlay):
            with self.assertRaisesRegex(OSError, "creation interrupted"):
                module.Store(self.root).snapshot("partial", "partial-save")
        self.cli("recover", "partial")
        self.io(path / "disk.qcow2", "read -P 0x77 0 512")
        preserved = list((path / "snapshot-recovery").glob("*.qcow2"))
        self.assertEqual(len(preserved), 1)
        self.assertEqual(preserved[0].read_bytes(), b"interrupted new overlay")
        self.cli("verify", "partial")

    def test_snapshot_preserves_selected_boot_profile(self):
        profile = self.root / "support/OpenCore-test.qcow2"
        subprocess.run(["qemu-img", "create", "-f", "qcow2", str(profile), "2M"], check=True, capture_output=True)
        self.cli("clone", "one", "--template", "clean")
        self.cli("snapshot", "one", "bootfixed", "--boot-image", profile.name)
        self.cli("clone", "two", "--template", "bootfixed")
        self.cli("snapshot", "two", "descendant")
        for name in ("bootfixed", "descendant"):
            manifest = json.loads((self.root / "templates" / name / "template.json").read_text())
            self.assertEqual(manifest["opencore"], profile.name)
            self.assertEqual(len(manifest["opencore_sha256"]), 64)
        spec = importlib.util.spec_from_file_location("macvm", SOURCE)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        store = module.Store(self.root)
        path, item = store.instance("two")
        command = store.qemu_command(path, item)
        self.assertTrue(any(f"file={profile}" in argument for argument in command))
        self.cli("verify", "two")

    def test_audio_profile_clones_without_instance_host_mappings(self):
        self.cli("clone", "audio", "--template", "clean")
        extra = ["-object", "memory-backend-file,id=private-host-map,mem-path=/private/test-map,size=1M"]
        self.cli("configure", "audio", "--audio", "usb-null", "--ram-mib", "3072",
                 "--shared-ram", "on", "--qemu-extra", json.dumps(extra))
        self.cli("snapshot", "audio", "audio-ready")
        self.cli("clone", "audio-copy", "--template", "audio-ready")
        source = json.loads((self.root / "instances/audio/instance.json").read_text())
        clone = json.loads((self.root / "instances/audio-copy/instance.json").read_text())
        self.assertEqual(clone["audio_profile"], "usb-null")
        self.assertNotIn("qemu_extra", clone)
        self.assertNotIn("shared_ram", clone)
        self.assertNotEqual(source["ram_mib"], clone["ram_mib"])
        for field in ("uuid", "mac", "ssh_port", "vnc_port"):
            self.assertNotEqual(source[field], clone[field])
        spec = importlib.util.spec_from_file_location("macvm_audio", SOURCE)
        module = importlib.util.module_from_spec(spec); spec.loader.exec_module(module)
        store = module.Store(self.root)
        path, item = store.instance("audio-copy")
        command = store.qemu_command(path, item)
        self.assertIn("none,id=macvm-audio", command)
        self.assertIn("usb-audio,id=macvm-usb-audio,bus=xhci.0,audiodev=macvm-audio", command)
        self.assertNotIn(extra[-1], command)
        self.cli("configure", "audio-copy", "--audio", "none")
        path, item = store.instance("audio-copy")
        self.assertNotIn("none,id=macvm-audio", store.qemu_command(path, item))
        item["audio_profile"] = "unknown-host-audio"
        with self.assertRaisesRegex(module.Error, "Unsupported VM audio profile"):
            store.qemu_command(path, item)

    def test_reset_recovery_restores_audio_profile_and_preserves_history(self):
        self.cli("clone", "audio", "--template", "clean")
        self.cli("configure", "audio", "--audio", "usb-null")
        self.cli("snapshot", "audio", "audio-ready")
        self.cli("configure", "audio", "--audio", "none", "--ram-mib", "3072")
        path = self.root / "instances/audio"
        original = json.loads((path / "instance.json").read_text())
        spec = importlib.util.spec_from_file_location("macvm_audio_reset", SOURCE)
        module = importlib.util.module_from_spec(spec); spec.loader.exec_module(module)
        real = module.os.rename
        def interrupted(source, target):
            real(source, target)
            raise OSError("audio reset interruption")
        with mock.patch.object(module.os, "rename", interrupted):
            with self.assertRaisesRegex(OSError, "audio reset interruption"):
                module.Store(self.root).reset("audio", "audio-ready")
        self.cli("recover", "audio")
        restored = json.loads((path / "instance.json").read_text())
        self.assertEqual(restored["audio_profile"], "usb-null")
        for field in ("uuid", "mac", "ssh_port", "vnc_port", "ram_mib"):
            self.assertEqual(original[field], restored[field])
        archived = json.loads(next(path.glob("history/*/instance.json")).read_text())
        self.assertEqual(archived["audio_profile"], "none")
        self.cli("reset", "audio", "--to", "clean")
        self.assertEqual(json.loads((path / "instance.json").read_text())["audio_profile"], "none")

    def test_shared_memory_budget_includes_configured_ram_and_overhead(self):
        spec = importlib.util.spec_from_file_location("macvm", SOURCE)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        self.assertEqual(module.DEFAULT_RAM_MIB, 6144)
        self.assertEqual(module.configured_ram(["qemu", "-m", "12G", "-m", "size=6144M,slots=2"]), 6 * 1024**3)
        self.assertLessEqual(module.memory_admission([], 6 * 1024**3), 10_000_000_000)
        self.assertLessEqual(module.memory_admission([6*1024**3], 1024**3), 10_000_000_000)
        with self.assertRaisesRegex(module.Error, "above the shared"):
            module.memory_admission([6*1024**3], 1024**3, observed_usage=9_000_000_000, idle_clean_cache=8_000_000_000)
        self.assertLessEqual(module.memory_admission([], 6*1024**3, observed_usage=9_000_000_000, idle_clean_cache=8_000_000_000), 10_000_000_000)
        with self.assertRaisesRegex(module.Error, "above the shared"):
            module.memory_admission([], 6*1024**3, observed_usage=9_000_000_000, idle_clean_cache=0)
        self.assertEqual(module.clean_file_cache({"file":900,"shmem":100,"file_dirty":20,"file_writeback":30}), 750)
        plan = module.planned_clean_reclaim([4*1024**3], 3*1024**3, 8_760_000_000, 4_350_000_000)
        self.assertGreater(plan, 0)
        self.assertLessEqual(plan, 4*1024**3)
        self.assertEqual(module.planned_clean_reclaim([4*1024**3], 3*1024**3, 8_760_000_000, 1_000_000), 0)
        with self.assertRaisesRegex(module.Error, "above the shared"):
            module.planned_clean_reclaim([4*1024**3], 6*1024**3, 8_760_000_000, 4_350_000_000)
        with self.assertRaisesRegex(module.Error, "above the shared"):
            module.memory_admission([6 * 1024**3], 6 * 1024**3)
        with self.assertRaisesRegex(module.Error, "above the shared"):
            module.memory_admission([8 * 1024**3], 2 * 1024**3)
        self.cli("clone", "budget", "--template", "clean")
        item = json.loads((self.root / "instances/budget/instance.json").read_text())
        self.assertEqual(item["ram_mib"], 6144)

    def test_first_start_activates_configured_inactive_slice_then_rechecks_limits(self):
        spec = importlib.util.spec_from_file_location("macvm", SOURCE)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        state = {"active": False, "started": 0}
        calls = []
        def systemctl(args, **kwargs):
            calls.append(args)
            if args == ["systemctl", "--user", "start", "osx-kvm-vms.slice"]:
                state["active"] = True
                state["started"] += 1
                return subprocess.CompletedProcess(args, 0, stdout="", stderr="")
            self.assertEqual(args[:4], ["systemctl", "--user", "show", "osx-kvm-vms.slice"])
            output = "LoadState=loaded\nMemoryMax=10000000000\nMemorySwapMax=0\nMemoryCurrent=0\n"
            output += "ActiveState=active\nControlGroup=/osx.slice/osx-kvm-vms.slice\n" if state["active"] else "ActiveState=inactive\nControlGroup=\n"
            return subprocess.CompletedProcess(args, 0, stdout=output, stderr="")
        with mock.patch.object(module, "run", systemctl):
            info = module.Store(self.root).slice_info()
        self.assertEqual(state["started"], 1)
        self.assertEqual(len(calls), 3)
        self.assertEqual(info["ActiveState"], "active")
        self.assertEqual(info["MemoryMax"], "10000000000")
        self.assertEqual(info["MemorySwapMax"], "0")

    def test_inactive_slice_with_missing_or_wrong_limits_is_never_started(self):
        spec = importlib.util.spec_from_file_location("macvm", SOURCE)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        for override in ({"LoadState":"not-found"}, {"MemoryMax":"11000000000"}, {"MemorySwapMax":"1"}):
            with self.subTest(config=override):
                config = {"LoadState":"loaded", "MemoryMax":"10000000000", "MemorySwapMax":"0", "MemoryCurrent":"0", "ActiveState":"inactive", "ControlGroup":""}
                config.update(override)
                result = subprocess.CompletedProcess([], 0, stdout="".join(f"{key}={value}\n" for key,value in config.items()), stderr="")
                with mock.patch.object(module, "run", return_value=result) as call:
                    with self.assertRaisesRegex(module.Error, "must be configured"):
                        module.Store(self.root).slice_info()
                self.assertEqual(call.call_count, 1)

    def test_start_uses_capped_service_without_daemonizing_qemu(self):
        spec = importlib.util.spec_from_file_location("macvm", SOURCE)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        self.cli("clone", "managed", "--template", "clean")
        store = module.Store(self.root)
        real_run = module.run
        launches = []
        def no_launch(args, **kwargs):
            if args[0] == "systemd-run":
                launches.append(args)
                return subprocess.CompletedProcess(args, 0, stdout="", stderr="")
            return real_run(args, **kwargs)
        with mock.patch.object(module, "run", no_launch), mock.patch.object(module.Store, "admit", return_value=7*1024**3), mock.patch.object(module.Store, "in_own_service", return_value=False), mock.patch.object(module.Store, "active", side_effect=[None, None, 123]):
            store.start("managed")
        self.assertEqual(len(launches), 1)
        self.assertIn("--slice=osx-kvm-vms.slice", launches[0])
        self.assertIn("--unit=osx-kvm-managed.service", launches[0])
        self.assertIn("--service-type=exec", launches[0])
        self.assertIn("--property=MemorySwapMax=0", launches[0])
        self.assertNotIn("-daemonize", launches[0])
        meta = json.loads((self.root / "instances/managed/last-start.json").read_text())
        self.assertEqual(meta["shared_memory_max_bytes"], 10_000_000_000)

    def test_explicit_vnc_port_cannot_be_below_5900(self):
        self.cli("clone", "bad-vnc", "--template", "clean", "--vnc-port", "1024", success=False)
        self.assertFalse((self.root / "instances/bad-vnc").exists())

    def test_snapshot_refuses_open_disk_and_missing_clean_marker(self):
        self.cli("clone", "one", "--template", "clean")
        disk = self.root / "instances/one/disk.qcow2"
        with disk.open("rb"):
            result = self.cli("snapshot", "one", "unsafe", success=False)
            self.assertIn("open by PID", result.stderr)
        disk.with_name("clean-shutdown.json").unlink()
        result = self.cli("snapshot", "one", "unsafe", success=False)
        self.assertIn("No clean shutdown", result.stderr)
        self.assertFalse((self.root / "templates/unsafe").exists())

    def test_template_and_existing_instance_are_never_overwritten(self):
        self.cli("clone", "one", "--template", "clean")
        self.cli("clone", "one", "--template", "clean", success=False)
        self.cli("snapshot", "one", "clean", success=False)
        self.cli("clone", "../escape", "--template", "clean", success=False)
        self.cli("verify", "one")

    def test_qemu_command_enables_vnc_password_auth(self):
        self.cli("clone", "vnc-auth", "--template", "clean")
        spec = importlib.util.spec_from_file_location("macvm_vnc", SOURCE)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        store = module.Store(self.root)
        path, item = store.instance("vnc-auth")
        command = store.qemu_command(path, item)
        vnc_arg = command[command.index("-vnc") + 1]
        self.assertEqual(vnc_arg, f"127.0.0.1:{item['vnc_port'] - 5900},password=on")

    def test_configure_rejects_same_forbidden_qemu_flags_as_start(self):
        self.cli("clone", "flags", "--template", "clean")
        for extra in (
            ["-readconfig", "/tmp/cfg"],
            ["--readconfig=/tmp/cfg"],
            ["--daemonize"],
            ["-pidfile=/tmp/pid"],
            ["--name=other"],
            ["-uuid=00000000-0000-0000-0000-000000000000"],
        ):
            with self.subTest(extra=extra):
                result = self.cli("configure", "flags", "--qemu-extra", json.dumps(extra), success=False)
                self.assertIn("cannot override managed process ownership", result.stderr)

    def test_verify_reports_clean_error_on_flattened_instance_disk(self):
        self.cli("clone", "flat", "--template", "clean")
        disk = self.root / "instances/flat/disk.qcow2"
        disk.unlink()
        subprocess.run(["qemu-img", "create", "-f", "qcow2", str(disk), "16M"], check=True, capture_output=True)
        result = self.cli("verify", "flat", success=False)
        self.assertIn("Instance backing file disagrees with its manifest", result.stderr)
        self.assertNotIn("IndexError", result.stderr)


unittest.main(verbosity=2)
