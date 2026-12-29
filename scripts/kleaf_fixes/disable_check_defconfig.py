#!/usr/bin/env python3
"""Disable kleaf's pre-fragment check for the GKI aarch64 kernel target."""

import pathlib
import re
import sys

from starlark_utils import call_ranges


TARGET_NAME = re.compile(r"(?m)^[ \t]*name[ \t]*=[ \t]*[\"']kernel_aarch64[\"'][ \t]*,[ \t]*(?:#.*)?$")
CHECK_DEFCONFIG = re.compile(r"(?m)^[ \t]*check_defconfig[ \t]*=")


def main() -> int:
    if len(sys.argv) != 2:
        print(f"usage: {pathlib.Path(sys.argv[0]).name} BUILD.bazel", file=sys.stderr)
        return 2

    path = pathlib.Path(sys.argv[1])
    raw = path.read_bytes()
    source = raw.decode("utf-8", errors="surrogateescape")

    for _, opening, closing in call_ranges(source, "common_kernel"):
        call = source[opening + 1 : closing]
        name = TARGET_NAME.search(call)
        if name is None:
            continue
        if CHECK_DEFCONFIG.search(call):
            print("BUILD.bazel: kernel_aarch64 already has check_defconfig, unchanged")
            return 0

        newline = "\r\n" if "\r\n" in source else "\n"
        name_end = opening + 1 + name.end()
        line_end = source.find("\n", name_end, closing)
        if line_end > 0 and source[line_end - 1] == "\r":
            line_end -= 1
        insert_at = closing if line_end < 0 else line_end
        indent = name.group(0)[: len(name.group(0)) - len(name.group(0).lstrip(" \t"))]
        updated = source[:insert_at] + newline + indent + 'check_defconfig = "disabled",' + source[insert_at:]
        path.write_bytes(updated.encode("utf-8", errors="surrogateescape"))
        print("BUILD.bazel: disabled check_defconfig for kernel_aarch64")
        return 0

    print("BUILD.bazel: common_kernel(kernel_aarch64) not found, unchanged")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
