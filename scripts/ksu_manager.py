#!/usr/bin/env python3
"""Select a phone APK, versionCode and source commit from the same upstream build."""

import hashlib
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
from typing import NamedTuple
from urllib.parse import urlencode
from zipfile import BadZipFile, ZipFile


class Manager(NamedTuple):
    repo: str
    branch: str
    prefix: str
    workflow: str = "build-manager.yml"
    artifact: str = "manager"


FORGEJO = "https://git.nya.shirkneko.top:20003"
SUKISU = Manager("shirkneko/SukiSU", "main", "SukiSU_Nova")
UPSTREAMS = {
    "KernelSU": Manager("tiann/KernelSU", "main", "KernelSU"),
    "KernelSU-Next": Manager("KernelSU-Next/KernelSU-Next", "dev", "KernelSU_Next", "build-manager-ci.yml"),
    "SukiSU-Nova": SUKISU,
    "BakaSU": Manager("Baka-SU/BakaSU", "main", "BakaSU", artifact="Manager-release"),
    "FinaSU": Manager("LyraVoid/FinaSU", "master", "FinaSU"),
}
SHA = re.compile(r"[0-9a-f]{40}")
CURL = ["curl", "-fsSL", "--retry", "3", "--proto", "=https"]


def github(path, binary=False):
    for attempt in range(3):
        try:
            data = subprocess.check_output(["gh", "api", f"repos/{path}"], timeout=300 if binary else 45)
            return data if binary else json.loads(data)
        except (subprocess.SubprocessError, json.JSONDecodeError):
            if attempt == 2:
                raise
            time.sleep(2**attempt)


def forgejo(path):
    with tempfile.TemporaryDirectory() as tmp:
        headers = Path(tmp) / "headers"
        url = f"{FORGEJO}/api/v1/repos/{SUKISU.repo}/{path}"
        data = subprocess.check_output([*CURL, "--max-time", "30", "-D", str(headers), url], timeout=150)
        return json.loads(data), headers.read_text(encoding="latin-1")


def select_apk(manager, names):
    """Use exact release names to exclude Wear, spoofed, debug and unrelated APKs."""
    suffixes = {
        "BakaSU": ("-arm64-v8a",),
        "SukiSU_Nova": ("-arm64-v8a", "", "-universal"),
        "FinaSU": ("", "-universal", "-arm64-v8a"),
    }.get(manager.prefix, ("",))
    for abi in suffixes:
        pattern = re.compile(rf"{manager.prefix}_v\d+(?:\.\d+)+(?:-\d+-g[0-9a-f]+)?_(\d+){abi}-release\.apk")
        for name in names:
            match = pattern.fullmatch(name)
            if match:
                return name, match[1]
    return None


def sukisu_commit(rel, version, rolling):
    ref = rel["tag_name"]
    if rolling:
        # The rolling tag may lag the APK. The release notes identify the build.
        match = re.search(r"(?m)^- Commit: \x60([0-9a-f]{40})\x60", rel.get("body") or "")
        if not match:
            raise ValueError("manager-ci has no build commit")
        ref = match[1]
    commits, headers = forgejo("commits?" + urlencode({"sha": ref, "limit": 1}))
    counts = re.findall(r"(?im)^x-total-count:[ \t]*(\d+)", headers)
    if not commits or not counts or 30996 + int(counts[-1]) != int(version):
        raise ValueError(f"SukiSU version mismatch for {ref}")
    sha = commits[0]["sha"]
    if rolling and sha != ref:
        raise ValueError("manager-ci commit mismatch")
    return sha


def check_digest(data, item):
    if item.get("digest") and item["digest"] != "sha256:" + hashlib.sha256(data).hexdigest():
        raise ValueError(f"Digest mismatch for {item['name']}")


def download_asset(asset):
    data = subprocess.check_output([*CURL, "--max-time", "300", asset["browser_download_url"]], timeout=620)
    check_digest(data, asset)
    return data


def release(manager, rolling=False):
    if manager == SUKISU:
        rel, _ = forgejo("releases/tags/manager-ci" if rolling else "releases/latest")
    else:
        rel = github(f"{manager.repo}/releases/latest")
    tag = rel["tag_name"]
    if rel.get("draft") or (rolling and tag != "manager-ci") or (
        not rolling and (rel["prerelease"] or not re.fullmatch(r"v?\d+(?:\.\d+)+", tag))
    ):
        raise ValueError(f"Unexpected release: {tag!r}")
    assets = {a["name"]: a for a in rel["assets"] if a.get("state", "uploaded") == "uploaded"}
    selection = select_apk(manager, assets)
    if not selection:
        raise ValueError(f"No phone manager in {manager.repo} {tag}")
    name, version = selection
    if manager == SUKISU:
        sha = sukisu_commit(rel, version, rolling)
    else:
        sha = github(f"{manager.repo}/commits/{tag}")["sha"]
    return name, version, download_asset(assets[name]), sha, "" if rolling else tag


