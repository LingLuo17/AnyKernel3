#!/usr/bin/env python3
"""Fetch the official KernelSU or KernelSU-Next manager and source commit."""

import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time
from zipfile import BadZipFile, ZipFile


UPSTREAMS = {
    "KernelSU": ("tiann/KernelSU", "main", "build-manager.yml", "KernelSU"),
    "KernelSU-Next": ("KernelSU-Next/KernelSU-Next", "dev", "build-manager-ci.yml", "KernelSU_Next"),
}


def api(path, binary=False):
    args = ["gh", "api", path]
    for attempt in range(3):
        try:
            data = subprocess.check_output(args, timeout=300 if binary else 45)
            return data if binary else json.loads(data)
        except (subprocess.SubprocessError, json.JSONDecodeError):
            if attempt == 2:
                raise
            time.sleep(2**attempt)


def release(repo, pattern):
    rel = api(f"repos/{repo}/releases/latest")
    tag = rel["tag_name"]
    if rel["draft"] or rel["prerelease"] or not re.fullmatch(r"v?\d+(?:\.\d+)+", tag):
        raise ValueError(f"Unexpected stable release: {tag!r}")
    for asset in rel["assets"]:
        match = pattern.fullmatch(asset["name"])
        if match and asset["state"] == "uploaded":
            sha = api(f"repos/{repo}/commits/{tag}")["sha"]
            apk = download_release(asset["browser_download_url"])
            return match, apk, sha, tag
    raise ValueError(f"No release manager in {repo} {tag}")


def download_artifact(repo, artifact_id):
    return api(f"repos/{repo}/actions/artifacts/{artifact_id}/zip", binary=True)


def download_release(url):
    return subprocess.check_output(
        ["curl", "-fsSL", "--retry", "3", "--max-time", "120", url], timeout=300
    )


def uploads(repo, branch):
    candidates = []
    page = 1
    while True:
        batch = api(f"repos/{repo}/actions/artifacts?name=manager&per_page=100&page={page}")
        for artifact in batch["artifacts"]:
            run = artifact.get("workflow_run") or {}
            if (artifact["name"] == "manager" and not artifact["expired"]
                    and run.get("head_branch") == branch and run.get("head_sha")
                    and run.get("head_repository_id") == run.get("repository_id")):
                candidates.append(artifact)
        if page * 100 >= batch["total_count"] or not batch["artifacts"]:
            break
        page += 1
    return sorted(candidates, key=lambda a: (a["created_at"], a["id"]), reverse=True)


def latest(repo, branch, workflow, pattern):
    for artifact in uploads(repo, branch):
        ref = artifact["workflow_run"]
        try:
            run = api(f"repos/{repo}/actions/runs/{ref['id']}")
        except (subprocess.SubprocessError, json.JSONDecodeError) as exc:
            print(f"::warning::Cannot inspect run {ref['id']}: {exc}")
            continue
        if (run.get("path") != f".github/workflows/{workflow}" or run.get("conclusion") != "success"
                or run.get("event") not in ("push", "workflow_dispatch")
                or run.get("head_sha") != ref["head_sha"] or run.get("head_branch") != branch
                or (run.get("head_repository") or {}).get("full_name", "").lower() != repo.lower()):
            continue
        print(f"{repo} manager uploaded at {artifact['created_at']}", flush=True)
        try:
            archive = download_artifact(repo, artifact["id"])
            with ZipFile(io.BytesIO(archive)) as z:
                for entry in z.infolist():
                    match = pattern.fullmatch(Path(entry.filename).name)
                    if match and not entry.is_dir():
                        apk = z.read(entry)
                        check_apk(apk)
                        return match, apk, ref["head_sha"], ""
        except (BadZipFile, KeyError, subprocess.SubprocessError, OSError) as exc:
            print(f"::warning::Cannot read manager artifact {artifact['id']}: {exc}")
    raise ValueError(f"No usable Actions manager for {repo} on {branch}")


def check_apk(apk):
    with ZipFile(io.BytesIO(apk)) as z:
        z.getinfo("AndroidManifest.xml")


def main(variant, channel):
    repo, branch, workflow, prefix = UPSTREAMS[variant]
    pattern = re.compile(rf"{prefix}_v[\d.]+(?:-\d+-g[0-9a-f]+)?_(\d+)-release\.apk")
    if channel.startswith(("最新", "测试", "latest", "test", "HEAD")):
        match, apk, sha, tag = latest(repo, branch, workflow, pattern)
    else:
        match, apk, sha, tag = release(repo, pattern)
    if not re.fullmatch(r"[0-9a-f]{40}", sha):
        raise ValueError("Missing manager source commit")
    check_apk(apk)
    dest = Path("manager-artifacts") / match[0]
    dest.parent.mkdir(exist_ok=True)
    dest.write_bytes(apk)
    print(f"{dest.name} ({sha})")
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as out:
        print(f"managerVer={match[1]}\nksuCommit={sha}\nchannelTag={tag}", file=out)
    with open(os.environ["GITHUB_ENV"], "a", encoding="utf-8") as env:
        print(f"MANAGER_VERSION={match[1]}", file=env)


if __name__ == "__main__":
    try:
        main(*sys.argv[1:])
    except (BadZipFile, KeyError, OSError, ValueError, subprocess.SubprocessError) as exc:
        sys.exit(f"Cannot fetch upstream manager: {exc}")
