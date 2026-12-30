#!/usr/bin/env python3
"""Stage the latest module release for upload-artifact without nesting ZIPs."""

from io import BytesIO
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
from zipfile import BadZipFile, ZipFile

try:
    from .ksu_manager import download_asset, github
except ImportError:
    from ksu_manager import download_asset, github


MODULES = {
    "susfs": ("sidex15/susfs4ksu-module", "ksu_module_susfs"),
    "nomount": ("maxsteeel/nomount", ""),
}


def stage_module(module):
    repo, marker = MODULES[module]
    release = github(f"{repo}/releases/latest")
    tag = release["tag_name"]
    if tag.splitlines() != [tag]:
        raise ValueError("Invalid release tag")
    asset = next((item for item in release["assets"]
                  if item.get("state", "uploaded") == "uploaded"
                  and marker in item["name"] and item["name"].endswith(".zip")), None)
    if not asset:
        raise ValueError(f"No module ZIP in {repo} {tag}")

    print(f"{repo} {tag} ({asset['name']})")
    with ZipFile(BytesIO(download_asset(asset))) as archive, TemporaryDirectory(dir=".") as temp:
        # Extraction checks each entry's CRC before the directory is published.
        staged = Path(temp) / "module"
        root = staged.resolve()
        for member in archive.infolist():
            target = (root / member.filename).resolve()
            if target != root and root not in target.parents:
                raise ValueError(f"Unsafe module path: {member.filename}")
        archive.extractall(staged)
        if not (staged / "module.prop").is_file():
            raise ValueError("Missing module.prop")
        staged.rename(f"{module}-module")
    with open(os.environ["GITHUB_ENV"], "a", encoding="utf-8") as env:
        print(f"{module.upper()}_NAME={tag}", file=env)


if __name__ == "__main__":
    try:
        stage_module(sys.argv[1])
    except (BadZipFile, KeyError, OSError, ValueError, subprocess.SubprocessError) as exc:
        sys.exit(f"Cannot fetch module: {exc}")
