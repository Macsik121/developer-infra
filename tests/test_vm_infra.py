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
    "vm/guest/bin/devinfra-open-url",
    "vm/guest/bin/devinfra-app-install.sh",
    "vm/guest/bin/devinfra-xpra-xserver",
    "vm/guest/bin/install-waterfox.sh",
    "vm/guest/bin/sync-exit-tz.sh",
    "vm/guest/systemd/90-devinfra-lan-guard",
]

GUEST_ALL_FILES = GUEST_EXECUTABLES + [
    "vm/guest/desktop/devinfra-waterfox-guard.desktop",
    "vm/guest/systemd/devinfra-lan-guard.service",
    "vm/guest/systemd/xpra@.service",
    "vm/guest/xpra/xorg.conf",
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
        "docs/ANDROID-STUDIO-GUIDE.md",
        "docs/NESTED-VIRTUALIZATION-KVM.md",
        "docs/PROJECT-PASSPORT.md",
        "docs/SPEC-v3-vm-first.md",
        "docs/TROUBLESHOOTING-AND-CHANGELOG.md",
        "tests/test_vm_infra.py",
    ]
    + GUEST_ALL_FILES
    + HOST_PS_FILES
)


class TestVmInfraV2(unittest.TestCase):
    def test_ps1_files_are_strictly_pure_ascii_st7(self):
        """ST-7 + PS 5.1 (.NET 4.8): Pure 7-bit ASCII and no .NET Core-only String.Split(char, int)."""
        for rel in HOST_PS_FILES:
            raw = (REPO_ROOT / rel).read_bytes()
            try:
                text = raw.decode("ascii")
            except UnicodeDecodeError as exc:
                self.fail(f"Non-ASCII byte in {rel} (breaks Windows PowerShell 5.1 CP1251): {exc}")
            # .NET Framework 4.8 lacks String.Split(char, int); require [char[]]@(...) or -split
            bad_split = re.search(r"\.Split\(\s*['\"][^'\"]['\"]\s*,\s*\d+\s*\)", text)
            self.assertIsNone(
                bad_split,
                f"PS 5.1 incompatible .Split(char, int) in {rel}: {bad_split.group(0) if bad_split else ''}",
            )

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
            "VM_DISABLE_IPV6",
            "VM_KEYBOARD_LAYOUTS",
            "VM_BOOTSTRAP_PROXY",
            "UBUNTU_VPN_REPO",
            "UBUNTU_VPN_BRANCH",
            "VPN_AUTO_SYNC_TZ",
            "XPRA_DISPLAY",
            "XPRA_CLIPBOARD_DEFAULT",
            "XPRA_SPEAKER_DEFAULT",
            "XPRA_WINDOW_TITLE_SUFFIX",
            "XPRA_OPENGL",
            "XPRA_PERF_PROFILE",
            "XPRA_TRANSPORT_MODE",
            "XPRA_DESKTOP_SCALING",
            "XPRA_ENCODINGS",
            "XPRA_MIN_SPEED",
            "XPRA_QUALITY",
            "XPRA_MIN_QUALITY",
            "XPRA_AUTO_REFRESH_DELAY",
            "XPRA_REFRESH_RATE",
            "XPRA_COMPRESS",
            "XPRA_VIDEO_DECODERS",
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
        self.assertEqual(parsed["VM_DISABLE_IPV6"], "1")
        self.assertEqual(parsed["VM_KEYBOARD_LAYOUTS"], "us,ru")
        self.assertEqual(parsed["XPRA_OPENGL"], "noprobe")
        self.assertEqual(parsed["XPRA_PERF_PROFILE"], "fast")
        self.assertEqual(parsed["XPRA_TRANSPORT_MODE"], "tunnel")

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
        self.assertIn("AllowTcpForwarding local", ud)
        self.assertIn("PermitOpen 127.0.0.1:14599", ud)
        self.assertIn("AllowStreamLocalForwarding no", ud)
        self.assertNotIn("Match User dev", ud)
        self.assertNotIn("rm -f /etc/xdg/systemd/user/xpra@.service", ud)
        self.assertIn("raw.githubusercontent.com/Xpra-org/xpra/master/packaging/repos/noble/xpra-lts.sources", ud)
        self.assertIn("xpra xpra-codecs xpra-x11 xserver-xorg-core xserver-xorg-video-dummy", ud)
        self.assertIn("/etc/devinfra/xpra-xorg.conf", ud)
        self.assertIn("/usr/local/bin/devinfra-xpra-xserver", ud)
        self.assertIn("/etc/devinfra/xpra.env", ud)
        self.assertIn("gnome-keyring", ud)
        self.assertIn("libsecret-tools", ud)
        self.assertIn("Default_keyring.keyring", ud)
        self.assertIn("/etc/modules-load.d/90-devinfra-bbr.conf", ud)
        self.assertIn("tcp_bbr", ud)
        self.assertIn("sch_fq", ud)
        self.assertIn("/etc/sysctl.d/90-devinfra-perf.conf", ud)
        self.assertIn("net.core.default_qdisc=fq", ud)
        self.assertIn("net.ipv4.tcp_congestion_control=bbr", ud)
        self.assertIn("tc qdisc replace dev", ud)
        self.assertIn("/etc/systemd/system/user@.service.d/90-devinfra-nice.conf", ud)
        self.assertIn("LimitNICE=-5", ud)
        self.assertIn("/etc/security/limits.d/90-devinfra-nice.conf", ud)
        self.assertIn("/etc/default/grub.d/90-devinfra-preempt.cfg", ud)
        self.assertIn("preempt=full", ud)
        self.assertIn("/etc/sysctl.d/91-devinfra-ipv6.conf", ud)
        self.assertIn("net.ipv6.conf.lo.disable_ipv6=0", ud)
        self.assertIn("VM_DISABLE_IPV6=__VM_DISABLE_IPV6__", ud)
        self.assertIn("VM_KEYBOARD_LAYOUTS=__VM_KEYBOARD_LAYOUTS__", ud)
        self.assertIn("vm.swappiness=15", ud)
        self.assertIn("net.ipv4.tcp_slow_start_after_idle=0", ud)
        self.assertIn("net.ipv4.tcp_autocorking=0", ud)
        self.assertIn("xpra.socket", ud)
        self.assertIn("- xdg-utils", ud)
        self.assertIn("- zenity", ud)
        self.assertIn("- x11-xkb-utils", ud)
        self.assertIn("- fonts-noto-color-emoji", ud)
        self.assertIn("/usr/local/bin/devinfra-open-url", ud)
        self.assertIn("/usr/share/applications/devinfra-waterfox-guard.desktop", ud)
        self.assertIn("/etc/xdg/mimeapps.list", ud)
        self.assertIn("update-alternatives --install /usr/bin/x-www-browser", ud)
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
            "--xvfb=/usr/local/bin/devinfra-xpra-xserver",
            "--ssh-upgrade=no",
            "--encodings=scroll,rgb,h264",
            "--video-encoders=x264,openh264,vpx",
            "--csc-modules=libyuv,cython",
            "--video-scaling=off",
            "--refresh-rate=60",
            "--compress=1",
            "--min-speed=95",
            "--quality=90",
            "--min-quality=80",
            "--auto-refresh-delay=0.25",
            "--bandwidth-detection=no",
            "--bandwidth-limit=0",
            "Nice=-5",
            "CPUWeight=200",
            "IOWeight=200",
            "--system-tray=no",
            "--mdns=no",
            "--bind=auto",
            "--bind-tcp=127.0.0.1:14599,auth=file:filename=%t/xpra/devinfra-%i.auth",
            "ExecStartPre=/bin/mkdir -p %t/xpra",
            'umask 077 && od -An -N24 -tx1 /dev/urandom | tr -d "[:space:]"',
            "ExecStopPost=-/bin/rm -f %t/xpra/devinfra-%i.auth",
            "Environment=XPRA_XSERVER_BACKEND=auto",
            "Environment=XPRA_ALPHA=0",
            "Environment=XPRA_BROWSER_ALPHA_FIX=0",
            "Environment=XPRA_VIDEO_SUBREGION=0",
            "Environment=XPRA_MAX_NONVIDEO_PIXELS=2097152",
            "Environment=XPRA_SCROLL_MIN_PERCENT=20",
            "Environment=XPRA_BATCH_MIN_DELAY=2",
            "Environment=XPRA_BATCH_START_DELAY=4",
            "Environment=XPRA_BATCH_MAX_DELAY=16",
            "Environment=XPRA_REFRESH_ENCODINGS=rgb24,rgb32",
            "Environment=XPRA_WEBP_EFFICIENCY_CUTOFF=0",
            "Environment=XPRA_SOCKET_NODELAY=1",
            "Environment=XPRA_SOCKET_CORK=0",
            "EnvironmentFile=-/etc/devinfra/xpra.env",
            "ExecStop=-/usr/local/bin/app-ctl stop-all",
            "TimeoutStopSec=25",
        ):
            self.assertIn(flag, unit, f"Missing hardened/perf flag {flag} in xpra@.service")
        self.assertNotIn("--video-encoders=none", unit)
        self.assertNotIn("--csc-modules=none", unit)
        self.assertNotIn("--dbus-proxy", unit)
        # Strictly loopback-only authenticated TCP bind on non-colliding port 14599 (never 14500 system xpra.socket or 0.0.0.0 / *)
        self.assertNotIn(":14500", unit)
        self.assertNotIn("--bind-tcp=0.0.0.0", unit)
        self.assertNotIn("--bind-tcp=*", unit)
        self.assertNotIn("--bind-tcp=:", unit)
        self.assertNotIn("EnvironmentFile=-%h/", unit)

        xorg_conf = (REPO_ROOT / "vm/guest/xpra/xorg.conf").read_text(encoding="utf-8")
        for token in (
            'Driver "dummy"',
            "DacSpeed 30000",
            'Option "ConstantDPI" "true"',
            'Option "GLXVBlank" "false"',
            "VideoRam 384000",
            'Option "ReducedBlanking" "true"',
            'Option "DontVTSwitch" "true"',
            'Option "AutoAddDevices" "false"',
            'Option "AutoEnableDevices" "false"',
            '"2560x1600"',
            '"2048x1280"',
            '"1600x1000"',
            '"1707x1067"',
        ):
            self.assertIn(token, xorg_conf, f"Missing {token} in vm/guest/xpra/xorg.conf")
        self.assertNotIn('Driver "void"', xorg_conf, "Ubuntu 24.04 removed xserver-xorg-input-void")

        app_ps1 = (REPO_ROOT / "app-ctl.ps1").read_text(encoding="utf-8")
        self.assertIn("Ensure-DevSshConfig", app_ps1)
        self.assertIn("Resolve-XpraPerfProfile", app_ps1)
        self.assertIn("Start-XpraSshTunnel", app_ps1)
        self.assertIn("Stop-XpraTunnelProcess", app_ps1)
        self.assertIn("Get-GuestXpraTunnelAuth", app_ps1)
        self.assertIn("Write-XpraAuthTokenFile", app_ps1)
        self.assertIn("Test-XpraTunnelEndToEnd", app_ps1)
        self.assertIn("Test-LocalTcpPortListening", app_ps1)
        self.assertIn("GetActiveTcpListeners", app_ps1)
        self.assertIn("ExitOnForwardFailure=yes", app_ps1)
        self.assertIn("IPQoS=lowdelay", app_ps1)
        self.assertIn("exec sleep 2147483647", app_ps1)
        self.assertIn('"-n", "-tt", "-q"', app_ps1)
        self.assertIn('"-N", "-T"', app_ps1)
        self.assertIn(":127.0.0.1:14599", app_ps1)
        self.assertIn("--password-file=", app_ps1)
        self.assertIn("tcp://127.0.0.1:", app_ps1)
        self.assertIn("retrying automatically with classic ssh:// transport", app_ps1)
        self.assertIn("ssh -F $sshCfgSafe", app_ps1)
        self.assertIn("--ssh=$sshCmd", app_ps1)
        self.assertIn("--title=@title@ $titleSuffix", app_ps1)
        self.assertIn("--video-decoders=$($perf.VideoDecoders)", app_ps1)
        self.assertIn("--csc-modules=libyuv,cython", app_ps1)
        self.assertIn("--encodings=$($perf.Encodings)", app_ps1)
        self.assertIn("--keyboard-layout=$($perf.KeyboardLayout)", app_ps1)
        self.assertNotIn("--keyboard-options=grp:alt_shift_toggle", app_ps1)
        self.assertIn("Grant-XpraForegroundPermission", app_ps1)
        self.assertIn("AllowSetForegroundWindow", app_ps1)
        self.assertIn("AllowSetForegroundWindow([uint32]$ProcessId)", app_ps1)
        self.assertNotIn("0xFFFFFFFF", app_ps1)
        self.assertNotIn("ASFW_ANY", app_ps1)
        self.assertIn("XPRA_SCROLL_ENCODING", app_ps1)
        self.assertIn("XPRA_B_FRAMES", app_ps1)
        self.assertIn("XPRA_SOCKET_NODELAY", app_ps1)
        self.assertIn("XPRA_ALPHA", app_ps1)
        self.assertIn("XPRA_OPENGL_SCALING_FILTER", app_ps1)
        self.assertIn('"bilinear"', app_ps1)
        self.assertIn("Set-XpraLowLatencyProcess", app_ps1)
        self.assertIn("SetProcessInformation", app_ps1)
        self.assertIn("PROCESS_POWER_THROTTLING_IGNORE_TIMER_RESOLUTION", app_ps1)
        self.assertIn("--opengl=$GlMode", app_ps1)
        self.assertIn('"noprobe"', app_ps1)
        self.assertIn("XDG_CACHE_HOME", app_ps1)
        self.assertIn("--desktop-scaling=$($perf.DesktopScaling)", app_ps1)
        self.assertIn("--compress=$($perf.Compress)", app_ps1)
        self.assertIn("--refresh-rate=$($perf.RefreshRate)", app_ps1)
        self.assertIn("--min-speed=$($perf.MinSpeed)", app_ps1)
        self.assertIn("--quality=$($perf.Quality)", app_ps1)
        self.assertIn("--min-quality=$($perf.MinQuality)", app_ps1)
        self.assertIn("--auto-refresh-delay=$($perf.AutoRefreshDelay)", app_ps1)
        self.assertIn("--bandwidth-detection=no", app_ps1)
        self.assertIn("--bandwidth-limit=0", app_ps1)
        self.assertIn("--video-scaling=off", app_ps1)
        self.assertIn("ProcessPriorityClass]::AboveNormal", app_ps1)
        self.assertIn("--clipboard=no", app_ps1)
        self.assertIn("--clipboard-direction=both", app_ps1)
        self.assertIn("--local-clipboard=CLIPBOARD", app_ps1)
        self.assertIn("--remote-clipboard=CLIPBOARD", app_ps1)
        self.assertIn('"fix-clipboard"', app_ps1)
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
        self.assertIn("ConvertTo-Win32ArgString", app_ps1)
        self.assertNotIn("& $xpraExe @xpraArgs", app_ps1)
        self.assertIn("$AppArgs", app_ps1)

        common_ps1 = (REPO_ROOT / "vm/host/lib-common.ps1").read_text(encoding="utf-8")
        self.assertIn("StrictHostKeyChecking accept-new", common_ps1)
        self.assertIn("aes128-gcm@openssh.com", common_ps1)
        self.assertIn("Compression no", common_ps1)
        self.assertIn("function Resolve-XpraPerfProfile", common_ps1)
        self.assertIn('"noprobe"', common_ps1)
        self.assertIn("XPRA_REFRESH_RATE", common_ps1)
        self.assertIn("XPRA_COMPRESS", common_ps1)
        self.assertIn("XPRA_VIDEO_DECODERS", common_ps1)
        self.assertIn("XPRA_ENCODINGS", common_ps1)
        self.assertIn("all,no-mf,no-gstreamer", common_ps1)
        self.assertIn("enc=${encoding};gl=${openglMode};vd=${videoDecoders}", common_ps1)
        self.assertIn("encs=${encodings};kb=${keyboardLayout}", common_ps1)
        self.assertIn('$encodings   = "scroll,rgb,png"', common_ps1)
        self.assertIn('$encodings   = "scroll,rgb,png,h264"', common_ps1)
        self.assertIn("KeyboardLayout   = $keyboardLayout", common_ps1)

        # Bug #1 contract: client advertises png (window-icon=png) while server omits png (0 PNG window frames)
        srv_enc_match = re.search(r"--encodings=([^\s\\]+)", unit)
        self.assertIsNotNone(srv_enc_match, "Missing --encodings= flag in vm/guest/systemd/xpra@.service")
        srv_encs = [x.strip() for x in srv_enc_match.group(1).split(",") if x.strip()]
        self.assertNotIn("png", srv_encs, "Server xpra@.service must NOT include png in --encodings (0 PNG window frames)")
        ud_text = (REPO_ROOT / "vm/guest/cloud-init/user-data.tmpl").read_text(encoding="utf-8")
        self.assertIn("__B64_XPRA_SERVICE__", ud_text)
        self.assertIsNone(
            re.search(r"--encodings=[^\s'\"]*png", ud_text),
            "user-data.tmpl must NOT enable png in server --encodings",
        )
        self.assertIn("all,no-mf", common_ps1)
        self.assertIn("enc=${encoding};gl=${openglMode};vd=${videoDecoders}", common_ps1)
        self.assertIn('$scaling     = "1.6"', common_ps1)
        self.assertIn('$quality     = "90"', common_ps1)
        self.assertIn('$minQuality  = "80"', common_ps1)
        self.assertIn('$autoRefresh = "0.25"', common_ps1)
        self.assertIn("function Get-FreeLocalTcpPort", common_ps1)
        self.assertIn('"fast"', common_ps1)
        self.assertIn('"sharp"', common_ps1)
        self.assertIn('*S-1-5-32-545', common_ps1)
        self.assertIn("*S-1-1-0", common_ps1)
        self.assertIn("Get-ShortOrNormalPath", common_ps1)
        self.assertIn("Resolve-LiveHyperVDataDir", common_ps1)
        self.assertIn("Ensure-UsableSshKey", common_ps1)
        self.assertIn("Test-IsPureAscii", common_ps1)
        self.assertIn("ConvertTo-Win32ArgString", common_ps1)
        self.assertIn("function Invoke-VmSshInteractive", common_ps1)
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
        self.assertIn("BROWSER=/usr/local/bin/devinfra-open-url", guest_appctl)
        self.assertIn("--new-instance", guest_appctl)
        self.assertIn("OPENED_TAB", guest_appctl)
        self.assertIn("DBUS_SESSION_BUS_ADDRESS=${DBUS_SESSION_BUS_ADDRESS}", guest_appctl)
        self.assertIn("Could not open new tab in running Waterfox", guest_appctl)
        self.assertIn("ensure_keyboard_layouts", guest_appctl)
        self.assertIn("grp:alt_shift_toggle", guest_appctl)
        self.assertNotIn('"--no-remote"', guest_appctl)
        for sub in ("launch|run", "restart", "logs", "apps", "list", "stop", "stop-all", "clients"):
            self.assertIn(f"{sub})", guest_appctl)

        app_inst = (REPO_ROOT / "vm/guest/bin/devinfra-app-install.sh").read_text(encoding="utf-8")
        self.assertIn('APPS_DIR="/etc/devinfra/apps.d"', app_inst)
        self.assertIn("--disable-dev-shm-usage", app_inst)
        self.assertIn("detect_bin_from_package", app_inst)
        self.assertIn("is_helper_bin_name", app_inst)
        self.assertIn("list_package_candidate_bins", app_inst)
        self.assertIn("for known in studio studio.sh", app_inst)
        self.assertIn('chmod 0755 "$TMP_DIR"', app_inst)
        self.assertIn("local run_as_dev=1", app_inst)
        self.assertIn("--as-root)", app_inst)
        self.assertIn("runuser -u dev", app_inst)
        for sub in ("apt", "deb", "script", "register", "remove", "list", "wizard"):
            self.assertIn(f"{sub})", app_inst)

        run_ps1 = (REPO_ROOT / "run-env.ps1").read_text(encoding="utf-8")
        self.assertIn('"resume"', run_ps1)
        self.assertIn('"doctor"', run_ps1)
        self.assertIn('"exec"', run_ps1)
        self.assertIn("Doctor summary:", run_ps1)
        self.assertIn("host.vm-datadir", run_ps1)
        self.assertIn("host.key-duplicates", run_ps1)
        self.assertIn("host.hv-guest-svc", run_ps1)
        self.assertIn("guest.ssh-dev", run_ps1)
        self.assertIn("guest.priv-boundary", run_ps1)
        self.assertIn("guest.lan-guard", run_ps1)
        self.assertIn("VM_BLOCK_HOST_LAN", run_ps1)
        self.assertIn("VM_DISABLE_IPV6", run_ps1)
        self.assertIn("VM_KEYBOARD_LAYOUTS", run_ps1)
        self.assertIn("guest.default-browser", run_ps1)
        self.assertIn('os.path.realpath("/usr/bin/x-www-browser")', run_ps1)
        self.assertIn("guest.clock", run_ps1)
        self.assertIn("guest.disk", run_ps1)
        self.assertIn("guest.ubuntu-vpn", run_ps1)
        self.assertIn("guest.ipv6", run_ps1)
        self.assertIn("guest.keyboard", run_ps1)
        self.assertIn("/usr/local/sbin/vpn-ctl", run_ps1)
        self.assertIn("CONFIGURED_DEFAULT_BROWSER", run_ps1)
        self.assertIn("CONFIGURED_IPV6_HARDENING", run_ps1)
        self.assertIn("CONFIGURED_KEYBOARD_LAYOUTS", run_ps1)
        self.assertIn("91-devinfra-ipv6.conf", run_ps1)
        self.assertIn("x11-xkb-utils", run_ps1)
        self.assertIn("Disable-VMIntegrationService", run_ps1)
        self.assertIn("merge_mimeapps", run_ps1)
        self.assertIn("inst_res.returncode == 0", run_ps1)
        self.assertIn('if shutil.which("update-desktop-database"):', run_ps1)
        self.assertIn('if shutil.which("update-alternatives"):', run_ps1)
        self.assertIn("except FileNotFoundError:", run_ps1)
        self.assertIn('"sync-guest"', run_ps1)
        self.assertIn("Invoke-VmSshInteractive", run_ps1)
        self.assertIsNone(
            re.search(r"\$\w+\s*=\s*Invoke-VmSshInteractive", run_ps1),
            "Interactive SSH must never be assigned to a variable (PowerShell redirects stdout into the variable and hangs the shell)",
        )
        self.assertIn("SYNC_GUEST_OK", run_ps1)
        self.assertIn("os.path.samefile(shadow_unit, canonical_xpra_unit)", run_ps1)
        self.assertIn("REMOVED_SHADOW_UNIT", run_ps1)
        self.assertIn("CONFIGURED_SSH_TUNNEL", run_ps1)
        self.assertIn("PermitOpen 127.0.0.1:14599", run_ps1)
        self.assertIn("reset-failed", run_ps1)
        self.assertIn("RESTARTING_XPRA", run_ps1)
        self.assertIn("90-devinfra-bbr.conf", run_ps1)
        self.assertIn("net.core.default_qdisc=fq", run_ps1)
        self.assertIn("net.ipv4.tcp_congestion_control=bbr", run_ps1)
        self.assertIn('"tc", "qdisc", "replace", "dev", primary_iface, "root", "fq"', run_ps1)
        self.assertIn("net.ipv4.tcp_slow_start_after_idle=0", run_ps1)
        self.assertIn("net.ipv4.tcp_autocorking=0", run_ps1)
        self.assertIn("90-devinfra-nice.conf", run_ps1)
        self.assertIn("--nice=25:25", run_ps1)
        self.assertIn("90-devinfra-preempt.cfg", run_ps1)
        self.assertIn("xpra.socket", run_ps1)
        self.assertIn("/etc/devinfra/xpra-xorg.conf", run_ps1)
        self.assertIn("/usr/local/bin/devinfra-xpra-xserver", run_ps1)
        self.assertIn("xserver-xorg-core", run_ps1)
        self.assertIn("Default_keyring.keyring", run_ps1)
        self.assertIn("Run '.\\run-env.ps1 destroy' first to recreate from scratch", run_ps1)

        # Verify all embedded Python heredocs in run-env.ps1 compile cleanly
        py_blocks = re.findall(r"\$py(?:Doc|Exec|Sync)\s*=\s*@'\r?\n(.*?)\r?\n'@", run_ps1, flags=re.S)
        self.assertEqual(len(py_blocks), 3, "Expected $pyDoc, $pyExec, and $pySync blocks in run-env.ps1")
        for idx, block in enumerate(py_blocks):
            compile(block, f"run-env.ps1:py_block_{idx}", "exec")

        # Verify embedded bash heredoc in run-env.ps1 (resume) passes bash -n
        sh_blocks = re.findall(r"\$resumeSh\s*=\s*@'\r?\n(.*?)\r?\n'@", run_ps1, flags=re.S)
        self.assertEqual(len(sh_blocks), 1, "Expected $resumeSh bash block in run-env.ps1")
        sh_res = subprocess.run(["bash", "-n"], input=sh_blocks[0], capture_output=True, text=True)
        self.assertEqual(sh_res.returncode, 0, f"bash -n failed for $resumeSh:\n{sh_res.stderr}")

    def test_hyperv_and_image_p0_2_st4_st6_contracts(self):
        hv = (REPO_ROOT / "vm/host/lib-hyperv.ps1").read_text(encoding="utf-8")
        self.assertIn("-Generation 2", hv)
        self.assertIn("-SecureBootTemplate MicrosoftUEFICertificateAuthority", hv)
        self.assertIn("-DynamicMemoryEnabled $true", hv)
        self.assertIn("Disable-VMIntegrationService", hv)
        self.assertIn("Guest Service Interface", hv)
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
        self.assertIn("__VM_DISABLE_IPV6__", img)
        self.assertIn("__VM_KEYBOARD_LAYOUTS__", img)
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
        self.assertIn("ConvertTo-Win32ArgString", file_ctl)
        self.assertIn("Start-Process -FilePath $scp.Source", file_ctl)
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
        self.assertTrue((REPO_ROOT / "docs/PROJECT-PASSPORT.md").is_file())
        self.assertTrue((REPO_ROOT / "docs/NESTED-VIRTUALIZATION-KVM.md").is_file())
        self.assertTrue((REPO_ROOT / "docs/ANDROID-STUDIO-GUIDE.md").is_file())
        if (REPO_ROOT / "archive").is_dir():
            self.assertTrue((REPO_ROOT / "archive/README.md").is_file())
        self.assertFalse((REPO_ROOT / "Dockerfile").exists(), "Legacy Dockerfile should be archived under archive/")
        self.assertFalse((REPO_ROOT / "docker-compose.yaml").exists(), "Legacy docker-compose.yaml should be archived under archive/")
        self.assertFalse((REPO_ROOT / "unpack-build.ps1").exists(), "Legacy v2 unpack-build.ps1 should be archived under archive/")
        self.assertFalse((REPO_ROOT / "download-build.html").exists(), "Legacy v2 download-build.html should be archived under archive/")
        self.assertFalse((REPO_ROOT / "public/download-build.html").exists(), "Legacy v2 public/download-build.html should be removed")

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
                    self.assertFalse(name.startswith("archive/"), name)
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


    def test_devinfra_app_install_opt_and_desktop_detection(self):
        """V3 functional regression: /opt packages (asfp/JetBrains/Chrome), postinst unpacks, and Exec=sh -c."""
        script = (REPO_ROOT / "vm/guest/bin/devinfra-app-install.sh").read_text(encoding="utf-8")
        self.assertIn("apt_update_resilient", script)
        self.assertIn("prompt_fallback_bin", script)
        self.assertIn("is_ignored_opt_subpath", script)

        bash_test = r'''
set -euo pipefail
WORK="$(mktemp -d /tmp/devinfra-inst-test.XXXXXX)"
export DEVINFRA_OPT_ROOT="$WORK/opt"
OPT1="$WORK/opt/test-asfp-$$"
OPT2="$WORK/opt/test-vendor-$$"
eval "$(sed -n '1,/^subcmd=/ { /^subcmd=/d; p; }' vm/guest/bin/devinfra-app-install.sh)"
trap 'rm -rf "$WORK"' EXIT

assert_eq() {
  local actual="$1" expected="$2" label="$3"
  if [[ "$actual" != "$expected" ]]; then
    echo "FAIL [$label]: expected='$expected' actual='$actual'" >&2
    exit 1
  fi
}

# 1. /opt/<app>/bin/* via dpkg -L (skips fsnotifier/format.sh, finds studio.sh then prefers studio)
mkdir -p "$OPT1/bin" "$OPT1/jbr/bin"
for f in fsnotifier format.sh inspect.sh studio.sh; do
  printf '#!/bin/sh\necho ok\n' > "$OPT1/bin/$f"
  chmod +x "$OPT1/bin/$f"
done
printf '#!/bin/sh\necho jbr\n' > "$OPT1/jbr/bin/java"
chmod +x "$OPT1/jbr/bin/java"
dpkg() {
  printf '%s\n' "$OPT1" "$OPT1/bin" "$OPT1/jbr/bin/java" "$OPT1/bin/fsnotifier" "$OPT1/bin/format.sh" "$OPT1/bin/studio.sh"
}
assert_eq "$(detect_bin_from_package devinfra-asfp-alias devinfra-asfp-pkg)" "$OPT1/bin/studio.sh" "opt-studio-sh"

printf '#!/bin/sh\necho native\n' > "$OPT1/bin/studio"
chmod +x "$OPT1/bin/studio"
dpkg() {
  printf '%s\n' "$OPT1/bin/fsnotifier" "$OPT1/bin/studio.sh" "$OPT1/bin/studio"
}
assert_eq "$(detect_bin_from_package devinfra-asfp-alias devinfra-asfp-pkg)" "$OPT1/bin/studio" "opt-studio-native"

# 2. postinst-unpacked /opt binary NOT in dpkg -L (discovered via new_bins_list; avoid colliding with runner's /usr/bin/google-chrome-stable)
mkdir -p "$OPT2/chrome"
printf '#!/bin/sh\necho chrome\n' > "$OPT2/chrome/google-chrome"
chmod +x "$OPT2/chrome/google-chrome"
printf '%s\n' "$OPT2/chrome/google-chrome" > "$WORK/new_bins"
dpkg() { return 0; }
assert_eq "$(detect_bin_from_package devinfra-chrome-alias devinfra-chrome-pkg "" "$WORK/new_bins")" "$OPT2/chrome/google-chrome" "opt-postinst-new-bins"

# 3. .desktop Exec=sh -c unwrapping and rejection of bare /bin/sh
cat > "$WORK/wrapped.desktop" <<EOF
[Desktop Entry]
Exec=/bin/sh -c '"$OPT1/bin/studio" %f'
EOF
assert_eq "$(extract_desktop_exec_bin "$WORK/wrapped.desktop")" "$OPT1/bin/studio" "desktop-exec-sh-c"

cat > "$WORK/baresh.desktop" <<EOF
[Desktop Entry]
Exec=/bin/sh
EOF
if extract_desktop_exec_bin "$WORK/baresh.desktop" >/dev/null 2>&1; then
  echo "FAIL: bare /bin/sh should be rejected" >&2
  exit 1
fi
'''
        res = subprocess.run(
            ["bash", "-c", bash_test],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
        )
        self.assertEqual(res.returncode, 0, f"Functional bash test failed:\n{res.stdout}\n{res.stderr}")

    def test_devinfra_open_url_vpn_guard_behavior(self):
        """V3 functional regression: default browser URL validation, zero-sudo VPN probe, zenity flags, and cancel/accept flow."""
        desktop = (REPO_ROOT / "vm/guest/desktop/devinfra-waterfox-guard.desktop").read_text(encoding="utf-8")
        self.assertIn("Exec=/usr/local/bin/devinfra-open-url %u", desktop)
        self.assertIn("x-scheme-handler/http", desktop)
        self.assertIn("x-scheme-handler/https", desktop)

        bash_test = r'''
set -euo pipefail
source vm/guest/bin/devinfra-open-url

WORK="$(mktemp -d /tmp/devinfra-openurl-test.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

# 1. URL validation (including local file starting with '-')
[[ "$(normalize_and_validate_url 'https://developer.android.com/studio?a=1&b=2')" == 'https://developer.android.com/studio?a=1&b=2' ]]
printf '<html>ok</html>' > "$WORK/page.html"
[[ "$(normalize_and_validate_url "$WORK/page.html")" == "file://${WORK}/page.html" ]]
printf '<html>dash</html>' > "$WORK/-report.html"
(cd "$WORK" && [[ "$(normalize_and_validate_url '-report.html')" == "file://${WORK}/-report.html" ]])
if normalize_and_validate_url 'javascript:alert(1)' >/dev/null 2>&1; then
  echo "FAIL: javascript: scheme must be rejected" >&2
  exit 1
fi

# 2. Zero-sudo VPN probe: ACTIVE (host-vpn or devinfra-vpn + sing-tun)
systemctl() {
  [[ "${3:-}" == "host-vpn.service" ]] && return 0
  return 3
}
ip() {
  printf '1: lo: <LOOPBACK>\n2: eth0: <UP>\n3: sing-tun: <POINTOPOINT,UP>\n'
}
state="$(detect_guest_vpn_state)"
[[ "$state" == ACTIVE\|*host-vpn.service*sing-tun* ]]

# 3. Zero-sudo VPN probe: NOT_DETECTED when neither service nor TUN exists
systemctl() { return 3; }
ip() { printf '1: lo: <LOOPBACK>\n2: eth0: <UP>\n'; }
state_off="$(detect_guest_vpn_state)"
[[ "$state_off" == NOT_DETECTED\|* ]]

# 4. Dialog text includes URL, VPN status, and both Windows + workstation verification hints
body="$(build_dialog_text 'https://example.com/?x=1&y=2' 'NOT_DETECTED' 'no TUN')"
[[ "$body" == *"https://example.com/?x=1&y=2"* ]]
[[ "$body" == *"WARNING: ubuntu-vpn tunnel NOT detected"* ]]
[[ "$body" == *"vpn-ctl.ps1 status"* ]]
[[ "$body" == *"sudo vpn-ctl status"* ]]

# 5. Mock zenity verifies --no-markup, --default-cancel, display error vs cancel
mkdir -p "$WORK/bin"
cat > "$WORK/bin/zenity" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$ZENITY_ARGS_OUT"
if [[ -n "${ZENITY_STDERR:-}" ]]; then
  printf '%s\n' "$ZENITY_STDERR" >&2
fi
exit "${ZENITY_RC:-0}"
EOF
chmod +x "$WORK/bin/zenity"
export PATH="$WORK/bin:$PATH"
export ZENITY_ARGS_OUT="$WORK/zenity.args"

export ZENITY_RC=1 ZENITY_STDERR=""
rc=0
confirm_open_url 'https://example.com/?a=1&b=2' 'NOT_DETECTED' 'no TUN' || rc=$?
[[ "$rc" -eq 1 ]]
grep -qx -- '--no-markup' "$WORK/zenity.args"
grep -qx -- '--default-cancel' "$WORK/zenity.args"

export ZENITY_RC=1 ZENITY_STDERR="Gtk-WARNING: cannot open display: :100"
rc=0
confirm_open_url 'https://example.com/?a=1&b=2' 'ACTIVE' 'iface=sing-tun' 2>/dev/null || rc=$?
[[ "$rc" -eq 2 ]]

export ZENITY_RC=0 ZENITY_STDERR=""
confirm_open_url 'https://example.com/?a=1&b=2' 'ACTIVE' 'service=devinfra-vpn.service, iface=sing-tun'
grep -qx -- '--no-markup' "$WORK/zenity.args"
if grep -qx -- '--default-cancel' "$WORK/zenity.args"; then
  echo "FAIL: --default-cancel should not be set when VPN is ACTIVE" >&2
  exit 1
fi

# 6. open_in_waterfox delegates to app-ctl and surfaces warning dialog on launch failure
cat > "$WORK/bin/mock-app-ctl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$APPCTL_ARGS_OUT"
if [[ "${APPCTL_FAIL:-0}" -eq 1 ]]; then
  echo "ERROR: Could not open new tab in running Waterfox" >&2
  exit 1
fi
echo "OPENED_TAB"
EOF
chmod +x "$WORK/bin/mock-app-ctl"
export APP_CTL_BIN="$WORK/bin/mock-app-ctl"
export APPCTL_ARGS_OUT="$WORK/appctl.args"

export APPCTL_FAIL=0
open_in_waterfox 'https://example.com/docs'
grep -qx -- 'launch' "$WORK/appctl.args"
grep -qx -- 'waterfox' "$WORK/appctl.args"
grep -qx -- 'https://example.com/docs' "$WORK/appctl.args"

export APPCTL_FAIL=1 ZENITY_RC=0 ZENITY_STDERR=""
rc=0
open_in_waterfox 'https://example.com/docs' 2>/dev/null || rc=$?
[[ "$rc" -eq 1 ]]
grep -qx -- '--warning' "$WORK/zenity.args"
grep -qx -- '--no-markup' "$WORK/zenity.args"
'''
        res = subprocess.run(
            ["bash", "-c", bash_test],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
        )
        self.assertEqual(res.returncode, 0, f"Functional devinfra-open-url test failed:\n{res.stdout}\n{res.stderr}")

    def test_xpra_xserver_wrapper_xdummy_and_fallback(self):
        """V3 functional regression: Xorg Xdummy -displayfd probe, exec forwarding, Xvfb fallback, and backend override."""
        bash_test = r'''
set -euo pipefail
WORK="$(mktemp -d /tmp/devinfra-xserver-test.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

export XDG_RUNTIME_DIR="$WORK/run"
mkdir -p "$XDG_RUNTIME_DIR" "$WORK/bin"
printf 'dummy\n' > "$WORK/dummy_drv.so"
cp vm/guest/xpra/xorg.conf "$WORK/xorg.conf"

cat > "$WORK/bin/mock-xorg-ok" <<'EOF'
#!/usr/bin/env bash
for ((i=1; i<=$#; i++)); do
  if [[ "${!i}" == "-displayfd" ]]; then
    j=$((i + 1))
    fd="${!j}"
    printf '199\n' >&"$fd"
    sleep 5
    exit 0
  fi
done
printf 'XORG_EXEC %s\n' "$*"
EOF
chmod +x "$WORK/bin/mock-xorg-ok"

cat > "$WORK/bin/mock-xorg-fail" <<'EOF'
#!/usr/bin/env bash
echo "(EE) Fatal server error: xf86OpenConsole failed" >&2
exit 1
EOF
chmod +x "$WORK/bin/mock-xorg-fail"

cat > "$WORK/bin/mock-xvfb" <<'EOF'
#!/usr/bin/env bash
printf 'XVFB_EXEC %s\n' "$*"
EOF
chmod +x "$WORK/bin/mock-xvfb"

# 1. Working non-root Xorg passes -displayfd probe and execs Xorg with DOUBLE-BUFFER + xorg.conf
out_ok="$(
  DEVINFRA_XORG_BIN="$WORK/bin/mock-xorg-ok" \
  DEVINFRA_XVFB_BIN="$WORK/bin/mock-xvfb" \
  DEVINFRA_DUMMY_DRV="$WORK/dummy_drv.so" \
  DEVINFRA_XORG_CONF="$WORK/xorg.conf" \
  XPRA_XSERVER_BACKEND="auto" \
  vm/guest/bin/devinfra-xpra-xserver -auth /tmp/xauth :100
)"
[[ "$out_ok" == XORG_EXEC* ]]
[[ "$out_ok" == *"-noreset -novtswitch -nolisten tcp -bs"* ]]
[[ "$out_ok" == *"+extension DOUBLE-BUFFER"* ]]
[[ "$out_ok" == *"-config $WORK/xorg.conf"* ]]
[[ "$out_ok" == *"-auth /tmp/xauth :100"* ]]

# 2. Failing Xorg probe falls back cleanly to Xvfb with DOUBLE-BUFFER and 3840x2160x24
out_fb="$(
  DEVINFRA_XORG_BIN="$WORK/bin/mock-xorg-fail" \
  DEVINFRA_XVFB_BIN="$WORK/bin/mock-xvfb" \
  DEVINFRA_DUMMY_DRV="$WORK/dummy_drv.so" \
  DEVINFRA_XORG_CONF="$WORK/xorg.conf" \
  XPRA_XSERVER_BACKEND="auto" \
  vm/guest/bin/devinfra-xpra-xserver -auth /tmp/xauth :100 2>"$WORK/fb.err"
)"
[[ "$out_fb" == XVFB_EXEC* ]]
[[ "$out_fb" == *"-screen 0 3840x2160x24"* ]]
[[ "$out_fb" == *"+extension DOUBLE-BUFFER"* ]]
[[ "$out_fb" == *"-nolisten tcp -noreset -bs"* ]]
[[ "$out_fb" == *"-auth /tmp/xauth :100"* ]]
grep -q "Falling back to Xvfb" "$WORK/fb.err"

# 3. Explicit XPRA_XSERVER_BACKEND=xvfb bypasses Xorg completely
out_force="$(
  DEVINFRA_XORG_BIN="$WORK/bin/mock-xorg-ok" \
  DEVINFRA_XVFB_BIN="$WORK/bin/mock-xvfb" \
  DEVINFRA_DUMMY_DRV="$WORK/dummy_drv.so" \
  DEVINFRA_XORG_CONF="$WORK/xorg.conf" \
  XPRA_XSERVER_BACKEND="xvfb" \
  vm/guest/bin/devinfra-xpra-xserver :100
)"
[[ "$out_force" == XVFB_EXEC*":100" ]]
'''
        res = subprocess.run(
            ["bash", "-c", bash_test],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
        )
        self.assertEqual(res.returncode, 0, f"Functional devinfra-xpra-xserver test failed:\n{res.stdout}\n{res.stderr}")

    def test_run_env_exec_py_argv_regression(self):
        """Bug #3 regression: run-env.ps1 exec $pyExec decodes sys.argv[2] (cmd) and sys.argv[3] (DISPLAY), never sys.argv[1] ($pyExecB64)."""
        run_ps1 = (REPO_ROOT / "run-env.ps1").read_text(encoding="utf-8")
        m = re.search(r"\$pyExec\s*=\s*@'\r?\n(.*?)\r?\n'@", run_ps1, flags=re.S)
        self.assertIsNotNone(m, "Missing $pyExec block in run-env.ps1")
        py_exec = m.group(1)
        self.assertIn("sys.argv[2]", py_exec)
        self.assertIn("sys.argv[3]", py_exec)

        py_b64 = base64.b64encode(py_exec.replace("\r\n", "\n").encode("utf-8")).decode("ascii")
        cmd_b64 = base64.b64encode(b'printf "OK|%s|%s\\n" "${DISPLAY:-}" "${BROWSER:-}"').decode("ascii")
        wrapper = "import base64,sys; exec(base64.b64decode(sys.argv[1]))"

        # 1. Dev user path with DISPLAY=:100
        res_dev = subprocess.run(
            ["python3", "-c", wrapper, py_b64, cmd_b64, ":100"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(res_dev.returncode, 0, f"run-env exec dev path failed:\n{res_dev.stderr}")
        self.assertEqual(res_dev.stdout.strip(), "OK|:100|/usr/local/bin/devinfra-open-url")

        # 2. Admin path with empty DISPLAY argument (and omitted optional arg)
        for extra in ([""], []):
            env_clean = dict(os.environ)
            env_clean.pop("DISPLAY", None)
            env_clean.pop("BROWSER", None)
            res_adm = subprocess.run(
                ["python3", "-c", wrapper, py_b64, cmd_b64] + extra,
                capture_output=True,
                text=True,
                env=env_clean,
            )
            self.assertEqual(res_adm.returncode, 0, f"run-env exec admin path failed:\n{res_adm.stderr}")
            self.assertEqual(res_adm.stdout.strip(), "OK||")


if __name__ == "__main__":
    unittest.main()
