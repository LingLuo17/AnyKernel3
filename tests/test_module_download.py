from io import BytesIO
from pathlib import Path
import os
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch
from zipfile import ZipFile

from scripts import download_module


def archive(content=b"id=susfs\n", manifest=True, unsafe=False):
    stream = BytesIO()
    with ZipFile(stream, "w") as output:
        if manifest:
            output.writestr("module.prop", content)
        output.writestr("system/bin/setup", b"setup")
        if unsafe:
            output.writestr("../outside", b"escape")
    return stream.getvalue()


class DownloadModuleTests(unittest.TestCase):
    def setUp(self):
        self.temp = TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.previous_cwd = Path.cwd()
        os.chdir(self.temp.name)
        self.addCleanup(os.chdir, self.previous_cwd)
        self.env_path = Path(self.temp.name) / "github-env"
        self.patches = [
            patch.object(download_module, "github", return_value={
                "tag_name": "v1.2.3",
                "assets": [{"name": "ksu_module_susfs.zip", "state": "uploaded"}],
            }),
            patch.object(download_module, "download_asset", return_value=archive()),
        ]
        for item in self.patches:
            item.start()
            self.addCleanup(item.stop)
        self.old_env = os.environ.get("GITHUB_ENV")
        os.environ["GITHUB_ENV"] = str(self.env_path)
        self.addCleanup(self._restore_env)

    def _restore_env(self):
        if self.old_env is None:
            os.environ.pop("GITHUB_ENV", None)
        else:
            os.environ["GITHUB_ENV"] = self.old_env

    def test_valid_module_is_published_after_archive_check(self):
        download_module.stage_module("susfs")
        target = Path("susfs-module")
        self.assertEqual((target / "module.prop").read_text(), "id=susfs\n")
        self.assertEqual((target / "system/bin/setup").read_bytes(), b"setup")
        self.assertEqual(self.env_path.read_text(), "SUSFS_NAME=v1.2.3\n")
        self.assertFalse(any(Path(".").glob("tmp*")))

    def test_missing_module_manifest_is_not_published(self):
        self.patches[1].stop()
        with patch.object(download_module, "download_asset", return_value=archive(manifest=False)):
            with self.assertRaisesRegex(ValueError, "Missing module.prop"):
                download_module.stage_module("susfs")
        self.assertFalse(Path("susfs-module").exists())
        self.assertFalse(self.env_path.exists())

    def test_unsafe_archive_path_is_rejected(self):
        self.patches[1].stop()
        with patch.object(download_module, "download_asset", return_value=archive(unsafe=True)):
            with self.assertRaisesRegex(ValueError, "Unsafe module path"):
                download_module.stage_module("susfs")
        self.assertFalse(Path("susfs-module").exists())
        self.assertFalse(Path("outside").exists())


if __name__ == "__main__":
    unittest.main()
