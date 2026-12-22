#!/usr/bin/env python3
"""
V2 Static & Contract Verification Suite for developer-infra v3.0 (Hyper-V VM-First).
Covers all P0/P1/P2 [ST] invariants including ST-1..ST-8 regression checks.
"""

import base64
import json
import os
import pathlib
import re
import stat
import subprocess
import unittest
import zipfile

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent

GUEST_EXECUTABLES = [
    "vm/guest/bin/devinfra-lan-guard.sh",
    "vm/guest/bin/app-ctl",
    "vm/guest/bin/devinfra-app-install.sh",
    "vm/guest/bin/install-waterfox.sh",
    "vm/guest/bin/sync-exit-tz.sh",
    "vm/guest/systemd/90-devinfra-lan-guard",
]

GUEST_ALL_FILES = GUEST_EXECUTABLES + [
    "vm/guest/systemd/devinfra-lan-guard.service",
    "vm/guest/systemd/xpra@.service",
    "vm/guest/cloud-init/user-data.tmpl",
    "vm/guest/cloud-init/meta-data.tmpl",
    "vm/guest/waterfox/policies.balanced.json",
    "vm/guest/waterfox/policies.strict-rfp.json",
]

HOST_PS_FILES = [
    "vm/host/lib-common.ps1",
    "vm/host/lib-image.ps1",
    "vm/host/lib-hyperv.ps1",
    "run-env.ps1",
    "app-ctl.ps1",
    "file-ctl.ps1",
    "vpn-ctl.ps1",
    "diag-env.ps1",
]

RELEASE_EXPECTED_FILES = sorted(
    [
        ".gitattributes",
        ".github/workflows/ci.yml",
        ".gitignore",
        "LICENSE",
        "README.md",
        "devvm.env.example",
        "docs/ADR-001-hyperv-vm-first.md",
        "docs/SPEC-v3-vm-first.md",
        "docs/TROUBLESHOOTING-AND-CHANGELOG.md",
        "tests/test_vm_infra.py",
    ]
    + GUEST_ALL_FILES
    + HOST_PS_FILES
)


