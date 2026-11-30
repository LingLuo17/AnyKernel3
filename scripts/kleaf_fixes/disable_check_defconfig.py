#!/usr/bin/env python3
"""为 common/BUILD.bazel 里的 kernel_aarch64 关闭 kleaf 的 check_defconfig。

kleaf 的 common_kernel() 未显式指定时默认 check_defconfig="minimized"：
make gki_defconfig 之后立刻 make savedefconfig，要求输出与 gki_defconfig 完全
一致，且该检查发生在 post_defconfig_fragments（KSU fragment）应用之前。

kconfig 把 select 语句也算进符号的默认值（sym_get_string_default 会 OR 上
rev_dep）。SukiSU-Nova 的 Kconfig 里 KPM 默认 y 且 `select KALLSYMS_ALL`，
于是 KALLSYMS_ALL 的默认值变成 y，savedefconfig 认为 CONFIG_KALLSYMS_ALL=y
等于默认值而省略，与 gki_defconfig 的差异即触发
"ERROR: savedefconfig does not match gki_defconfig"。

fragment 无法影响该检查，因此与 build.sh 路径的
`sed 's/check_defconfig//' build.config.gki` 保持一致，直接关闭。
"""

import re
import sys


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: %s BUILD.bazel" % sys.argv[0], file=sys.stderr)
        return 2

    path = sys.argv[1]
    with open(path, encoding="utf-8", errors="surrogateescape") as f:
        src = f.read()

    # 只处理 common_kernel(name = "kernel_aarch64") 这一处调用；已显式指定
    # check_defconfig 时不重复添加（Starlark 不允许重复关键字参数）。
    pattern = re.compile(
        r'(common_kernel\([ \t]*\n([ \t]*))name = "kernel_aarch64",[ \t]*\n(?![ \t]*check_defconfig)'
    )
    src, count = pattern.subn(
        r'\1name = "kernel_aarch64",\n\2check_defconfig = "disabled",\n', src, count=1
    )
    if count:
        with open(path, "w", encoding="utf-8", errors="surrogateescape") as f:
            f.write(src)
        print("BUILD.bazel: 已为 kernel_aarch64 关闭 check_defconfig")
    else:
        print("BUILD.bazel: 未使用 common_kernel(kernel_aarch64) 或已指定 check_defconfig，跳过")
    return 0


if __name__ == "__main__":
    sys.exit(main())
