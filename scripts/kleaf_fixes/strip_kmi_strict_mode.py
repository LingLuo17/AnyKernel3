#!/usr/bin/env python3
"""Remove KMI strict-mode attributes from downloaded GKI BUILD files."""

import pathlib
import re
import sys

from starlark_utils import statement_end


ATTRIBUTES = (
    re.compile(r"(?m)^[ \t]*kmi_symbol_list_strict_mode[ \t]*=[ \t]*"),
    re.compile(r"(?m)^[ \t]*[\"']kmi_symbol_list_strict_mode[\"'][ \t]*:[ \t]*"),
)


def main() -> int:
    if len(sys.argv) != 2:
        print(f"usage: {pathlib.Path(sys.argv[0]).name} BUILD.bazel", file=sys.stderr)
        return 2

    path = pathlib.Path(sys.argv[1])
    raw = path.read_bytes()
    source = raw.decode("utf-8", errors="surrogateescape")
    ranges = []
    for pattern in ATTRIBUTES:
        for match in pattern.finditer(source):
            ranges.append((match.start(), statement_end(source, match.end())))

    if not ranges:
        print("BUILD.bazel: no kmi_symbol_list_strict_mode attributes, unchanged")
        return 0

    for start, end in sorted(ranges, reverse=True):
        source = source[:start] + source[end:]

    path.write_bytes(source.encode("utf-8", errors="surrogateescape"))
    print(f"BUILD.bazel: removed {len(ranges)} kmi_symbol_list_strict_mode attribute(s)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
