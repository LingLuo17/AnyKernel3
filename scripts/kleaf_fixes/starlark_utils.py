"""Small lexical helpers for editing generated Starlark BUILD files safely."""

import re


_CLOSE_FOR = {"(": ")", "[": "]", "{": "}"}
_OPEN_FOR = {value: key for key, value in _CLOSE_FOR.items()}


def matching_delimiter(source: str, opening: int) -> int:
    """Return the matching close delimiter, ignoring strings and comments."""
    if opening >= len(source) or source[opening] not in _CLOSE_FOR:
        raise ValueError("opening offset does not point to a Starlark delimiter")

    stack = [source[opening]]
    quote = None
    comment = False
    index = opening + 1
    while index < len(source):
        char = source[index]
        if comment:
            if char in "\r\n":
                comment = False
            index += 1
            continue
        if quote is not None:
            if char == "\\":
                index += 2
                continue
            if source.startswith(quote, index):
                index += len(quote)
                quote = None
                continue
            index += 1
            continue
        if char == "#":
            comment = True
        elif char in "'\"":
            quote = char * 3 if source.startswith(char * 3, index) else char
            index += len(quote)
            continue
        elif char in _CLOSE_FOR:
            stack.append(char)
        elif char in _OPEN_FOR:
            if not stack or stack.pop() != _OPEN_FOR[char]:
                raise ValueError(f"mismatched Starlark delimiter at offset {index}")
            if not stack:
                return index
        index += 1

    raise ValueError("unterminated Starlark delimiter")


def call_ranges(source: str, function_name: str):
    """Yield start, opening-parenthesis, and closing-parenthesis offsets."""
    pattern = re.compile(r"\b" + re.escape(function_name) + r"\s*\(")
    offset = 0
    while match := pattern.search(source, offset):
        line_start = source.rfind("\n", 0, match.start()) + 1
        if source[line_start : match.start()].lstrip().startswith("#"):
            offset = match.end()
            continue
        opening = source.find("(", match.start(), match.end())
        closing = matching_delimiter(source, opening)
        yield match.start(), opening, closing
        offset = closing + 1


def statement_end(source: str, value_start: int) -> int:
    """Return the end of a Starlark value and its trailing line ending."""
    stack = []
    quote = None
    comment = False
    index = value_start
    while index < len(source):
        char = source[index]
        if comment:
            if char in "\r\n":
                return index + 1
            index += 1
            continue
        if quote is not None:
            if char == "\\":
                index += 2
                continue
            if source.startswith(quote, index):
                index += len(quote)
                quote = None
                continue
            index += 1
            continue
        if char == "#":
            comment = True
        elif char in "'\"":
            quote = char * 3 if source.startswith(char * 3, index) else char
            index += len(quote)
            continue
        elif char in _CLOSE_FOR:
            stack.append(char)
        elif char in _OPEN_FOR:
            if not stack or stack.pop() != _OPEN_FOR[char]:
                raise ValueError(f"mismatched Starlark delimiter at offset {index}")
        elif not stack and char == ",":
            newline = source.find("\n", index)
            return len(source) if newline < 0 else newline + 1
        elif not stack and char in "\r\n":
            return index + 2 if char == "\r" and source[index : index + 2] == "\r\n" else index + 1
        index += 1
    return len(source)
