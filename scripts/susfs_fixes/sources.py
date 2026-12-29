"""Resolve SUSFS refs once for a matrix and reuse them in build and release jobs."""

import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time


GITLAB = "https://gitlab.com/simonpunk/susfs4ksu"
GITHUB = "https://github.com/LingLuo17/susfs4ksu"
CONFIG = Path(__file__).resolve().parents[2] / "config/config"
BRANCH = re.compile(r"gki-android(\d+)-(\d+\.\d+)")


def repository(branch):
    return GITHUB if branch == "gki-android17-6.18" else GITLAB


def pins(path=CONFIG):
    values = {}
    for line in path.read_text(encoding="utf-8-sig").splitlines():
        line = line.partition("#")[0].strip()
        if not line:
            continue
        key, sep, value = line.partition("=")
        key, value = key.strip(), value.strip()
        if not sep or key in values or (key != "custom" and not BRANCH.fullmatch(key)):
            raise ValueError(f"Invalid or duplicate config entry: {key}")
        values[key] = value
    custom = values.pop("custom", "false")
    if custom not in ("true", "false"):
        raise ValueError("custom must be true or false")
    if custom == "false":
        return dict.fromkeys(values, "")
    for key, value in values.items():
        if value and not re.fullmatch(r"[0-9a-fA-F]{7,40}", value):
            raise ValueError(f"Invalid commit for {key}")
    return values


def snapshot():
    refs = pins()
    for repo in (GITLAB, GITHUB):
        pending = [b for b in refs if not refs[b] and repository(b) == repo]
        if not pending:
            continue
        for attempt in range(3):
            try:
                rows = subprocess.check_output(
                    ["git", "ls-remote", "--heads", repo + ".git", *pending],
                    text=True,
                    timeout=45,
                    stderr=subprocess.DEVNULL,
                )
                for row in rows.splitlines():
                    sha, ref = row.split()
                    branch = ref.removeprefix("refs/heads/")
                    if branch in pending:
                        refs[branch] = sha
                break
            except subprocess.SubprocessError:
                if attempt == 2:
                    # A mirror outage must not prevent jobs for the other mirror.
                    print(f"::warning::Could not resolve {repo}, affected jobs will clone by branch", file=sys.stderr)
                    break
                time.sleep(2**attempt)
    return refs


def release_notes(refs, inputs):
    targets, notes = [], []
    for branch in pins():
        android, kernel = BRANCH.fullmatch(branch).groups()
        if not (inputs["build_all"] or inputs.get(f"build_a{android}_{kernel.replace('.', '_')}")):
            continue
        label = f"Android {android} / {kernel}"
        targets.append(label)
        sha = refs.get(branch)
        if sha:
            repo = repository(branch)
            route = "/-/commit/" if repo == GITLAB else "/commit/"
            notes.append(f"- {label}: [`{sha[:7]}`]({repo}{route}{sha})")
    if inputs["ksu_mode"] != "关闭":
        notes = ["- 本次构建未集成 SUSFS"]
    if not notes:
        notes = ["- 未获取到本次构建对应的 SUSFS 提交信息"]
    Path("susfs_commits.md").write_text("\n".join(notes) + "\n", encoding="utf-8")
    return ", ".join(targets) or "未选择"


if __name__ == "__main__":
    refs = json.loads(os.environ.get("SUSFS_REFS") or "{}")
    if sys.argv[1] == "snapshot":
        print(json.dumps(snapshot(), separators=(",", ":")))
    elif sys.argv[1] == "release":
        print(release_notes(refs, json.loads(os.environ["BUILD_INPUTS"])))
    else:
        branch = sys.argv[1]
        if not BRANCH.fullmatch(branch):
            sys.exit(f"Invalid SUSFS branch: {branch}")
        sha = pins().get(branch) or refs.get(branch, "")
        if sha and not re.fullmatch(r"[0-9a-fA-F]{7,40}", sha):
            sys.exit(f"Invalid SUSFS commit for {branch}")
        print(repository(branch) + ".git", sha)
