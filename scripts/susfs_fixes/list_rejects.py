#!/usr/bin/env python3
"""Find unresolved rejects, including those in nested Android repo checkouts."""

import os
from pathlib import Path
import subprocess
import sys


def unchanged(path):
    # Run in the file's own repository. The workspace's index does not know
    # about files tracked by common/, KernelSU/ or other repo projects.
    def git_ok(*args):
        return subprocess.run(
            ["git", "-C", str(path.parent), "--literal-pathspecs", *args, "--", path.name],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        ).returncode == 0

    return git_ok("ls-files", "--error-unmatch") and git_ok("diff", "--quiet", "HEAD")


def reject_paths(root):
    def fail(error):
        raise error

    for current, directories, files in os.walk(root, onerror=fail):
        if ".git" in directories:
            directories.remove(".git")
        for name in files:
            if name.endswith(".rej"):
                path = Path(current) / name
                if not unchanged(path):
                    yield path.relative_to(root).as_posix()


if __name__ == "__main__":
    if len(sys.argv) != 2 or not Path(sys.argv[1]).is_dir():
        sys.exit(f"usage: {Path(sys.argv[0]).name} SOURCE_ROOT")
    for relative in sorted(reject_paths(Path(sys.argv[1]).resolve())):
        print(relative)