class TestVmInfraV2(unittest.TestCase):
    def test_ps1_files_are_strictly_pure_ascii_st7(self):
        """ST-7: Pure 7-bit ASCII prevents Russian CP1251 PowerShell 5.1 parse crashes."""
        for rel in HOST_PS_FILES:
            raw = (REPO_ROOT / rel).read_bytes()
            try:
                raw.decode("ascii")
            except UnicodeDecodeError as exc:
                self.fail(f"Non-ASCII byte in {rel} (breaks Windows PowerShell 5.1 CP1251): {exc}")

    def test_guest_files_exist_lf_only_and_permissions(self):
        for rel in GUEST_ALL_FILES:
            p = REPO_ROOT / rel
            self.assertTrue(p.is_file(), f"Missing guest file: {rel}")
            raw = p.read_bytes()
            self.assertNotIn(b"\r\n", raw, f"CRLF detected in Linux guest file: {rel}")

        for rel in GUEST_EXECUTABLES:
            mode = stat.S_IMODE(os.stat(REPO_ROOT / rel).st_mode)
            self.assertEqual(
                mode & 0o111,
                0o111,
                f"Expected executable bits (0755) on {rel}, got {oct(mode)}",
            )

    def test_guest_scripts_pass_bash_syntax(self):
        for rel in GUEST_EXECUTABLES:
            res = subprocess.run(
                ["bash", "-n", str(REPO_ROOT / rel)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(
                res.returncode,
                0,
                f"bash -n failed for {rel}:\n{res.stderr}",
            )

    def test_devvm_env_example_non_secret_and_valid(self):
        env_path = REPO_ROOT / "devvm.env.example"
        raw = env_path.read_bytes()
        self.assertNotIn(b"\r\n", raw, "devvm.env.example must be LF-only")
        text = raw.decode("utf-8")

        parsed = {}
        for line in text.splitlines():
            s = line.strip()
            if not s or s.startswith("#"):
                continue
            self.assertIn("=", s)
            k, v = s.split("=", 1)
            parsed[k.strip()] = v.strip().strip('"').strip("'")

        required_keys = [
            "VM_NAME",
            "VM_HOSTNAME",
            "VM_PROFILE",
            "VM_SWITCH_NAME",
            "VM_DATA_DIR",
            "VM_COM1_PIPE",
            "VM_VCPU",
            "VM_RAM_STARTUP_MB",
            "VM_RAM_MIN_MB",
            "VM_RAM_MAX_MB",
            "VM_RAM_BUFFER_PCT",
            "VM_DISK_SIZE_GB",
            "VM_ZRAM_SIZE_MB",
            "UBUNTU_CLOUDIMG_URL",
            "UBUNTU_CLOUDIMG_SHA256_URL",
            "VM_BLOCK_HOST_LAN",
            "VM_BOOTSTRAP_PROXY",
            "UBUNTU_VPN_REPO",
            "UBUNTU_VPN_BRANCH",
            "VPN_AUTO_SYNC_TZ",
            "XPRA_DISPLAY",
            "XPRA_CLIPBOARD_DEFAULT",
            "XPRA_SPEAKER_DEFAULT",
            "XPRA_WINDOW_TITLE_SUFFIX",
            "XPRA_OPENGL",
            "WATERFOX_PRIVACY_PRESET",
            "WATERFOX_DEFAULT_PROFILE",
        ]
        for k in required_keys:
            self.assertIn(k, parsed, f"Missing required key {k} in devvm.env.example")

        self.assertEqual(parsed["VM_RAM_STARTUP_MB"], "2048")
        self.assertEqual(parsed["VM_RAM_MIN_MB"], "1024")
        self.assertEqual(parsed["VM_RAM_MAX_MB"], "6144")
        self.assertEqual(parsed["VM_RAM_BUFFER_PCT"], "25")
        self.assertEqual(parsed["VM_ZRAM_SIZE_MB"], "2048")
        self.assertEqual(parsed["XPRA_OPENGL"], "noprobe")

        for forbidden in ("VPN_SUB_URL", "VPN_SUBSCRIPTION_URL", "VLESS://", "TROJAN://", "CLASH_SECRET", "PRIVATE KEY"):
            self.assertNotIn(forbidden, text.upper())
        self.assertNotIn("azure", parsed["UBUNTU_CLOUDIMG_URL"].lower())

    def test_cloud_init_templates_and_placeholder_parity_st3(self):
        ud = (REPO_ROOT / "vm/guest/cloud-init/user-data.tmpl").read_text(encoding="utf-8")
        md = (REPO_ROOT / "vm/guest/cloud-init/meta-data.tmpl").read_text(encoding="utf-8")
        lib_img = (REPO_ROOT / "vm/host/lib-image.ps1").read_text(encoding="utf-8")

        self.assertTrue(ud.startswith("#cloud-config\n"))
        self.assertIn("ssh_pwauth: false", ud)
        self.assertIn("disable_root: true", ud)
        self.assertIn("PasswordAuthentication no", ud)
        self.assertIn("X11Forwarding no", ud)
        self.assertIn("AllowUsers dev vmadmin", ud)
        # ST-3 + V3 regressions
        self.assertIn("systemctl try-reload-or-restart ssh", ud)
        self.assertIn("chown -R dev:users /home/dev/.config /home/dev/.local /home/dev/.waterfox-profiles", ud)
        self.assertIn("linux-modules-extra-$(uname -r)", ud)
        self.assertIn("raw.githubusercontent.com/Xpra-org/xpra/master/packaging/repos/noble/xpra-lts.sources", ud)
        self.assertIn("xpra xpra-x11 xserver-xorg-video-dummy", ud)
        self.assertIn("/etc/devinfra/xpra.env", ud)
        self.assertIn("gnome-keyring", ud)
        self.assertIn("libsecret-tools", ud)
        self.assertIn("Default_keyring.keyring", ud)
        self.assertIn("/etc/sysctl.d/90-devinfra-perf.conf", ud)
        self.assertIn("vm.swappiness=15", ud)
        self.assertNotIn("sudo: false", ud)

        dev_section = ud.split("name: dev", 1)[1].split("package_update:", 1)[0]
        self.assertIn("sudo: null", dev_section)
        self.assertIn("lock_passwd: true", dev_section)

        placeholders = set(re.findall(r"__[A-Z0-9_]+__", ud))
        self.assertGreaterEqual(len(placeholders), 15)
        for ph in placeholders:
            self.assertIn(f'"{ph}"', lib_img, f"Unmapped placeholder {ph} in lib-image.ps1")

        self.assertIn("__INSTANCE_ID__", md)
        self.assertIn("__VM_HOSTNAME__", md)

        rendered = ud
        for ph in placeholders:
            val = base64.b64encode(b"ok\n").decode() if ph.startswith("__B64_") else "testval"
            rendered = rendered.replace(ph, val)
        self.assertIsNone(re.search(r"__[A-Z0-9_]+__", rendered))

    def test_waterfox_policies_and_installer_st5(self):
        balanced = json.loads(
            (REPO_ROOT / "vm/guest/waterfox/policies.balanced.json").read_text(encoding="utf-8")
        )["policies"]
        strict = json.loads(
            (REPO_ROOT / "vm/guest/waterfox/policies.strict-rfp.json").read_text(encoding="utf-8")
        )["policies"]

        for name, pol in (("balanced", balanced), ("strict-rfp", strict)):
            self.assertTrue(pol["DisableTelemetry"], name)
            self.assertFalse(pol["DNSOverHTTPS"]["Enabled"], f"{name}: DoH must be disabled")
            self.assertTrue(pol["DNSOverHTTPS"]["Locked"], f"{name}: DoH must be locked")
            prefs = pol["Preferences"]
            self.assertTrue(prefs["media.peerconnection.ice.default_address_only"]["Value"])
            self.assertTrue(prefs["media.peerconnection.ice.no_host"]["Value"])
            self.assertFalse(prefs["geo.enabled"]["Value"])

        self.assertFalse(balanced["Preferences"]["privacy.resistFingerprinting"]["Value"])
        self.assertFalse(balanced["SanitizeOnShutdown"])
        self.assertTrue(balanced["Preferences"]["gfx.webrender.software"]["Value"])
        self.assertFalse(balanced["Preferences"]["general.smoothScroll"]["Value"])
        self.assertTrue(balanced["Preferences"]["browser.cache.disk.enable"]["Value"])
        self.assertEqual(balanced["Preferences"]["browser.startup.page"]["Value"], 3)
        self.assertEqual(balanced["Preferences"]["browser.sessionstore.privacy_level"]["Value"], 0)
        self.assertTrue(strict["Preferences"]["privacy.resistFingerprinting"]["Value"])
        self.assertTrue(strict["Preferences"]["webgl.disabled"]["Value"])
        self.assertFalse(strict["Preferences"]["media.peerconnection.enabled"]["Value"])

        wf_sh = (REPO_ROOT / "vm/guest/bin/install-waterfox.sh").read_text(encoding="utf-8")
        self.assertIn("download.opensuse.org/repositories/isv:/BrowserWorks/xUbuntu_24.04", wf_sh)
        self.assertIn("CA48C43A22BCD3F47813F9FFD89CAAE39D6F4771", wf_sh)
        self.assertIn("/etc/waterfox/policies/policies.json", wf_sh)
        self.assertIn("sha512sum -c -", wf_sh)
        self.assertIn("sha256sum -c -", wf_sh)

    def test_lan_guard_mangle_p0_1_st2_contract(self):
        script = (REPO_ROOT / "vm/guest/bin/devinfra-lan-guard.sh").read_text(encoding="utf-8")
        self.assertIn('TABLE="mangle"', script)
        self.assertIn('CHAIN_OUT="DEVINFRA_VM_LAN_OUT"', script)
        self.assertIn('CHAIN_IN="DEVINFRA_VM_LAN_IN"', script)
        self.assertIn('-t "$TABLE" -I "$hook" 1 -j "$chain"', script)
        self.assertIn('VPN_IFACE="sing-tun"', script)
        self.assertIn('VPN_FWMARK="0xff"', script)
        self.assertIn("--sport 68 --dport 67", script)
        self.assertIn('--sport 22 -d "$gw"', script)
        self.assertIn('-s "$gw" --dport 22', script)
        self.assertIn('--bootstrap-dns', script)
        self.assertIn('VPN_ENV_FILE="${DEVINFRA_VPN_ENV:-/etc/devinfra-vpn/vpn.env}"', script)
        self.assertIn('/run/devinfra-vpn/mode', script)
        self.assertIn('"$vpn_mode" == "direct"', script)
        self.assertIn('-o "$iface" -d "$cidr" -j DROP', script)
        self.assertIn('-i "$iface" -s "$cidr" -j DROP', script)
        for cidr in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16"):
            self.assertIn(cidr, script)

    def test_xpra_hardening_and_openssh_config_transport_p0_3_st4(self):
        unit = (REPO_ROOT / "vm/guest/systemd/xpra@.service").read_text(encoding="utf-8")
        for flag in (
            "--clipboard=no",
            "--file-transfer=no",
            "--open-files=no",
            "--open-url=no",
            "--printing=no",
            "--webcam=no",
            "--microphone=off",
            "--speaker=off",
            "--av-sync=no",
            "--video-encoders=none",
            "--csc-modules=none",
            "--min-speed=80",
            "--bandwidth-limit=0",
            "--system-tray=no",
            "--mdns=no",
            "--bind=auto",
            "EnvironmentFile=-/etc/devinfra/xpra.env",
            "ExecStop=-/usr/local/bin/app-ctl stop-all",
            "TimeoutStopSec=25",
        ):
            self.assertIn(flag, unit, f"Missing hardened flag {flag} in xpra@.service")
        self.assertNotIn("--dbus-proxy", unit)
        self.assertNotIn("--bind-tcp", unit)
        self.assertNotIn("EnvironmentFile=-%h/", unit)

        app_ps1 = (REPO_ROOT / "app-ctl.ps1").read_text(encoding="utf-8")
        self.assertIn("Ensure-DevSshConfig", app_ps1)
        self.assertIn("ssh -F $sshCfgSafe", app_ps1)
        self.assertIn("--ssh=$sshCmd", app_ps1)
        self.assertIn("--title=@title@ $titleSuffix", app_ps1)
        self.assertIn("--opengl=$GlMode", app_ps1)
        self.assertIn('"noprobe"', app_ps1)
        self.assertIn("XDG_CACHE_HOME", app_ps1)
        self.assertIn("--desktop-scaling=off", app_ps1)
        self.assertIn("--compress=1", app_ps1)
        self.assertIn("--min-speed=80", app_ps1)
        self.assertIn("--bandwidth-limit=0", app_ps1)
        self.assertIn("--clipboard=no", app_ps1)
        self.assertIn("--speaker=off", app_ps1)
        self.assertIn("--speaker=on", app_ps1)
        self.assertIn("--av-sync=no", app_ps1)
        self.assertIn("$Audio", app_ps1)
        self.assertIn("--file-transfer=no", app_ps1)
        self.assertIn("--webcam=no", app_ps1)
        self.assertIn('"run"', app_ps1)
        self.assertIn('"restart"', app_ps1)
        self.assertIn('"logs"', app_ps1)
        self.assertIn('"policy"', app_ps1)
        self.assertIn("clipboard-on", app_ps1)
        self.assertIn("audio-on", app_ps1)
        self.assertIn("mode = sys.argv[2]", app_ps1)
        self.assertIn('"apps"', app_ps1)
        self.assertIn('"attach"', app_ps1)
        self.assertIn('"detach"', app_ps1)
        self.assertIn("Stop-XpraProcessTree", app_ps1)
        self.assertIn("Stop-AllSessionXpraClients", app_ps1)
        self.assertIn("XPRA_REDIRECT_OUTPUT", app_ps1)
        self.assertIn("XPRA_LOG_DIR", app_ps1)
        self.assertIn("Get-GuestXpraClientCount", app_ps1)
        self.assertIn("Get-RunningXpraClientPid", app_ps1)
        self.assertIn("Start-Process", app_ps1)
        self.assertIn("$AppArgs", app_ps1)

        common_ps1 = (REPO_ROOT / "vm/host/lib-common.ps1").read_text(encoding="utf-8")
        self.assertIn("StrictHostKeyChecking accept-new", common_ps1)
        self.assertIn("aes128-gcm@openssh.com", common_ps1)
        self.assertIn("Compression no", common_ps1)
        self.assertIn("*S-1-5-32-545", common_ps1)
        self.assertIn("*S-1-1-0", common_ps1)
        self.assertIn("Get-ShortOrNormalPath", common_ps1)
        self.assertIn("Get-NetNeighbor", common_ps1)
        self.assertIn("*${userSid}:(F)", common_ps1)
        self.assertIn("| Out-Host", common_ps1)
        self.assertIn("return [int]$LASTEXITCODE", common_ps1)

        guest_appctl = (REPO_ROOT / "vm/guest/bin/app-ctl").read_text(encoding="utf-8")
        self.assertIn('if [[ "$(id -u)" -eq 0 ]]; then', guest_appctl)
        self.assertIn("DEVINFRA_GUI_TRANSPORT", guest_appctl)
        self.assertIn("resolve_waterfox_bin", guest_appctl)
        self.assertIn("resolve_custom_app", guest_appctl)
        self.assertIn("cmd_apps()", guest_appctl)
        self.assertIn("systemd-run --user --scope", guest_appctl)
        self.assertIn("clients.total", guest_appctl)
        self.assertIn("print_crash_diagnostics", guest_appctl)
        self.assertIn("LIVE session at", guest_appctl)
        self.assertIn("PULSE_SERVER=unix:${xpra_pulse_sock}", guest_appctl)
        self.assertIn("PULSE_SINK=Xpra-Speaker", guest_appctl)
        self.assertIn("XDG_SESSION_TYPE=x11", guest_appctl)
        self.assertIn("GTK_USE_PORTAL=0", guest_appctl)
        self.assertIn("NO_AT_BRIDGE=1", guest_appctl)
        self.assertIn("QT_QPA_PLATFORM=xcb", guest_appctl)
        self.assertIn("ELECTRON_OZONE_PLATFORM_HINT=x11", guest_appctl)
        for sub in ("launch|run", "restart", "logs", "apps", "list", "stop", "stop-all", "clients"):
            self.assertIn(f"{sub})", guest_appctl)

        app_inst = (REPO_ROOT / "vm/guest/bin/devinfra-app-install.sh").read_text(encoding="utf-8")
        self.assertIn('APPS_DIR="/etc/devinfra/apps.d"', app_inst)
        self.assertIn("--disable-dev-shm-usage", app_inst)
        self.assertIn("detect_bin_from_package", app_inst)
        self.assertIn("local run_as_dev=1", app_inst)
        self.assertIn("--as-root)", app_inst)
        self.assertIn("runuser -u dev", app_inst)
        for sub in ("apt", "deb", "script", "register", "remove", "list", "wizard"):
            self.assertIn(f"{sub})", app_inst)

        run_ps1 = (REPO_ROOT / "run-env.ps1").read_text(encoding="utf-8")
        self.assertIn('"sync-guest"', run_ps1)
        self.assertIn("SYNC_GUEST_OK", run_ps1)
        self.assertIn("Default_keyring.keyring", run_ps1)
        self.assertIn("Run '.\\run-env.ps1 destroy' first to recreate from scratch", run_ps1)

    def test_hyperv_and_image_p0_2_st4_st6_contracts(self):
        hv = (REPO_ROOT / "vm/host/lib-hyperv.ps1").read_text(encoding="utf-8")
        self.assertIn("-Generation 2", hv)
        self.assertIn("-SecureBootTemplate MicrosoftUEFICertificateAuthority", hv)
        self.assertIn("-DynamicMemoryEnabled $true", hv)
        self.assertIn("Set-VMComPort", hv)
        self.assertIn("S-1-5-32-578", hv)
        self.assertIn("Add-LocalGroupMember -Name $hvGroupName", hv)
        self.assertIn("which qemu-img", hv)
        self.assertIn("chronyc -a makestep", hv)
        self.assertIn("devinfra-vpn.target", hv)

        img = (REPO_ROOT / "vm/host/lib-image.ps1").read_text(encoding="utf-8")
        self.assertIn("IMAPI2FS.MsftFileSystemImage", img)
        self.assertIn('VolumeName = "cidata"', img)
        self.assertIn("Assert-FileSha256", img)
        self.assertIn("tr -d '\\r' | bash -s", img)
        self.assertIn("Get-WslLinuxDistro", img)
        self.assertIsNone(
            re.search(r"(?im)^\s*(?!#).*\bMount-VHD\b(?!\s*(usage|\)))", img),
            "lib-image.ps1 must never invoke Mount-VHD",
        )

    def test_vpn_ctl_st1_and_diag_env_security_contracts(self):
        vpn = (REPO_ROOT / "vpn-ctl.ps1").read_text(encoding="utf-8")
        self.assertIn('-User "vmadmin"', vpn)
        self.assertIn('Read-Host -Prompt "VPN_SUBSCRIPTION_URL" -AsSecureString', vpn)
        self.assertIn('"VPN_SUBSCRIPTION_URL": sub', vpn)
        self.assertIn('"VPN_FAIL_MODE": "strict"', vpn)
        self.assertIn('"VPN_ALLOW_LAN": "1"', vpn)
        self.assertIn("chmod 0600 /etc/devinfra-vpn/vpn.env", vpn)
        self.assertIn("sudo vpn-ctl direct >/dev/null 2>&1 || true", vpn)
        self.assertIn('@("direct", "stop")', vpn)
        self.assertIn("/usr/local/sbin/sync-exit-tz.sh", vpn)
        self.assertIn("/usr/local/sbin/devinfra-lan-guard.sh apply", vpn)

        diag = (REPO_ROOT / "diag-env.ps1").read_text(encoding="utf-8")
        self.assertIn("Redact-Secrets", diag)
        self.assertIn("VPN_SUBSCRIPTION_URL", diag)
        self.assertIn("vless|vmess|trojan", diag)
        self.assertIn("REDACTED_PRIVATE_KEY", diag)
        self.assertIn("Console]::OutputEncoding", diag)

        file_ctl = (REPO_ROOT / "file-ctl.ps1").read_text(encoding="utf-8")
        self.assertIn("Invoke-PullFromVm", file_ctl)
        self.assertIn("Invoke-PushToVm", file_ctl)
        self.assertIn("New-AsciiStagingDir", file_ctl)
        self.assertIn("Trim-HostTrailingSlash", file_ctl)
        self.assertIn("Get-SshBaseArgs", file_ctl)
        self.assertIn("ZIP_STORED", file_ctl)
        self.assertIn("NoCompression", file_ctl)
        self.assertIn("dev@${Ip}", file_ctl)
        self.assertIn("aes128-gcm@openssh.com", file_ctl)
        self.assertIn("sys.argv[2]", file_ctl)
        self.assertNotIn('\\"ls\\"', file_ctl)

    def test_github_repo_hygiene_and_ci(self):
        gi = (REPO_ROOT / ".gitignore").read_text(encoding="utf-8")
        for pat in ("devvm.env", "*_ed25519", "*.vhdx", "*.iso", "diag-*.txt"):
            self.assertIn(pat, gi, f"Missing {pat} in .gitignore")

        ga = (REPO_ROOT / ".gitattributes").read_text(encoding="utf-8")
        self.assertIn("vm/guest/** text eol=lf", ga)
        self.assertIn("devvm.env.example text eol=lf", ga)

        ci = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        self.assertIn("test_vm_infra.py", ci)
        self.assertNotIn("docker-compose", ci)

        lic = (REPO_ROOT / "LICENSE").read_text(encoding="utf-8")
        self.assertIn("MIT License", lic)
        self.assertTrue((REPO_ROOT / "docs/TROUBLESHOOTING-AND-CHANGELOG.md").is_file())

    def test_release_zip_clean_v3_layout(self):
        zips = [REPO_ROOT / p for p in ("developer-infra-build.zip", "public/developer-infra-build.zip")]
        if not any(z.is_file() for z in zips):
            self.skipTest("Release zip artifacts are gitignored in standalone GitHub/CI checkout.")
        for zpath in zips:
            self.assertTrue(zpath.is_file(), f"Missing release bundle: {zpath.name}")
            with zipfile.ZipFile(zpath, "r") as zf:
                names = sorted(zf.namelist())
                self.assertEqual(names, RELEASE_EXPECTED_FILES)
                for name in names:
                    self.assertFalse(name.startswith("ubuntu-vpn/"), name)
                    self.assertFalse(name.startswith("container/"), name)
                    self.assertFalse(name.startswith("host-vpn/"), name)
                    self.assertNotIn("docker-compose", name)
                    self.assertNotEqual(name, "Dockerfile")
                for exec_rel in GUEST_EXECUTABLES:
                    info = zf.getinfo(exec_rel)
                    unix_mode = (info.external_attr >> 16) & 0o777
                    self.assertEqual(
                        unix_mode,
                        0o755,
                        f"Zip entry {exec_rel} should have 0755 mode, got {oct(unix_mode)}",
                    )


if __name__ == "__main__":
    unittest.main()
