"""Select FinaSU's unsupported Path Hide implementation without modifying SUSFS."""

from pathlib import Path


SOURCE = Path("KernelSU/kernel/feature/path_hide.c")
GUARD = "#if defined(__aarch64__)\n"
DISABLED = "#if 0 /* Standalone FinaSU Path Hide disabled */\n"


def main() -> None:
    if not SOURCE.is_file():  # Older releases have no standalone Path Hide.
        return

    text = SOURCE.read_text(encoding="utf-8")
    if DISABLED in text:
        return

    # Keep the upstream status API and lifecycle stubs required by the driver.
    fallback = text.partition(GUARD)[2].rpartition("\n#else\n")[2]
    required = ("cmd->supported = 0;", "return -EOPNOTSUPP;", "ksu_path_hide_init(", "ksu_path_hide_exit(")
    if text.count(GUARD) != 1 or not all(marker in fallback for marker in required):
        raise SystemExit("::error::Unexpected FinaSU path_hide.c fallback layout")

    SOURCE.write_text(text.replace(GUARD, DISABLED, 1), encoding="utf-8", newline="\n")


if __name__ == "__main__":
    main()
