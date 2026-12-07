"""增量更新 GKI 内核版本数据。

读取现有 JSON 数据，仅抓取缺失的月份，同时更新 LTS 版本。
"""

import json
import os
import time

from gki_fetch import (
    TARGETS,
    make_date_range, get_end_date, list_remote_branches, discover_remote_dates,
    fetch_makefile, fetch_lts, parse_version, json_path,
)


def update_target(android_ver: str, kernel_ver: str,
                  date_start: str, date_end: str | None,
                  dep_cutoff: str,
                  remote_branches: set[str] | None = None) -> bool:
    """增量更新单个目标，返回是否有数据变更"""
    path = json_path(android_ver, kernel_ver)
    end = get_end_date(date_end)
    changed = False

    # 读取现有数据
    if os.path.exists(path):
        with open(path, "r", encoding="utf-8") as f:
            data = json.load(f)
        entries = data.get("entries", [])
    else:
        data = {
            "android_version": android_ver,
            "kernel_version": kernel_ver,
            "lts": None,
            "entries": [],
        }
        entries = []

    # 确定需要抓取的日期范围
    # 优先从上游真实分支列表发现全部 YYYY-MM（不受当前日历月份上限限制，提前发布的下月分支也会立即加入）；
    # ls-remote 不可用时回退按月扫描。
    existing_dates = {e["date"] for e in entries}
    if remote_branches is not None:
        all_dates = [
            d for d in discover_remote_dates(android_ver, kernel_ver, remote_branches)
            if d >= date_start and (date_end is None or d <= date_end)
        ]
    else:
        all_dates = make_date_range(date_start, end)
    new_dates = [d for d in all_dates if d not in existing_dates]

    if not new_dates:
        print("  No new months to fetch")
    else:
        print(f"  Fetching {len(new_dates)} new month(s): {new_dates[0]} ~ {new_dates[-1]}")
        for date in new_dates:
            label = f"{android_ver}-{kernel_ver}-{date}"
            print(f"    [{label}] ", end="", flush=True)

            text = fetch_makefile(android_ver, kernel_ver, date, dep_cutoff, remote_branches)
            if text is None:
                print("not found, skip")
                continue

            ver = parse_version(text)
            if ver is None:
                print("parse failed, skip")
                continue

            version, patchlevel, sublevel = ver
            detail = f"{version}.{patchlevel}.{sublevel}"
            entries.append({"date": date, "kernel": detail})
            changed = True
            print(f"-> {detail}")
            time.sleep(0.3)

    # 按日期排序
    entries.sort(key=lambda e: e["date"])

    # 更新 LTS
    lts_label = f"{android_ver}-{kernel_ver}-lts"
    print(f"  [{lts_label}] ", end="", flush=True)
    lts_text = fetch_lts(android_ver, kernel_ver, remote_branches)
    if lts_text is None:
        print("not found, skip")
    else:
        ver = parse_version(lts_text)
        if ver is None:
            print("parse failed, skip")
        else:
            version, patchlevel, sublevel = ver
            lts_value = f"{version}.{patchlevel}.{sublevel}"
            old_lts = data.get("lts")
            if old_lts != lts_value:
                changed = True
                print(f"-> {lts_value} (was {old_lts})")
            else:
                print(f"-> {lts_value} (unchanged)")
            data["lts"] = lts_value

    # 保存
    data["entries"] = entries
    if changed:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as f:
            json.dump(data, f, indent=2, ensure_ascii=False)
        print(f"  => Saved {len(entries)} entries to {path}")
    else:
        print("  => No changes")

    return changed


def main():
    remote_branches = list_remote_branches()
    if remote_branches is not None:
        print(f"Loaded {len(remote_branches)} upstream branches via git ls-remote.")
    else:
        print("Warning: git ls-remote failed, falling back to direct HTTP probes.")

    any_changed = False
    for (android_ver, kernel_ver), (date_start, date_end, dep_cutoff) in TARGETS.items():
        print(f"\n=== {android_ver} / {kernel_ver} ===")
        if update_target(android_ver, kernel_ver, date_start, date_end, dep_cutoff, remote_branches):
            any_changed = True

    print(f"\n{'Data updated.' if any_changed else 'All data up-to-date.'}")
    return any_changed


if __name__ == "__main__":
    import sys
    try:
        changed = main()
    except Exception as e:
        print(f"\nFATAL: {e}", file=sys.stderr)
        sys.exit(1)
    # Exit 0 = data changed, 2 = no changes (both are success)
    sys.exit(0 if changed else 2)
