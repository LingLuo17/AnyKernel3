from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory
import unittest


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "kleaf_fixes" / "ensure_defconfig_enabled.sh"


class EnsureDefconfigEnabledTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.bash = shutil.which("bash")
        if not cls.bash:
            raise unittest.SkipTest("bash is required for the defconfig helper tests")

    def test_enables_and_deduplicates_existing_symbols(self):
        with TemporaryDirectory() as temp:
            config = Path(temp) / "gki_defconfig"
            config.write_text(
                "# CONFIG_KALLSYMS_ALL is not set\n"
                "CONFIG_DEBUG_KERNEL=y\n"
                "CONFIG_TMPFS_XATTR=y\n"
                "CONFIG_TMPFS_XATTR=m\n"
                "# CONFIG_TMPFS_POSIX_ACL is not set\n"
                "CONFIG_UNRELATED=m\n",
                encoding="utf-8",
            )

            subprocess.run(
                [self.bash, str(SCRIPT), str(config),
                 "KALLSYMS_ALL", "DEBUG_KERNEL", "TMPFS_XATTR", "TMPFS_POSIX_ACL"],
                check=True,
            )

            result = config.read_text(encoding="utf-8").splitlines()
            for symbol in ("KALLSYMS_ALL", "DEBUG_KERNEL", "TMPFS_XATTR", "TMPFS_POSIX_ACL"):
                self.assertEqual(result.count(f"CONFIG_{symbol}=y"), 1)
                self.assertFalse(any(line.startswith(f"CONFIG_{symbol}=") and line != f"CONFIG_{symbol}=y"
                                     for line in result))
                self.assertNotIn(f"# CONFIG_{symbol} is not set", result)
            self.assertIn("CONFIG_UNRELATED=m", result)

    def test_repeated_runs_are_idempotent(self):
        with TemporaryDirectory() as temp:
            config = Path(temp) / "gki_defconfig"
            config.write_text("# CONFIG_TMPFS_XATTR is not set\n", encoding="utf-8")
            command = [self.bash, str(SCRIPT), str(config), "TMPFS_XATTR"]
            subprocess.run(command, check=True)
            first = config.read_bytes()
            subprocess.run(command, check=True)
            self.assertEqual(config.read_bytes(), first)


if __name__ == "__main__":
    unittest.main()
