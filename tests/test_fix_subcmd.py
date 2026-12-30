import os
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "fix_subcmd.sh"
OLD_RECIPE = "\t$(Q)$(MAKE) -C $(SUBCMD_SRC) OUTPUT=$(abspath $(dir $@))/ $(abspath $@)\n"


@unittest.skipUnless(shutil.which("bash"), "bash required")
class FixSubcmdTests(unittest.TestCase):
    def invoke(self, root, version):
        env_file = root / "env.sh"
        env_file.write_text('getconf() { echo "glibc $TEST_GLIBC"; }\n')
        env = dict(os.environ, BASH_ENV=env_file.as_posix(), TEST_GLIBC=version)
        return subprocess.run(["bash", str(SCRIPT)], cwd=root, env=env,
                              capture_output=True, text=True, encoding="utf-8")

    def test_old_recipe_uses_current_flags_without_editing_c_sources(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            makefile = root / "tools/bpf/resolve_btfids/Makefile"
            source = root / "tools/lib/subcmd/parse-options.c"
            makefile.parent.mkdir(parents=True)
            source.parent.mkdir(parents=True)
            makefile.write_text("source := common\n" + OLD_RECIPE)
            source.write_text("for (int i = 0; subcommands[i]; i++) {}\n")
            original_c = source.read_bytes()

            self.assertEqual(self.invoke(root, "2.37").returncode, 0)
            self.assertEqual(makefile.read_text(), "source := common\n" + OLD_RECIPE)
            self.assertEqual(self.invoke(root, "2.38").returncode, 0)
            expected = '\t$(Q)$(MAKE) -C $(SUBCMD_SRC) EXTRA_CFLAGS="$(CFLAGS) -std=gnu99" OUTPUT='
            self.assertIn(expected, makefile.read_text())
            self.assertEqual(source.read_bytes(), original_c)
            snapshot = makefile.read_bytes()
            self.assertEqual(self.invoke(root, "2.41").returncode, 0)
            self.assertEqual(makefile.read_bytes(), snapshot)

    def test_current_recipe_and_updated_parse_options_are_untouched(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            makefile = root / "tools/bpf/resolve_btfids/Makefile"
            source = root / "tools/lib/subcmd/parse-options.c"
            makefile.parent.mkdir(parents=True)
            source.parent.mkdir(parents=True)
            makefile.write_text('\t$(Q)$(MAKE) -C $(SUBCMD_SRC) EXTRA_CFLAGS="$(CFLAGS)" OUTPUT=x y\n')
            source.write_text("for (i = 0; subcommands[i]; i++) {}\n")
            before = makefile.read_bytes(), source.read_bytes()

            result = self.invoke(root, "2.41")
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual((makefile.read_bytes(), source.read_bytes()), before)


if __name__ == "__main__":
    unittest.main()
