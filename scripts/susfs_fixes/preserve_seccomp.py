"""在 SUSFS 构建中保留管理器继承的 Seccomp 过滤器，SukiSU-Nova 还覆盖授权应用。"""

import argparse
import re
from pathlib import Path


MANAGER = "if (likely(ksu_is_manager_appid_valid()) && unlikely(is_uid_manager(ruid))) {"
ALLOWED = "if (ksu_is_allow_uid_for_current(ruid)) {"
ZYGOTE_HANDLERS = ("handle_zygote_setresuid", "handle_zygote_next_setresuid")
CRED_HANDLER = "ksu_handle_setresuid_cred"
OLD_CRED_COMMENTS = (
    "// we dont have those new fancy things upstream has",
    "// lets just do the original thing where we disable seccomp",
)


def preserve_branch(lines: list[str], anchor: str, expected: tuple[str, ...]) -> None:
    """只移除指定分支开头的调用，保留管理器描述符和原有控制流。"""
    hits = [i for i, line in enumerate(lines) if line.strip() == anchor]
    if len(hits) != 1:
        raise ValueError(f"无法唯一定位 {anchor}")
    start = hits[0] + 1
    if lines[start].strip() == "disable_seccomp();":
        del lines[start]

    if anchor == MANAGER and re.fullmatch(r"pr_info\([^\n;]*\);", lines[start].strip()):
        start += 1
    actual = tuple(line.split("//", 1)[0].strip() for line in lines[start:start + len(expected)])
    if actual != expected:
        raise ValueError(f"{anchor} 后的启动逻辑已变化")

    previous = hits[0] - 1
    if previous >= 0 and re.match(r"\s*// (?:- )?Disable seccomp restriction for ", lines[previous]):
        del lines[previous]


def patch_handler(source: str, name: str, sukisu: bool) -> str:
    # KernelSU 系列用空格，SukiSU-Nova 用制表符。函数结束的大括号均在行首。
    pattern = rf"^static [^\n]*\b{name}\([^\n]*?\)\s*\{{.*?^}}"
    matches = list(re.finditer(pattern, source, re.M | re.S))
    if len(matches) != 1:
        raise ValueError(f"无法唯一定位 {name}")
    match = matches[0]
    lines = match.group().splitlines(keepends=True)
    if name == CRED_HANDLER:
        # SukiSU-Nova builtin 的管理器与授权应用在此共用一个标签。
        preserve_branch(lines, "kill_seccomp:", ("set_thread_flag(TIF_KSU_MANAGED);", "return;"))
        lines = [line for line in lines if line.strip() not in OLD_CRED_COMMENTS]
    else:
        preserve_branch(lines, MANAGER, ("ksu_install_fd();", "return 0;", "}"))
        if sukisu:
            preserve_branch(lines, ALLOWED, ("return 0;", "}"))
    return source[:match.start()] + "".join(lines) + source[match.end():]


def preserve_seccomp(source: str, variant: str) -> str:
    sukisu = variant == "SukiSU-Nova"
    for name in ZYGOTE_HANDLERS:
        source = patch_handler(source, name, sukisu)
    if sukisu:
        source = patch_handler(source, CRED_HANDLER, sukisu)
    return source


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("variant", choices=("KernelSU", "KernelSU-Next", "SukiSU-Nova"))
    parser.add_argument("hook", type=Path)
    args = parser.parse_args()
    try:
        original = args.hook.read_text(encoding="utf-8")
        updated = preserve_seccomp(original, args.variant)
        if updated != original:
            args.hook.write_text(updated, encoding="utf-8", newline="\n")
    except (OSError, ValueError) as error:
        raise SystemExit(f"::error::{args.variant} {args.hook.name}: {error}")
    print(f"{args.variant} 启动时保留原有 Seccomp 过滤器")
