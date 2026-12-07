import os
import re
import base64
import subprocess
import time
import http.client
import urllib.request
import urllib.error
from datetime import datetime

REPO_URL = "https://android.googlesource.com/kernel/common"
BASE_URL = f"{REPO_URL}/+/refs/heads"
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
PROJECT_ROOT = os.path.dirname(SCRIPT_DIR)
DATA_DIR = os.path.join(PROJECT_ROOT, "data")

# (android版本, 内核版本): (起始日期, 结束日期, deprecated截止日期)
# 结束日期为 None 表示活跃版本，运行时自动使用当前月份
TARGETS = {
    ("android12", "5.10"): ("2021-08", None, "2024-08"),
    ("android13", "5.10"): ("2022-04", None, ""),
    ("android13", "5.15"): ("2022-06", None, "2024-09"),
    ("android14", "5.15"): ("2023-05", None, ""),
    ("android14", "6.1"):  ("2023-06", None, "2024-09"),
    ("android15", "6.6"):  ("2024-07", None, "2024-09"),
    ("android16", "6.12"): ("2025-06", None, ""),
    ("android17", "6.18"): ("2026-04", None, ""),
}

import binascii

ERRORS = (urllib.error.HTTPError, urllib.error.URLError,
          TimeoutError, http.client.RemoteDisconnected,
          http.client.HTTPException,
          ConnectionResetError, OSError, binascii.Error)


def get_end_date(end: str | None) -> str:
    """返回结束日期：如果为 None 则使用当前月份"""
    if end is not None:
        return end
    return datetime.now().strftime("%Y-%m")


def make_date_range(start: str, end: str) -> list[str]:
    """生成从 start 到 end 的 YYYY-MM 列表"""
    sy, sm = map(int, start.split("-"))
    ey, em = map(int, end.split("-"))
    dates = []
    y, m = sy, sm
    while (y, m) <= (ey, em):
        dates.append(f"{y}-{m:02d}")
        m += 1
        if m > 12:
            m = 1
            y += 1
    return dates


def try_fetch(url: str, attempts: int = 3) -> str | None:
    """尝试请求一个 URL，瞬时失败自动重试，404 直接返回 None"""
    for attempt in range(1, attempts + 1):
        try:
            with urllib.request.urlopen(url, timeout=20) as resp:
                return base64.b64decode(resp.read()).decode("utf-8", errors="replace")
        except urllib.error.HTTPError as e:
            if e.code == 404 or attempt == attempts:
                return None
            time.sleep(attempt)
        except ERRORS:
            if attempt == attempts:
                return None
            time.sleep(attempt)
    return None


def list_remote_branches() -> set[str] | None:
    """一次性获取上游 kernel/common 全部分支名，用于跳过不存在的月份并避免 429 限流"""
    try:
        out = subprocess.check_output(
            ["git", "ls-remote", "--heads", REPO_URL],
            text=True,
            timeout=30,
        )
    except Exception:
        return None
    branches = set()
    for line in out.splitlines():
        if "\trefs/heads/" in line:
            branches.add(line.split("\trefs/heads/", 1)[1].strip())
    return branches or None


def discover_remote_dates(android_ver: str, kernel_ver: str,
                          remote_branches: set[str]) -> list[str]:
    """从上游分支集合提取该目标全部 YYYY-MM 月度分支（不受当前日历月份上限限制）"""
    pat = re.compile(rf"^(?:deprecated/)?{re.escape(android_ver)}-{re.escape(kernel_ver)}-(\d{{4}}-\d{{2}})$")
    dates = set()
    for br in remote_branches:
        m = pat.match(br)
        if m:
            dates.add(m.group(1))
    return sorted(dates)


def fetch_makefile(android_ver: str, kernel_ver: str, date: str,
                   dep_cutoff: str, remote_branches: set[str] | None = None) -> str | None:
    """获取日期分支 Makefile，优先尝试预期路径，失败则回退"""
    branch = f"{android_ver}-{kernel_ver}-{date}"
    if dep_cutoff and date <= dep_cutoff:
        paths = [f"deprecated/{branch}", branch]
    else:
        paths = [branch, f"deprecated/{branch}"]

    if remote_branches is not None:
        paths = [p for p in paths if p in remote_branches]
        if not paths:
            return None

    for p in paths:
        url = f"{BASE_URL}/{p}/Makefile?format=TEXT"
        text = try_fetch(url)
        if text is not None:
            return text
        time.sleep(0.3)
    return None


def fetch_lts(android_ver: str, kernel_ver: str,
              remote_branches: set[str] | None = None) -> str | None:
    """获取 LTS 分支 Makefile"""
    lts_branch = f"{android_ver}-{kernel_ver}-lts"
    if remote_branches is not None and lts_branch not in remote_branches:
        return None
    url = f"{BASE_URL}/{lts_branch}/Makefile?format=TEXT"
    return try_fetch(url)


def parse_version(makefile_text: str) -> tuple[str, str, str] | None:
    """从 Makefile 提取 VERSION, PATCHLEVEL, SUBLEVEL"""
    vals = {}
    for key in ("VERSION", "PATCHLEVEL", "SUBLEVEL"):
        m = re.search(rf"^{key}\s*=\s*(\d+)", makefile_text, re.MULTILINE)
        if not m:
            return None
        vals[key] = m.group(1)
    return vals["VERSION"], vals["PATCHLEVEL"], vals["SUBLEVEL"]


def json_path(android_ver: str, kernel_ver: str) -> str:
    """返回对应的 JSON 文件路径"""
    return os.path.join(DATA_DIR, android_ver, f"{kernel_ver}.json")
