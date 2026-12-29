"""Pick two distinct kernel sublevels from each selected GKI build matrix."""

import json
import os
from pathlib import Path
import random

import yaml


WORKFLOWS = Path(__file__).resolve().parents[1] / ".github" / "workflows"


def sample_builds(inputs, rng=random):
    builds = []
    for path in sorted(WORKFLOWS.glob("kernel-a*.yml")):
        group = path.stem.removeprefix("kernel-")
        if not (inputs.get("build_all") or inputs.get("build_" + group.replace("-", "_"))):
            continue

        workflow = yaml.safe_load(path.read_text(encoding="utf-8"))
        job = workflow["jobs"]["build-kernels-" + group]
        # Multiple patch dates can produce the same AK3 filename. Count each
        # sublevel once, including the numeric version displayed for X/lts.
        candidates = {
            row.get("display_sub") or row["sub_level"]: row
            for row in job["strategy"]["matrix"]["include"]
        }
        if len(candidates) < 2:
            raise ValueError(f"{group} 可构建的子版本不足 2 个")
        for row in rng.sample(list(candidates.values()), 2):
            builds.append({
                "android_version": job["with"]["android_version"],
                "kernel_version": job["with"]["kernel_version"],
                **row,
            })

    if not builds:
        raise ValueError("请选择至少一个内核版本，或勾选「构建全部版本」")
    return builds


def main():
    try:
        builds = sample_builds(json.loads(os.environ["BUILD_INPUTS"]))
    except ValueError as error:
        raise SystemExit(f"::error::{error}") from error

    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
        print("matrix=" + json.dumps({"include": builds}), file=output)


if __name__ == "__main__":
    main()
