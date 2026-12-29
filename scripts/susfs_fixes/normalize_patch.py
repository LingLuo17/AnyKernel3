"""Adapt unified diff context to the checked-out GKI sources in a single pass."""

from pathlib import Path
import re
import sys


HUNK = re.compile(r"^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@(.*)$")
GETATTR = "\terror = vfs_getattr(&path, stat, request_mask, flags);"
MOUNT = "\tstat->mnt_id = real_mount(path.mnt)->mnt_id;"
EARLY_RETURN = re.compile(
    re.escape(GETATTR) + r"\n((?:[ \t]*\n|\tif \(error\)\n\t\tgoto \w+;\n)+)" + re.escape(MOUNT)
)


def stat_context(body, source):
    """Newer LTS releases check vfs_getattr errors before assigning mnt_id."""
    match = EARLY_RETURN.search(source)
    if not match or "if (error)" not in match[1]:
        return body
    try:
        start = body.index(" " + GETATTR) + 1
        end = body.index(" " + MOUNT, start)
    except ValueError:
        return body
    if any(line.startswith(" ") and "if (error)" in line for line in body[start:end]):
        return body
    pos = start
    while pos < end and body[pos].startswith(" ") and not body[pos].strip():
        pos += 1
    return body[:start] + [" " + line for line in match[1].splitlines()] + body[pos:]


def adapt(path, body, source, target):
    if path == "fs/stat.c":
        return stat_context(body, source)
    if path == "scripts/kallsyms.c" and "--lto-clang" not in source:
        return [line.replace("[--base-relative] [--lto-clang]", "[--base-relative]")
                for line in body if not (line.startswith(" ") and '"lto-clang"' in line)]
    if any("susfs_def.h" in line for line in body):
        headers = {line.strip() for line in source.splitlines()[:200]}
        drop_dma = (target == "android16-6.12" and path == "fs/exec.c"
                    and "#include <linux/ksm.h>\n#include <linux/dma-buf.h>" not in source)
        kept = []
        for line in body:
            header = line.strip()
            if line.startswith(" "):
                if header.startswith("#include <trace/hooks/") and header not in headers:
                    continue
                if drop_dma and header == "#include <linux/dma-buf.h>":
                    continue
            kept.append(line)
        return kept
    return body


def normalize(patch, target):
    original = patch.read_bytes().decode("utf-8", "surrogateescape")
    lines = original.split("\n")
    changed, result = set(), []
    path = None
    source = None
    i = 0
    while i < len(lines):
        line = lines[i]
        i += 1
        if line.startswith("diff --git "):
            path = source = None
        if line.startswith("+++ b/"):
            path = line[6:].split("\t")[0].strip()
            source = None
        match = HUNK.match(line)
        if not match or not path:
            result.append(line)
            continue
        start = i
        while i < len(lines) and not lines[i].startswith(("@@", "diff --git ")):
            i += 1
        body = lines[start:i]
        if source is None and (path in ("fs/stat.c", "scripts/kallsyms.c")
                               or any("susfs_def.h" in row for row in body)):
            file = Path(path).resolve()
            if file.is_relative_to(Path.cwd()) and file.is_file():
                source = file.read_text(encoding="utf-8", errors="surrogateescape")
        updated = adapt(path, body, source, target) if source is not None else body
        if body != updated:
            old = sum(row.startswith((" ", "-")) for row in updated)
            new = sum(row.startswith((" ", "+")) for row in updated)
            line = f"@@ -{match[1]},{old} +{match[2]},{new} @@{match[3]}"
            changed.add(path)
        result.append(line)
        result.extend(updated)
    if changed:
        patch.write_bytes("\n".join(result).encode("utf-8", "surrogateescape"))
        print("Adjusted patch context:", ", ".join(sorted(changed)))


if __name__ == "__main__":
    normalize(Path(sys.argv[1]), sys.argv[2])
