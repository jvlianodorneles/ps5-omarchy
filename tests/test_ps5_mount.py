import importlib.util
import json
import os
import re
import tempfile
import unittest
from unittest import mock

SCRIPT_PATH = os.path.abspath(
    os.path.join(os.path.dirname(__file__), "..", "scripts", "ps5_mount.py")
)
SPEC = importlib.util.spec_from_file_location("ps5_mount", SCRIPT_PATH)
ps5_mount = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(ps5_mount)


class Ps5MountTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.fake_home = os.path.join(self.tmp.name, "home")
        self.fake_runtime = os.path.join(self.tmp.name, "runtime")
        os.makedirs(self.fake_home, mode=0o700)
        os.makedirs(self.fake_runtime, mode=0o700)
        self.env_patch = mock.patch.dict(
            os.environ,
            {
                "HOME": self.fake_home,
                "XDG_RUNTIME_DIR": self.fake_runtime,
            },
            clear=False,
        )
        self.env_patch.start()
        self.home_patch = mock.patch.object(ps5_mount, "home_dir", return_value=self.fake_home)
        self.home_patch.start()

    def tearDown(self):
        self.home_patch.stop()
        self.env_patch.stop()
        self.tmp.cleanup()

    def test_validate_host(self):
        self.assertEqual(ps5_mount.validate_host("192.168.1.50"), "192.168.1.50")
        self.assertEqual(ps5_mount.validate_host("ps5.local"), "ps5.local")
        self.assertEqual(ps5_mount.validate_host("[fe80::1]"), "fe80::1")
        for bad in ["", "-oProxyCommand=id", "192.168.1.50;id", "user@192.168.1.50", "http://192.168.1.50", "a" * 254]:
            with self.assertRaises(ps5_mount.BackendError):
                ps5_mount.validate_host(bad)

    def test_validate_port(self):
        self.assertEqual(ps5_mount.validate_port(1337), 1337)
        self.assertEqual(ps5_mount.validate_port("2121"), 2121)
        self.assertEqual(ps5_mount.validate_port(65535), 65535)
        for bad in [0, -1, 65536, "abc", True, None]:
            with self.assertRaises(ps5_mount.BackendError):
                ps5_mount.validate_port(bad)

    def test_normalize_mount_path_and_symlink_rejection(self):
        abs_p, disp = ps5_mount.normalize_mount_path("~/ps5")
        self.assertEqual(abs_p, os.path.join(self.fake_home, "ps5"))
        self.assertEqual(disp, "~/ps5")

        abs_p2, disp2 = ps5_mount.normalize_mount_path(os.path.join(self.fake_home, "Mounts", "ps5"))
        self.assertEqual(abs_p2, os.path.join(self.fake_home, "Mounts", "ps5"))
        self.assertEqual(disp2, "~/Mounts/ps5")

        for bad in ["~", "/tmp/ps5", "~/../etc", "~/a/b\x00c"]:
            with self.assertRaises(ps5_mount.BackendError):
                ps5_mount.normalize_mount_path(bad)

        outside = os.path.join(self.tmp.name, "outside")
        os.makedirs(outside)
        symlink_mount = os.path.join(self.fake_home, "ps5-link")
        os.symlink(outside, symlink_mount)
        with self.assertRaises(ps5_mount.BackendError):
            ps5_mount.normalize_mount_path("~/ps5-link")

    def test_atomic_write_does_not_follow_symlink_victim(self):
        victim = os.path.join(self.tmp.name, "victim.txt")
        with open(victim, "w", encoding="utf-8") as f:
            f.write("must survive")

        state_dir = os.path.join(self.fake_home, ".local", "state", ps5_mount.PLUGIN_ID)
        os.makedirs(state_dir, mode=0o700)
        config_path = os.path.join(state_dir, "config.json")
        os.symlink(victim, config_path)

        # Reading a planted symlink must fail closed
        with self.assertRaises(ps5_mount.BackendError) as ctx:
            ps5_mount.load_config()
        self.assertEqual(ctx.exception.code, "unsafe_file")

        # Atomic write replaces the symlink rather than writing through it
        ps5_mount.save_config(
            {
                "version": 1,
                "activeProfileId": "ps5-test1234",
                "profiles": [
                    {
                        "id": "ps5-test1234",
                        "name": "PS5 etaHEN",
                        "host": "192.168.1.50",
                        "port": 1337,
                        "mountPath": "~/ps5",
                        "username": "anonymous",
                        "vfsCacheMode": "writes",
                        "autoOpen": False,
                        "notify": True,
                        "hasCustomPassword": False,
                    }
                ],
            }
        )
        self.assertFalse(os.path.islink(config_path))
        self.assertEqual(os.stat(config_path).st_mode & 0o777, 0o600)
        with open(victim, "r", encoding="utf-8") as f:
            self.assertEqual(f.read(), "must survive")

    def test_mountinfo_parsing_and_prefix_isolation(self):
        sample = (
            "100 25 0:50 / /home/u/ps5\\040drive rw - fuse.rclone ps5: rw\n"
            "101 25 0:51 / /home/u/ps5-backup rw - ext4 /dev/sda1 rw\n"
            "102 25 0:52 / /home/u/ps5 rw - fuse.rclone ps5: rw\n"
        ).encode("utf-8")
        with mock.patch.object(ps5_mount, "read_bounded_path", return_value=sample):
            mounts = ps5_mount.read_rclone_mounts()
        self.assertIn("/home/u/ps5", mounts)
        self.assertIn("/home/u/ps5 drive", mounts)
        self.assertNotIn("/home/u/ps5-backup", mounts)

    def test_mount_and_unmount_flows_with_secret_only_on_stdin(self):
        with mock.patch.object(ps5_mount, "keyring_store") as mock_store:
            saved = ps5_mount.handle_profile_save(
                {
                    "name": "PS5 Custom",
                    "host": "192.168.1.50",
                    "port": 2121,
                    "mountPath": "~/ps5",
                    "username": "ps5user",
                    "password": "super-secret-password",
                    "vfsCacheMode": "writes",
                    "autoOpen": False,
                }
            )
        pid = saved["activeProfileId"]
        mock_store.assert_called_once_with(pid, "super-secret-password")
        # Ensure password never lands in config.json
        cfg_file = os.path.join(self.fake_home, ".local", "state", ps5_mount.PLUGIN_ID, "config.json")
        with open(cfg_file, "r", encoding="utf-8") as f:
            raw_cfg = f.read()
        self.assertNotIn("super-secret-password", raw_cfg)

        # Fail fast if unreachable
        with mock.patch.object(ps5_mount, "check_dependencies", return_value=({}, [])):
            with mock.patch.object(ps5_mount, "tcp_probe", return_value=(False, 0, "refused")):
                with self.assertRaises(ps5_mount.BackendError) as ctx:
                    ps5_mount.handle_mount({"id": pid})
                self.assertEqual(ctx.exception.code, "unreachable")

        # Refuse non-empty mount directory
        mount_dir = os.path.join(self.fake_home, "ps5")
        os.makedirs(mount_dir, mode=0o700)
        with open(os.path.join(mount_dir, "keep.txt"), "w", encoding="utf-8") as f:
            f.write("local")
        with mock.patch.object(ps5_mount, "check_dependencies", return_value=({}, [])):
            with mock.patch.object(ps5_mount, "tcp_probe", return_value=(True, 2, "")):
                with self.assertRaises(ps5_mount.BackendError) as ctx:
                    ps5_mount.handle_mount({"id": pid})
                self.assertEqual(ctx.exception.code, "non_empty_dir")
        os.unlink(os.path.join(mount_dir, "keep.txt"))

        recorded_calls = []
        current_mounts = set()

        def fake_mounts():
            return set(current_mounts)

        def fake_run_bounded(argv, stdin_bytes=None, **kwargs):
            recorded_calls.append((argv, stdin_bytes))
            if argv[0] == ps5_mount.BIN_RCLONE and argv[1] == "obscure":
                return 0, b"OBSCURED_PW\n", b""
            if argv[0] == ps5_mount.BIN_RCLONE and argv[1] == "mount":
                current_mounts.add(mount_dir)
                return 0, b"", b""
            if argv[0] == ps5_mount.BIN_FUSERMOUNT3:
                if "-u" in argv:
                    return 1, b"", b"fusermount3: failed to unmount: Device or resource busy"
                current_mounts.discard(mount_dir)
                return 0, b"", b""
            return 0, b"", b""

        with mock.patch.object(ps5_mount, "check_dependencies", return_value=({}, [])):
            with mock.patch.object(ps5_mount, "tcp_probe", return_value=(True, 3, "")):
                with mock.patch.object(ps5_mount, "keyring_lookup", return_value="super-secret-password"):
                    with mock.patch.object(ps5_mount, "run_bounded", side_effect=fake_run_bounded):
                        with mock.patch.object(ps5_mount, "read_rclone_mounts", side_effect=fake_mounts):
                            mres = ps5_mount.handle_mount({"id": pid})
                            self.assertTrue(mres["ok"])
                            self.assertTrue(mres["mounted"])

                            # Secret was sent only via stdin to rclone obscure, never argv
                            obscure_argv, obscure_stdin = recorded_calls[0]
                            self.assertEqual(obscure_argv, [ps5_mount.BIN_RCLONE, "obscure", "-"])
                            self.assertEqual(obscure_stdin, b"super-secret-password\n")
                            mount_argv, _ = recorded_calls[1]
                            self.assertNotIn("super-secret-password", " ".join(mount_argv))

                            conf_file = os.path.join(self.fake_runtime, ps5_mount.PLUGIN_ID, f"rclone-{pid}.conf")
                            self.assertTrue(os.path.isfile(conf_file))
                            self.assertEqual(os.stat(conf_file).st_mode & 0o777, 0o600)

                            # Busy unmount without force refuses cleanly
                            with self.assertRaises(ps5_mount.BackendError) as busy_ctx:
                                ps5_mount.handle_unmount({"id": pid, "force": False})
                            self.assertEqual(busy_ctx.exception.code, "busy")
                            self.assertTrue(os.path.isfile(conf_file))

                            # Forced unmount uses -uz and cleans ephemeral conf
                            ures = ps5_mount.handle_unmount({"id": pid, "force": True})
                            self.assertTrue(ures["ok"])
                            self.assertFalse(ures["mounted"])
                            self.assertFalse(os.path.exists(conf_file))

    def test_i18n_catalogs_complete_and_valid(self):
        i18n_dir = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "i18n"))
        expected_locales = [
            "en.json",
            "zh-CN.json",
            "hi.json",
            "es.json",
            "fr.json",
            "ar.json",
            "bn.json",
            "pt.json",
            "pt-BR.json",
            "ru.json",
            "ur.json",
        ]
        with open(os.path.join(i18n_dir, "en.json"), "r", encoding="utf-8") as f:
            en_catalog = json.load(f)
        self.assertIsInstance(en_catalog, dict)
        en_keys = set(en_catalog.keys())

        for filename in expected_locales:
            path = os.path.join(i18n_dir, filename)
            self.assertTrue(os.path.isfile(path), f"Missing catalog: {filename}")
            with open(path, "r", encoding="utf-8") as f:
                catalog = json.load(f)
            self.assertIsInstance(catalog, dict, filename)
            self.assertEqual(set(catalog.keys()), en_keys, f"Key mismatch in {filename}")
            for key, en_val in en_catalog.items():
                val = catalog[key]
                self.assertIsInstance(val, str, f"{filename}:{key}")
                self.assertTrue(val.strip(), f"Empty string in {filename}:{key}")
                en_placeholders = set(re.findall(r"%\d+", en_val))
                tr_placeholders = set(re.findall(r"%\d+", val))
                self.assertEqual(
                    tr_placeholders,
                    en_placeholders,
                    f"Placeholder mismatch in {filename}:{key}",
                )

    def test_vfs_dirty_count_and_unmount_guard(self):
        saved = ps5_mount.handle_profile_save(
            {
                "name": "PS5 Cache",
                "host": "192.168.1.50",
                "port": 1337,
                "mountPath": "~/ps5",
                "autoMount": True,
            }
        )
        pid = saved["activeProfileId"]
        self.assertTrue(saved["profiles"][0]["autoMount"])

        vfs_meta = os.path.join(
            self.fake_home, ".cache", ps5_mount.PLUGIN_ID, "vfs", pid, "vfsMeta", "ps5"
        )
        os.makedirs(vfs_meta, mode=0o700)
        with open(os.path.join(vfs_meta, "dirty1.json"), "w", encoding="utf-8") as f:
            json.dump({"Dirty": True}, f)
        with open(os.path.join(vfs_meta, "clean.json"), "w", encoding="utf-8") as f:
            json.dump({"Dirty": False}, f)
        os.symlink("/etc/passwd", os.path.join(vfs_meta, "evil-link.json"))

        self.assertEqual(ps5_mount.count_dirty_vfs_files(pid), 1)

        mount_dir = os.path.join(self.fake_home, "ps5")
        with mock.patch.object(ps5_mount, "check_dependencies", return_value=({}, [])):
            with mock.patch.object(ps5_mount, "read_rclone_mounts", return_value={mount_dir}):
                with self.assertRaises(ps5_mount.BackendError) as ctx:
                    ps5_mount.handle_unmount({"id": pid, "force": False})
                self.assertEqual(ctx.exception.code, "vfs_pending")
                self.assertEqual(ctx.exception.extra.get("pendingWrites"), 1)

    def test_allowed_subpath_validation(self):
        base = os.path.join(self.fake_home, "ps5")
        self.assertEqual(ps5_mount.resolve_allowed_subpath(base, ""), base)
        self.assertEqual(ps5_mount.resolve_allowed_subpath(base, "data"), os.path.join(base, "data"))
        self.assertEqual(
            ps5_mount.resolve_allowed_subpath(base, "mnt/usb0"),
            os.path.join(base, "mnt", "usb0"),
        )
        for bad in ["../etc", "/etc", "mnt/usb9", "random/dir"]:
            with self.assertRaises(ps5_mount.BackendError):
                ps5_mount.resolve_allowed_subpath(base, bad)

    def test_lan_subnet_parse_and_discover(self):
        sample_ip = (
            "2: wlan0    inet 192.168.1.42/24 brd 192.168.1.255 scope global dynamic noprefixroute wlan0\n"
            "3: tun0     inet 100.64.0.5/32 scope global tun0\n"
            "4: eth0     inet 169.254.1.10/16 scope global eth0\n"
            "5: lo       inet 127.0.0.1/8 scope host lo\n"
        )
        subnets, local_ips = ps5_mount.parse_private_subnets_from_ip_output(sample_ip)
        self.assertEqual([str(s) for s in subnets], ["192.168.1.0/24"])
        self.assertIn("192.168.1.42", local_ips)
        self.assertNotIn("100.64.0.5", local_ips)

        def fake_probe(host, port, timeout_sec=0.35):
            if host == "192.168.1.50" and port == 1337:
                return True, 4, ""
            return False, 0, "refused"

        with mock.patch.object(ps5_mount, "discover_private_subnets", return_value=(subnets, local_ips)):
            with mock.patch.object(ps5_mount, "tcp_probe", side_effect=fake_probe):
                res = ps5_mount.handle_discover()
        self.assertTrue(res["ok"])
        self.assertEqual(len(res["devices"]), 1)
        self.assertEqual(res["devices"][0]["host"], "192.168.1.50")
        self.assertEqual(res["devices"][0]["port"], 1337)
        self.assertEqual(res["devices"][0]["preset"], "etaHEN")


if __name__ == "__main__":
    unittest.main()
