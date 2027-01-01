"""KernelSU-Next setup uses the selected official manager commit directly."""

import os
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest


ROOT = Path(__file__).resolve().parents[1]
SETUP = ROOT / "scripts/setup_ksu.sh"


@unittest.skipUnless(shutil.which("bash") and shutil.which("git"), "bash and git required")
class NextManagerSourceTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.workspace = Path(temp.name)
        self.source = self.workspace / "official-next"
        self.source.mkdir()
        self.git(self.source, "init", "-q", "-b", "dev")
        self.git(self.source, "config", "user.name", "Test")
        self.git(self.source, "config", "user.email", "test@example.invalid")
        (self.source / "kernel").mkdir()
        (self.source / "uapi").mkdir()
        (self.source / "common").mkdir()
        (self.source / "kernel/Kbuild").write_text(
            'KSU_GIT_TAG := $(shell git describe --tags --abbrev=0 2>/dev/null)\n',
            encoding="utf-8",
        )
        (self.source / "uapi/supercall.h").write_text(
            "static const __u32 KERNEL_SU_UAPI_VERSION = 7;\n", encoding="utf-8"
        )
        (self.source / "common/driver.c").write_text("/* official driver */\n", encoding="utf-8")
        self.git(self.source, "add", ".")
        self.git(self.source, "commit", "-qm", "stable")
        self.stable = self.git(self.source, "rev-parse", "HEAD").stdout.strip()
        self.git(self.source, "tag", "v3.5.0", self.stable)
        (self.source / "common/driver.c").write_text("/* next official commit */\n", encoding="utf-8")
        self.git(self.source, "commit", "-qam", "latest")
        self.latest = self.git(self.source, "rev-parse", "HEAD").stdout.strip()
        self.bare = self.workspace / "official-next.git"
        subprocess.run(["git", "clone", "-q", "--bare", str(self.source), str(self.bare)], check=True)

        scripts = self.workspace / "scripts"
        scripts.mkdir()
        shutil.copyfile(SETUP, scripts / "setup_ksu.sh")
        (scripts / "ksu_manager.py").write_text(
            "import os\nprint(os.environ['TEST_KSU_SOURCE'], 'dev')\n", encoding="utf-8"
        )
        (scripts / "git_helpers.sh").write_text(
            'clone_with_retry() { local repo=$1 dest=$2; shift 2; git clone "$@" "$repo" "$dest"; }\n'
            'retry_git() { git "$@"; }\n',
            encoding="utf-8",
        )
        tools = self.workspace / "bin"
        tools.mkdir()
        python3 = tools / "python3"
        python3.write_text(
            '#!/usr/bin/env bash\nexec "$TEST_PYTHON" "$@"\n', encoding="utf-8"
        )
        python3.chmod(0o755)
        self.tools = tools

    @staticmethod
    def git(cwd, *args):
        return subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, text=True)

    def build(self, commit, susfs):
        root = self.workspace / ("kernel-" + commit[:8] + "-" + str(susfs))
        (root / "common/drivers").mkdir(parents=True)
        (root / "common/drivers/Makefile").write_text("", encoding="utf-8")
        (root / "common/drivers/Kconfig").write_text("", encoding="utf-8")
        env_file = self.workspace / ("env-" + commit[:8] + "-" + str(susfs))
        env = dict(
            os.environ,
            GITHUB_WORKSPACE=self.workspace.as_posix(),
            GITHUB_ENV=env_file.as_posix(),
            TEST_PYTHON=Path(sys.executable).as_posix(),
            TEST_KSU_SOURCE=self.bare.as_posix()[:-4],
            KERNEL_ROOT=root.as_posix(),
            KSU_VARIANT="KernelSU-Next",
            ENABLE_SUSFS="true" if susfs else "false",
            KSU_COMMIT=commit,
            KSU_CERT_SIZE="",
            KSU_CERT_HASH="",
            PATH=self.tools.as_posix() + os.pathsep + os.environ["PATH"],
        )
        result = subprocess.run(
            ["bash", str(SETUP)], cwd=root, env=env, capture_output=True,
            text=True, encoding="utf-8", errors="replace",
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        values = dict(line.split("=", 1) for line in env_file.read_text().splitlines())
        clone = root / "KernelSU"
        self.assertEqual(self.git(clone, "rev-parse", "HEAD").stdout.strip(), commit)
        self.assertEqual(self.git(clone, "remote", "get-url", "origin").stdout.strip(),
                         self.bare.as_posix())
        return clone, values

    def test_release_and_actions_use_the_exact_official_commit(self):
        for commit in (self.stable, self.latest):
            count = int(self.git(self.source, "rev-list", "--count", commit).stdout.strip())
            tag = self.git(self.source, "describe", "--tags", "--always", commit).stdout.strip()
            for susfs in (False, True):
                with self.subTest(commit=commit[:8], susfs=susfs):
                    clone, values = self.build(commit, susfs)
                    self.assertEqual(values["KSU_BUILD_VERSION"], str(30000 + count))
                    self.assertEqual(values["KSUN_BUILD_TAG"], tag)
                    kbuild = (clone / "kernel/Kbuild").read_text()
                    self.assertEqual("git describe --tags --always" in kbuild, not susfs)
