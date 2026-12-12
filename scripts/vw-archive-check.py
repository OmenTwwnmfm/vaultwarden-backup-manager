#!/usr/bin/env python3
"""Validate a streamed Vaultwarden tar archive and report extracted bytes."""
from __future__ import annotations

import argparse
from decimal import Decimal, InvalidOperation
import gzip
import os
import stat
import sys
import tarfile
import zlib


def reject(message: str) -> None:
    print(f"archive rejected: {message}", file=sys.stderr)
    raise SystemExit(1)


class StrictTarInfo(tarfile.TarInfo):
    @classmethod
    def fromtarfile(cls, archive):
        try:
            return super().fromtarfile(archive)
        except (tarfile.InvalidHeaderError, tarfile.TruncatedHeaderError) as error:
            raise tarfile.SubsequentHeaderError(str(error)) from error


def open_directory(root_fd: int, parts: list[str], create: bool = False) -> int:
    directory_fd = os.dup(root_fd)
    try:
        for part in parts:
            if create:
                try:
                    os.mkdir(part, 0o700, dir_fd=directory_fd)
                except FileExistsError:
                    pass
            next_fd = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=directory_fd)
            os.close(directory_fd)
            directory_fd = next_fd
        return directory_fd
    except BaseException:
        os.close(directory_fd)
        raise


def restore_metadata(descriptor: int, member: tarfile.TarInfo) -> None:
    current = os.fstat(descriptor)
    if (current.st_uid, current.st_gid) != (member.uid, member.gid):
        os.fchown(descriptor, member.uid, member.gid)
    os.fchmod(descriptor, member.mode & 0o7777)
    mtime_ns = int(Decimal(member.pax_headers.get("mtime", str(member.mtime))) * 1_000_000_000)
    os.utime(descriptor, ns=(mtime_ns, mtime_ns))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--extract-to")
    parser.add_argument("--available-bytes", type=int, default=0)
    parser.add_argument("--reserve-bytes", type=int, default=0)
    parser.add_argument("--tmpfs", action="store_true")
    options = parser.parse_args()
    seen: dict[str, str] = {}
    has_children: set[str] = set()
    directories: dict[str, tarfile.TarInfo] = {}
    total_bytes = 0
    member_count = 0
    writable_entries = 0
    root_fd = None

    def check_space(next_bytes: int = 0) -> None:
        reserve = max(options.reserve_bytes, total_bytes // 10 if options.tmpfs else 0)
        available = os.fstatvfs(root_fd)
        if options.available_bytes < total_bytes + reserve or available.f_bavail * available.f_frsize < next_bytes + reserve:
            reject(f"恢复暂存分区空间不足。展开数据约 {total_bytes} bytes，另需保留 {reserve} bytes 可用空间。")

    try:
        if options.extract_to:
            if options.available_bytes < 0 or options.reserve_bytes < 0:
                reject("invalid extraction space budget")
            root_fd = os.open(options.extract_to, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            root_stat = os.fstat(root_fd)
            if root_stat.st_uid != os.geteuid() or stat.S_IMODE(root_stat.st_mode) != 0o700 or os.listdir(root_fd):
                reject("extraction directory must be private and empty")
            check_space()
        with gzip.GzipFile(fileobj=sys.stdin.buffer) as compressed, tarfile.open(fileobj=compressed, mode="r|", errorlevel=2, tarinfo=StrictTarInfo) as archive:
            for member in archive:
                member_count += 1
                if member_count > 1_000_000:
                    reject("too many archive entries")

                name = member.name
                if not name or name.startswith("/") or any(ord(char) < 32 or ord(char) == 127 for char in name):
                    reject("absolute, empty, or invalid member path")
                parts = [part for part in name.split("/") if part not in ("", ".")]
                if any(part == ".." for part in parts):
                    reject(f"path traversal in member {name!r}")
                normalized = "/".join(parts) or "."

                if member.isdir():
                    kind = "directory"
                elif member.type in (tarfile.REGTYPE, tarfile.AREGTYPE) and not member.issparse() and parts and member.size >= 0:
                    kind = "file"
                    total_bytes += member.size
                else:
                    reject(f"link or special file in member {name!r}")
                if member.mode & 0o6000:
                    reject(f"setuid/setgid mode in member {name!r}")
                if member.mode & 0o002:
                    writable_entries += 1

                previous_kind = seen.get(normalized)
                if previous_kind is not None:
                    if previous_kind == kind == "directory":
                        if root_fd is not None:
                            directories[normalized] = member
                        continue
                    reject(f"duplicate member path {name!r}")
                if normalized in has_children and kind != "directory":
                    reject(f"file replaces a directory containing entries: {name!r}")

                parent_path = ""
                for part in parts[:-1]:
                    parent_path = f"{parent_path}/{part}".strip("/")
                    if seen.get(parent_path) == "file":
                        reject(f"member is nested under a regular file: {name!r}")
                    has_children.add(parent_path)
                seen[normalized] = kind
                if root_fd is not None:
                    check_space()
                    if kind == "directory":
                        directory_fd = open_directory(root_fd, parts, create=True)
                        os.close(directory_fd)
                        directories[normalized] = member
                    else:
                        parent_fd = open_directory(root_fd, parts[:-1], create=True)
                        try:
                            descriptor = os.open(parts[-1], os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=parent_fd)
                        finally:
                            os.close(parent_fd)
                        with os.fdopen(descriptor, "wb") as output, archive.extractfile(member) as source:
                            remaining = member.size
                            while remaining:
                                block = source.read(min(1024 * 1024, remaining))
                                if not block:
                                    reject("truncated file data")
                                check_space(len(block))
                                output.write(block)
                                remaining -= len(block)
                            output.flush()
                            restore_metadata(output.fileno(), member)
            while compressed.read(1024 * 1024):
                pass
        if root_fd is not None:
            check_space()
            for name in sorted(directories, key=lambda value: len(value.split("/")) if value != "." else 0, reverse=True):
                descriptor = open_directory(root_fd, [] if name == "." else name.split("/"))
                try:
                    restore_metadata(descriptor, directories[name])
                finally:
                    os.close(descriptor)
    except (OSError, EOFError, tarfile.TarError, zlib.error, ValueError, OverflowError, InvalidOperation) as exc:
        print(f"archive rejected: invalid or truncated tar stream ({type(exc).__name__})", file=sys.stderr)
        return 1
    finally:
        if root_fd is not None:
            os.close(root_fd)

    if writable_entries:
        print(f"archive warning: {writable_entries} world-writable entries", file=sys.stderr)
    print(total_bytes)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
