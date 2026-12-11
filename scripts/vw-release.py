#!/usr/bin/env python3
import argparse
import gzip
import hashlib
import io
from pathlib import Path
import re
import subprocess
import sys
import zipfile


def git(repository, *arguments):
    return subprocess.check_output(["git", "-c", "core.autocrlf=false", "-c", "core.eol=lf", "-c", "tar.umask=0022",
                                    "-C", str(repository), *arguments])


def release_commit(repository, tag, expected):
    if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag):
        raise ValueError("release tag must use vMAJOR.MINOR.PATCH")
    commit = git(repository, "rev-parse", "--verify", f"refs/tags/{tag}^{{commit}}").decode().strip()
    if commit != expected:
        raise ValueError("release tag no longer points at the checked commit")
    manager = git(repository, "show", commit + ":scripts/vw-manager.sh").decode("utf-8")
    if re.findall(r'^VERSION="([0-9.]+)"$', manager, re.MULTILINE) != [tag[1:]]:
        raise ValueError("release tag and manager VERSION disagree")
    return commit


def asset_names(tag):
    prefix = "vaultwarden-backup-manager-" + tag
    return [prefix + ".tar.gz", prefix + ".zip"]


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as source:
        while chunk := source.read(1024 * 1024):
            digest.update(chunk)
    return digest.hexdigest()


def build(repository, tag, expected, directory):
    commit = release_commit(repository, tag, expected)
    directory.mkdir(parents=True, exist_ok=False)
    prefix = "vaultwarden-backup-manager-" + tag + "/"
    names = asset_names(tag)
    for name, archive_format in zip(names, ("tar.gz", "zip")):
        with (directory / name).open("xb") as output:
            subprocess.run(["git", "-c", "core.autocrlf=false", "-c", "core.eol=lf", "-c", "tar.umask=0022",
                            "-C", str(repository), "archive", "--format=" + archive_format,
                            "--prefix=" + prefix, commit], stdout=output, check=True)
    content = "".join(sha256(directory / name) + "  " + name + "\n" for name in names)
    with (directory / "SHA256SUMS").open("x", encoding="ascii", newline="\n") as output:
        output.write(content)


def verify(repository, tag, expected, directory):
    commit = release_commit(repository, tag, expected)
    names = asset_names(tag)
    if sorted(path.name for path in directory.iterdir()) != sorted(names + ["SHA256SUMS"]):
        raise ValueError("release must contain exactly the tarball, zip and SHA256SUMS")
    checksums = (directory / "SHA256SUMS").read_text(encoding="ascii").splitlines()
    if len(checksums) != 2:
        raise ValueError("SHA256SUMS must contain exactly two entries")
    for name, line in zip(names, checksums):
        if line != sha256(directory / name) + "  " + name:
            raise ValueError("release checksum mismatch for " + name)
    prefix = "vaultwarden-backup-manager-" + tag + "/"
    expected_tar = git(repository, "archive", "--format=tar", "--prefix=" + prefix, commit)
    with gzip.open(directory / names[0], "rb") as archive:
        if archive.read() != expected_tar:
            raise ValueError("tarball does not match the exact tag tree")
    expected_zip = git(repository, "archive", "--format=zip", "--prefix=" + prefix, commit)
    with zipfile.ZipFile(io.BytesIO(expected_zip)) as reference, zipfile.ZipFile(directory / names[1]) as archive:
        if archive.namelist() != reference.namelist() or archive.comment != reference.comment:
            raise ValueError("zip archive does not match the exact tag tree")
        for actual, original in zip(archive.infolist(), reference.infolist()):
            if (actual.external_attr != original.external_attr
                    or archive.read(actual) != reference.read(original)):
                raise ValueError("zip archive does not match the exact tag tree")
    print("PASS: release checksums, tarball and zip match " + commit)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=("build", "verify"))
    parser.add_argument("--repository", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--tag", required=True)
    parser.add_argument("--commit", required=True)
    parser.add_argument("--directory", type=Path, required=True)
    arguments = parser.parse_args()
    if not re.fullmatch(r"[a-f0-9]{40,64}", arguments.commit):
        parser.error("commit must be a full object ID")
    try:
        operation = build if arguments.command == "build" else verify
        operation(arguments.repository, arguments.tag, arguments.commit, arguments.directory)
    except (OSError, ValueError, zipfile.BadZipFile, subprocess.CalledProcessError) as error:
        print("Release validation failed: " + str(error), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
