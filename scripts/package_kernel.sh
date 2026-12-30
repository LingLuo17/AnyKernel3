#!/usr/bin/env bash
set -euo pipefail

cp "$KERNEL_DIST/Image" "$ANYKERNEL3/Image"
if [[ $UPLOAD_MODE != '上传全部' ]]; then
  # upload-artifact creates the AK3 ZIP directly from this directory.
  mkdir -p "$GITHUB_WORKSPACE/AnyKernel3-package"
  cp -a "$ANYKERNEL3/." "$GITHUB_WORKSPACE/AnyKernel3-package/"
  exit 0
fi

(cd "$ANYKERNEL3" && zip -r "$GITHUB_WORKSPACE/${AK3_NAME}-AnyKernel3.zip" ./*)

# Generate a fresh signing key outside the cached toolchain.
boot_dir=$(mktemp -d)
trap 'rm -rf -- "$boot_dir"' EXIT
cd "$boot_dir"
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 > boot.pem
cp "$KERNEL_DIST/Image" "$KERNEL_DIST/Image.lz4" .
gzip -n -9 -c Image > Image.gz

extra=()
if [[ $ANDROID_VERSION == android12 ]]; then
  base=https://dl.google.com/android/gki/gki-certified-boot-android12-5.10
  if ! curl -fsSL --retry 3 -o gki.zip "$base-${OS_PATCH_LEVEL}_$REVISION.zip"; then
    curl -fsSL --retry 3 -o gki.zip "$base-2023-01_r1.zip"
  fi
  unzip -q gki.zip boot-5.10.img
  "$GITHUB_WORKSPACE/mkbootimg/unpack_bootimg.py" --boot_img="$PWD/boot-5.10.img"
  extra=(--ramdisk out/ramdisk --os_version 12.0.0 --os_patch_level "$OS_PATCH_LEVEL")
fi

prefix="$ANDROID_VERSION-$KERNEL_VERSION.$NAME_SUBLEVEL-$OS_PATCH_LEVEL"
for image in Image Image.gz Image.lz4; do
  suffix=${image#Image}
  boot="boot${suffix/./-}.img"
  "$GITHUB_WORKSPACE/mkbootimg/mkbootimg.py" --header_version 4 \
    --kernel "$image" --output "$boot" "${extra[@]}"
  "$GITHUB_WORKSPACE/kernel-build-tools/linux-x86/bin/avbtool" add_hash_footer \
    --partition_name boot --partition_size $((64 * 1024 * 1024)) \
    --image "$boot" --algorithm SHA256_RSA2048 --key boot.pem
  mv "$boot" "$GITHUB_WORKSPACE/$prefix-$boot"
done
