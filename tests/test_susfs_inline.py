from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from scripts.susfs_fixes import inline


class InlineTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.common = self.root / "common"
        self.config = self.root / ".config"

    def test_driver_choices(self):
        fragment = Path(inline.__file__).with_name("susfs.config").read_text(encoding="utf-8")
        common = "CONFIG_KSU=y\nCONFIG_IKCONFIG=y\nCONFIG_KPROBES=y\n" + fragment
        for variant, selector in {
            "KernelSU": "", "KernelSU-Next": "", "BakaSU": "",
            "SukiSU-Nova": "CONFIG_KSU_SUSFS_INLINE_HOOK=y\n",
            "FinaSU": "CONFIG_KSU_HOOK_SUSFS_INLINE=y\n",
        }.items():
            with self.subTest(variant=variant):
                settings = inline.required(variant)
                self.config.write_text(common + selector)
                inline.verify(self.config, settings)
                for bad in (
                    "",
                    common.replace("CONFIG_KSU=y", "CONFIG_KSU=m") + selector,
                    common.replace("CONFIG_KSU_SUSFS=y", "") + selector,
                ):
                    self.config.write_text(bad)
                    with self.assertRaises(ValueError):
                        inline.verify(self.config, settings)
                if selector:
                    self.config.write_text(common)
                    with self.assertRaises(ValueError):
                        inline.verify(self.config, settings)

    def test_conflicting_backend_or_duplicate(self):
        settings = inline.required("BakaSU")
        base = "".join(f"CONFIG_{key}={value}\n" for key, value in settings.items())
        for key in inline.OTHER_BACKENDS | {"KSU_SUSFS"}:
            with self.subTest(key=key):
                self.config.write_text(base + f"CONFIG_{key}=y\n")
                with self.assertRaisesRegex(ValueError, key):
                    inline.verify(self.config, settings)

    def write_sites(self):
        for path, symbols in inline.SITES.items():
            source = self.common / path
            source.parent.mkdir(parents=True, exist_ok=True)
            source.write_text("".join(f"{symbol}();\n" for symbol in symbols))

    def test_replaces_stale_choice_and_requires_driver_support(self):
        self.write_sites()
        settings = inline.required("FinaSU")
        kconfig = self.root / "KernelSU/kernel/Kconfig"
        kconfig.parent.mkdir(parents=True)
        symbols = settings.keys() - {"IKCONFIG", "KSU_HOOK_SUSFS_INLINE"}
        declared = "".join(f"config {key}\n" for key in symbols | {"KSU_HOOK_TRACEPOINT"})
        kconfig.write_text(declared)
        self.config.write_text("CONFIG_KPROBES=y\nCONFIG_KSU_HOOK_TRACEPOINT=y\n")
        with self.assertRaisesRegex(ValueError, "KSU_HOOK_SUSFS_INLINE"):
            inline.configure(self.root, self.config, settings)
        kconfig.write_text(declared + "config KSU_HOOK_SUSFS_INLINE\n")
        inline.configure(self.root, self.config, settings)
        result = self.config.read_text()
        self.assertIn("# CONFIG_KSU_HOOK_TRACEPOINT is not set", result)
        self.assertIn("CONFIG_KPROBES=y", result)
        inline.verify(self.config, settings)
        inline.configure(self.root, self.config, settings)
        self.assertEqual(result, self.config.read_text())

    def test_declarations_and_comments_are_not_calls(self):
        self.write_sites()
        (self.common / "fs/open.c").write_text(
            "extern int ksu_handle_faccessat(int fd);\n"
            "/* ksu_handle_faccessat(fd); */\n"
            "// ksu_handle_faccessat(fd);\n"
        )
        with self.assertRaisesRegex(ValueError, "ksu_handle_faccessat"):
            inline.check_sites(self.common)
