#!/usr/bin/env python3
"""Require a shipped XCFramework to exactly match a trusted rebuild."""

import argparse
import os
import pathlib
import stat
import sys


CHUNK_SIZE = 1024 * 1024


class ComparisonError(Exception):
    """Raised when a framework tree cannot be compared safely."""


def collect_tree(root):
    try:
        root_mode = root.lstat().st_mode
    except FileNotFoundError as error:
        raise ComparisonError(f"framework does not exist: {root}") from error

    if not stat.S_ISDIR(root_mode):
        raise ComparisonError(f"framework is not a directory: {root}")

    entries = {}
    pending = [(root, pathlib.PurePath())]
    while pending:
        directory, relative_directory = pending.pop()
        try:
            children = list(os.scandir(directory))
        except OSError as error:
            raise ComparisonError(f"cannot read framework directory: {directory}: {error}") from error

        for child in children:
            relative_path = relative_directory / child.name
            display_path = relative_path.as_posix()
            try:
                if child.is_symlink():
                    entries[display_path] = ("symlink", os.readlink(child.path))
                elif child.is_dir(follow_symlinks=False):
                    entries[display_path] = ("directory", None)
                    pending.append((pathlib.Path(child.path), relative_path))
                elif child.is_file(follow_symlinks=False):
                    entries[display_path] = ("file", pathlib.Path(child.path))
                else:
                    raise ComparisonError(f"unsupported framework entry: {child.path}")
            except OSError as error:
                raise ComparisonError(f"cannot inspect framework entry: {child.path}: {error}") from error

    return entries


def files_match(left, right):
    with left.open("rb") as left_file, right.open("rb") as right_file:
        while True:
            left_chunk = left_file.read(CHUNK_SIZE)
            right_chunk = right_file.read(CHUNK_SIZE)
            if left_chunk != right_chunk:
                return False
            if not left_chunk:
                return True


def compare_frameworks(rebuilt_root, shipped_root):
    rebuilt = collect_tree(rebuilt_root)
    shipped = collect_tree(shipped_root)
    differences = []

    for relative_path in sorted(rebuilt.keys() - shipped.keys()):
        differences.append(f"missing from shipped framework: {relative_path}")
    for relative_path in sorted(shipped.keys() - rebuilt.keys()):
        differences.append(f"only in shipped framework: {relative_path}")

    for relative_path in sorted(rebuilt.keys() & shipped.keys()):
        rebuilt_kind, rebuilt_value = rebuilt[relative_path]
        shipped_kind, shipped_value = shipped[relative_path]
        if rebuilt_kind != shipped_kind:
            differences.append(
                f"entry type differs: {relative_path} "
                f"(rebuilt {rebuilt_kind}, shipped {shipped_kind})"
            )
        elif rebuilt_kind == "symlink" and rebuilt_value != shipped_value:
            differences.append(f"symlink target differs: {relative_path}")
        elif rebuilt_kind == "file" and not files_match(rebuilt_value, shipped_value):
            differences.append(f"file bytes differ: {relative_path}")

    return differences


def main():
    parser = argparse.ArgumentParser(
        description="Compare every entry in a pinned rebuild with the framework shipped by SwiftPM."
    )
    parser.add_argument("rebuilt_framework", type=pathlib.Path)
    parser.add_argument("shipped_framework", type=pathlib.Path)
    args = parser.parse_args()

    try:
        differences = compare_frameworks(args.rebuilt_framework, args.shipped_framework)
    except (ComparisonError, OSError) as error:
        print(error, file=sys.stderr)
        return 1

    if differences:
        print("Shipped native framework does not match the pinned rebuild:", file=sys.stderr)
        for difference in differences:
            print(f"- {difference}", file=sys.stderr)
        return 1

    print("Shipped native framework exactly matches the pinned rebuild")
    return 0


if __name__ == "__main__":
    sys.exit(main())