def uploads(manager):
    candidates = []
    page = 1
    while True:
        batch = github(f"{manager.repo}/actions/artifacts?name={manager.artifact}&per_page=100&page={page}")
        for artifact in batch["artifacts"]:
            ref = artifact.get("workflow_run") or {}
            branch = ref.get("head_branch")
            # FinaSU publishes from several upstream branches and release tags.
            if (artifact["name"] == manager.artifact and not artifact["expired"]
                    and branch and (branch == manager.branch or manager.prefix == "FinaSU")
                    and ref.get("repository_id") and ref.get("head_repository_id") == ref["repository_id"]
                    and SHA.fullmatch(ref.get("head_sha") or "")):
                candidates.append(artifact)
        if page * 100 >= batch["total_count"] or not batch["artifacts"]:
            break
        page += 1
    return sorted(candidates, key=lambda a: (a["created_at"], a["id"]), reverse=True)


def check_apk(apk):
    with ZipFile(io.BytesIO(apk)) as z:
        z.getinfo("AndroidManifest.xml")


def latest(manager):
    for artifact in uploads(manager):
        ref = artifact["workflow_run"]
        try:
            run = github(f"{manager.repo}/actions/runs/{ref['id']}")
            if (run["path"] != f".github/workflows/{manager.workflow}" or run["conclusion"] != "success"
                    or run["event"] not in ("push", "workflow_dispatch")
                    or run["head_sha"] != ref["head_sha"] or run["head_branch"] != ref["head_branch"]
                    or (run.get("head_repository") or {}).get("full_name", "").lower() != manager.repo.lower()):
                continue
            archive = github(f"{manager.repo}/actions/artifacts/{artifact['id']}/zip", binary=True)
            check_digest(archive, artifact)
            with ZipFile(io.BytesIO(archive)) as z:
                entries = {Path(e.filename).name: e for e in z.infolist() if not e.is_dir()}
                selection = select_apk(manager, entries)
                if selection:
                    name, version = selection
                    apk = z.read(entries[name])
                    check_apk(apk)
                    print(f"{manager.repo} manager uploaded at {artifact['created_at']}")
                    return name, version, apk, ref["head_sha"], ""
        except (BadZipFile, KeyError, OSError, ValueError, subprocess.SubprocessError) as exc:
            print(f"::warning::Cannot read manager artifact {artifact['id']}: {exc}")
    raise ValueError(f"No usable Actions manager for {manager.repo}")


def main(variant, channel):
    manager = UPSTREAMS[variant]
    if channel == "--source":
        base = FORGEJO if manager == SUKISU else "https://github.com"
        print(f"{base}/{manager.repo}", manager.branch)
        return
    rolling = channel.startswith(("最新", "测试", "latest", "test", "HEAD"))
    if rolling and manager != SUKISU:
        name, version, apk, sha, tag = latest(manager)
    else:
        name, version, apk, sha, tag = release(manager, rolling)
    if not SHA.fullmatch(sha):
        raise ValueError("Missing manager source commit")
    check_apk(apk)
    outputs = {"managerVer": version, "ksuCommit": sha, "channelTag": tag}
    if variant == "FinaSU":
        from finasu_compat.extract_manager_cert import extract_certs
        cert = next(extract_certs(apk), None)
        if not cert:
            raise ValueError("Missing FinaSU signing certificate")
        outputs.update(managerCertSize=f"0x{len(cert):04x}", managerCertHash=hashlib.sha256(cert).hexdigest())
    dest = Path("manager-artifacts") / name
    dest.parent.mkdir(exist_ok=True)
    dest.write_bytes(apk)
    print(f"{name} ({sha})")
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as out:
        for key, value in outputs.items():
            print(f"{key}={value}", file=out)


if __name__ == "__main__":
    try:
        main(*sys.argv[1:])
    except (BadZipFile, KeyError, OSError, ValueError, subprocess.SubprocessError) as exc:
        sys.exit(f"Cannot fetch upstream manager: {exc}")
