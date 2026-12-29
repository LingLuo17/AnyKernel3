"""Select the SUSFS backend and check the configuration embedded in Image."""

import argparse
from pathlib import Path
import re
import sys


# KernelSU's patched driver, Next's dev-susfs and BakaSU select inline with
# KSU_SUSFS itself. The other two have an additional Kconfig switch.
INLINE = {
    "KernelSU": (),
    "KernelSU-Next": (),
    "SukiSU-Nova": ("KSU_SUSFS_INLINE_HOOK",),
    "BakaSU": (),
    "FinaSU": ("KSU_HOOK_SUSFS_INLINE",),
}
OTHER_CHOICES = {"KSU_HOOK_TRACEPOINT", "KSU_TRACEPOINT_HOOK", "KSU_MANUAL_HOOK"}
OTHER_BACKENDS = OTHER_CHOICES | {
    "KSU_HACK_ARM64_BRANCH_LINK", "KSU_TAMPER_SYSCALL_TABLE", "KSU_KPROBES_KSUD",
}
SITES = {
    "drivers/input/input.c": ("ksu_handle_input_handle_event",),
    "fs/exec.c": (
        "ksu_handle_execveat", "ksu_handle_execveat_sucompat",
        "ksu_handle_post_execveat_sucompat", "ksu_setup_preinit_file",
        "ksu_preinit_handle_post_execveat",
    ),
    "fs/open.c": ("ksu_handle_faccessat",),
    "fs/read_write.c": ("ksu_handle_sys_read",),
    "fs/stat.c": ("ksu_handle_stat", "ksu_handle_vfs_fstat"),
    "kernel/reboot.c": ("ksu_handle_sys_reboot",),
    "kernel/sys.c": ("ksu_handle_setresuid",),
}
SETTING = re.compile(r"CONFIG_(\w+)=(.*)|# CONFIG_(\w+) is not set")


def required(variant):
    fragment = Path(__file__).with_name("susfs.config").read_text(encoding="utf-8")
    settings = {"KSU": "y", "IKCONFIG": "y"}
    settings.update(line.removeprefix("CONFIG_").split("=", 1) for line in fragment.splitlines())
    settings.update(dict.fromkeys(("KSU_SUSFS", *INLINE[variant]), "y"))
    return settings


def setting(line):
    match = SETTING.fullmatch(line)
    if not match:
        return None, None
    return (match[1], match[2]) if match[1] else (match[3], "n")


def check_sites(common):
    for source, symbols in SITES.items():
        code = (common / source).read_text(encoding="utf-8", errors="replace")
        # An extern declaration or a commented-out call is not a hook site.
        code = re.sub(r'/\*.*?\*/|//[^\n]*|"(?:\\.|[^"\\])*"', "", code, flags=re.S)
        code = re.sub(r"\bextern\b[^;{}]*;", "", code)
        if re.search(r"\bCONFIG_KSU_MANUAL_HOOK\b", code):
            raise ValueError(f"{source}: conflicting manual hook guard")
        for symbol in symbols:
            if not re.search(rf"\b{symbol}\s*\(", code):
                raise ValueError(f"{source}: missing SUSFS Inline call to {symbol}")


def configure(root, defconfig, settings):
    kconfig = (root / "KernelSU/kernel/Kconfig").read_text(encoding="utf-8")
    declared = set(re.findall(r"^[ \t]*(?:menu)?config[ \t]+(\w+)", kconfig, re.M))
    missing = settings.keys() - declared - {"IKCONFIG"}
    if missing:
        raise ValueError("missing driver Kconfig symbols: " + ", ".join(sorted(missing)))
    check_sites(root / "common")

    # Remove stale assignments before setting the mutually exclusive choices.
    managed = settings.keys() | OTHER_BACKENDS
    original = defconfig.read_text(encoding="utf-8").splitlines()
    lines = [line for line in original if setting(line)[0] not in managed]
    lines.extend(f"CONFIG_{key}={value}" for key, value in settings.items())
    # SukiSU hides its other backends when SUSFS is on. Only emit explicit
    # negatives for visible Kconfig choices so Kleaf can match the fragment.
    lines.extend(f"# CONFIG_{key} is not set" for key in sorted(declared & OTHER_CHOICES))
    defconfig.write_text("\n".join(lines) + "\n", encoding="utf-8")


def verify(config, settings):
    seen = {}
    for line in config.read_text(encoding="utf-8").splitlines():
        key, value = setting(line)
        if key in OTHER_BACKENDS and value != "n":
            raise ValueError(f"conflicting backend CONFIG_{key}={value}")
        if key in settings:
            if key in seen:
                raise ValueError(f"duplicate CONFIG_{key}")
            seen[key] = value
    errors = [
        f"CONFIG_{key}={seen.get(key, 'missing')} (expected {value})"
        for key, value in settings.items() if seen.get(key) != value
    ]
    if errors:
        raise ValueError(", ".join(errors))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("configure", "verify"))
    parser.add_argument("variant", choices=INLINE)
    parser.add_argument("config", type=Path)
    args = parser.parse_args()
    try:
        settings = required(args.variant)
        if args.action == "configure":
            configure(Path.cwd(), args.config, settings)
        else:
            verify(args.config, settings)
    except (ValueError, OSError) as error:
        sys.exit(f"::error::{args.variant} SUSFS Inline ({args.config}): {error}")
    print(f"{args.variant}: SUSFS Inline {args.action} OK ({args.config})")


if __name__ == "__main__":
    main()
