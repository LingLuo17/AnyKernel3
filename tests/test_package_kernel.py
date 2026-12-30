import gzip
import os
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory
import unittest


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "package_kernel.sh"


def executable(path, body):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(("#!/usr/bin/env bash\nset -eu\n" + body + "\n").encode())
    path.chmod(0o755)


@unittest.skipUnless(shutil.which("bash") and shutil.which("gzip"), "bash and gzip required")
class PackageKernelTests(unittest.TestCase):
    def test_modes_signatures_android12_fallback_and_image_names(self):
        cases = (
            ("android12", "5.10", "仅上传 AnyKernel3.zip", False),
            ("android12", "5.10", "上传全部", False),
            ("android12", "5.10", "上传全部", True),
            ("android13", "5.15", "上传全部", False),
        )
        for android, kernel, mode, fail_primary in cases:
            with self.subTest(android=android, mode=mode, fallback=fail_primary):
                with TemporaryDirectory() as temp:
                    work = Path(temp)
                    tools, dist, ak = work / "bin", work / "dist", work / "AnyKernel3"
                    dist.mkdir()
                    ak.mkdir()
                    (dist / "Image").write_bytes(b"Image")
                    (dist / "Image.lz4").write_bytes(b"LZ4")
                    (ak / "anykernel.sh").write_text("AnyKernel3")
                    bash_env = work / "test-env.sh"
                    bash_env.write_text("""zip() {
  [[ $1 == -r && -s Image && -s anykernel.sh ]]
  cp Image "$2"
}
openssl() {
  echo temporary-key
}
curl() {
  echo "$*" >> "$GITHUB_WORKSPACE/curl.log"
  if [[ "$FAIL_PRIMARY" == true && "$*" == *"-2022-08_r1.zip" ]]; then return 22; fi
  echo archive > gki.zip
}
unzip() {
  [[ -s gki.zip && "$*" == *boot-5.10.img ]]
  touch boot-5.10.img
}
""")
                    executable(work / "mkbootimg/mkbootimg.py", '''
kernel= output= ramdisk=false
while (($#)); do
  case "$1" in
    --kernel) kernel=$2; shift 2 ;;
    --output) output=$2; shift 2 ;;
    --ramdisk) ramdisk=true; shift 2 ;;
    *) shift ;;
  esac
done
[[ -s "$kernel" && -n "$output" ]]
if [[ "$ANDROID_VERSION" == android12 ]]; then
  [[ "$ramdisk" == true && -e out/ramdisk ]]
else
  [[ "$ramdisk" == false ]]
fi
cp "$kernel" "$output"
''')
                    executable(work / "mkbootimg/unpack_bootimg.py", '''
[[ "$1" == --boot_img=*/boot-5.10.img ]]
mkdir -p out
touch out/ramdisk
''')
                    executable(work / "kernel-build-tools/linux-x86/bin/avbtool", '''
[[ $* == *"--partition_size 67108864"* && $* == *"--algorithm SHA256_RSA2048 --key boot.pem" ]]
[[ -s boot.pem && -s "$7" ]]
echo "$7" >> "$GITHUB_WORKSPACE/avb.log"
''')
                    env = dict(
                        os.environ,
                        BASH_ENV=bash_env.as_posix(),
                        GITHUB_WORKSPACE=work.as_posix(),
                        ANYKERNEL3=ak.as_posix(),
                        KERNEL_DIST=dist.as_posix(),
                        UPLOAD_MODE=mode,
                        OS_PATCH_LEVEL="2022-08",
                        REVISION="r1",
                        NAME_SUBLEVEL="43",
                        ANDROID_VERSION=android,
                        KERNEL_VERSION=kernel,
                        AK3_NAME="test-build",
                        FAIL_PRIMARY=str(fail_primary).lower(),
                    )
                    result = subprocess.run(
                        ["bash", "-x", str(SCRIPT)], cwd=work, env=env,
                        capture_output=True, text=True, encoding="utf-8", errors="replace",
                    )
                    self.assertEqual(result.returncode, 0,
                                     result.stdout + result.stderr + "\n" + str(work))
                    if mode != "上传全部":
                        self.assertEqual((work / "AnyKernel3-package/Image").read_bytes(), b"Image")
                        self.assertFalse((work / "curl.log").exists())
                        self.assertFalse((work / "avb.log").exists())
                        continue

                    self.assertEqual(
                        sorted((work / "avb.log").read_text().splitlines()),
                        ["boot-gz.img", "boot-lz4.img", "boot.img"],
                    )
                    stem = android + "-" + kernel + ".43-2022-08-boot"
                    self.assertEqual((work / (stem + ".img")).read_bytes(), b"Image")
                    self.assertEqual((work / (stem + "-lz4.img")).read_bytes(), b"LZ4")
                    self.assertEqual(gzip.decompress((work / (stem + "-gz.img")).read_bytes()), b"Image")
                    if android == "android12":
                        attempts = (work / "curl.log").read_text().splitlines()
                        self.assertEqual(len(attempts), 2 if fail_primary else 1)
                    else:
                        self.assertFalse((work / "curl.log").exists())


if __name__ == "__main__":
    unittest.main()
