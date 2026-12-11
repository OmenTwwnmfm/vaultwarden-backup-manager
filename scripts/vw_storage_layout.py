from pathlib import Path
import os
import re
import stat
from vw_storage_types import ARCHIVE_PATTERN, MEMBER_PATTERN


def regular_file(path):
    try:
        metadata = path.lstat()
    except (FileNotFoundError, NotADirectoryError):
        return False
    return stat.S_ISREG(metadata.st_mode) and metadata.st_nlink == 1


def require_archive(name):
    if not ARCHIVE_PATTERN.fullmatch(name):
        raise ValueError("备份文件名无效")
    return name


def members_for(name):
    require_archive(name)
    manifest = name.removesuffix(".tar.gz.age") + ".manifest.json.age"
    return [name, name + ".sha256", manifest, manifest + ".sha256", name + ".sha256.sig", manifest + ".sha256.sig"]


def group_name(name):
    require_archive(name)
    return name.removesuffix(".tar.gz.age")


def local_group_directory(directory, name):
    directory = Path(directory)
    grouped_dir = directory / group_name(name)
    if os.path.lexists(grouped_dir) and (grouped_dir.is_symlink() or not grouped_dir.is_dir()):
        raise ValueError("备份组目录不能是链接或非目录文件")
    if grouped_dir.is_dir() and not grouped_dir.is_symlink():
        if any(os.path.lexists(grouped_dir / candidate) for candidate in members_for(name)) or os.path.lexists(grouped_dir / ".keep"):
            return grouped_dir
    return directory


def local_member_path(directory, name, member):
    return local_group_directory(directory, name) / member


def archive_leaf(name):
    leaf = str(name).rstrip("/").rsplit("/", 1)[-1]
    return require_archive(leaf)


def member_leaf(name):
    leaf = str(name).rstrip("/").rsplit("/", 1)[-1]
    for suffix in (".sha256.sig", ".sha256", ".keep"):
        if leaf.endswith(suffix):
            leaf = leaf[:-len(suffix)]
    return leaf


def remote_members_for(name):
    leaf = archive_leaf(name)
    prefix = ""
    text = str(name).rstrip("/")
    if "/" in text:
        group = text.rsplit("/", 1)[0]
        if group != group_name(leaf):
            raise ValueError("远端备份目录名无效")
        prefix = group + "/"
    return [prefix + member for member in members_for(leaf)]


def remote_group_path(name):
    """Return the remote directory path for a grouped archive, or empty for flat."""
    text = str(name).rstrip("/")
    leaf = archive_leaf(text)
    if "/" not in text:
        return ""
    group = text.rsplit("/", 1)[0]
    if group != group_name(leaf):
        raise ValueError("远端备份目录名无效")
    return group


def remote_keep_names(name):
    members = remote_members_for(name)
    group = remote_group_path(name)
    if group:
        return ([group + "/.keep"] + [member + ".keep" for member in members]
                + [archive_leaf(name) + ".keep"]
                + [member.rsplit("/", 1)[-1] + ".keep" for member in members])
    return [archive_leaf(name) + ".keep"] + [member + ".keep" for member in members]


def find_remote_archive(names, archive):
    archive = archive_leaf(archive)
    grouped = group_name(archive) + "/" + archive
    return grouped if grouped in names else archive if archive in names else None


def resolve_remote_archive(names, archive):
    """Resolve a canonical archive name to its grouped or legacy remote path."""
    archive = archive_leaf(archive)
    grouped = group_name(archive) + "/" + archive
    if grouped in names:
        return grouped
    if archive in names:
        return archive
    raise ValueError("远端备份组不存在")


def resolve_remote_group(names, archive):
    """Resolve a group when only its manifest sidecar is present remotely."""
    archive = archive_leaf(archive)
    manifest = members_for(archive)[2]
    grouped = group_name(archive) + "/" + manifest
    if grouped in names:
        return group_name(archive) + "/"
    if manifest in names:
        return ""
    raise ValueError("远端部署清单不存在")


def remote_archive_for_local(path):
    path = Path(path)
    name = require_archive(path.name)
    if path.parent.name == group_name(name):
        return path.parent.name + "/" + name
    return name


def archive_name_for_local_path(path):
    """Return the canonical archive name owning a local group member."""
    path = Path(path)
    if re.fullmatch(r"(?:vw|pre-restore)-\d{8}-\d{6}(?:-\d+)?", path.parent.name):
        return path.parent.name + ".tar.gz.age"
    leaf = path.name
    for suffix in (".sha256.sig", ".sha256"):
        if leaf.endswith(suffix):
            leaf = leaf[:-len(suffix)]
    if leaf.endswith(".manifest.json.age"):
        leaf = leaf.removesuffix(".manifest.json.age") + ".tar.gz.age"
    return require_archive(leaf)


def remote_name_valid(name, *, temporary=False):
    text = str(name).rstrip("/")
    if not text or text.startswith("/") or "//" in text:
        return False
    upload_suffix = ""
    if ".upload-" in text:
        base, upload_suffix = text.rsplit(".upload-", 1)
        if not re.fullmatch(r"[a-f0-9]{32}", upload_suffix):
            return False
        if not temporary:
            return False
        text = base
    parts = text.split("/")
    if len(parts) == 1:
        return bool(
            MEMBER_PATTERN.fullmatch(parts[0])
            or parts[0].endswith(".keep") and MEMBER_PATTERN.fullmatch(parts[0][:-5])
            or re.fullmatch(r"(?:vw|pre-restore)-\d{8}-\d{6}(?:-\d+)?", parts[0])
            or parts[0].endswith(".keep") and re.fullmatch(r"(?:vw|pre-restore)-\d{8}-\d{6}(?:-\d+)?", parts[0][:-5])
        )
    if len(parts) != 2 or not re.fullmatch(r"(?:vw|pre-restore)-\d{8}-\d{6}(?:-\d+)?", parts[0]):
        return False
    member = parts[1]
    if member == ".keep":
        return True
    match = MEMBER_PATTERN.fullmatch(member)
    if match is None and member.endswith(".keep"):
        match = MEMBER_PATTERN.fullmatch(member[:-5])
    return match is not None and match[1] == parts[0]


def local_group_paths(directory, name):
    parent = local_group_directory(directory, name)
    return [parent / member for member in members_for(name) if os.path.lexists(parent / member)]


def local_is_grouped(directory, name):
    archive = local_member_path(directory, name, name)
    return archive.parent != Path(directory)


def local_keep_paths(directory, name):
    directory = Path(directory)
    group = directory / group_name(name)
    parent = local_group_directory(directory, name)
    markers = [directory / (member + ".keep") for member in members_for(name)]
    if group.is_dir() and not group.is_symlink():
        markers.append(group / ".keep")
    markers.extend(parent / (member + ".keep") for member in members_for(name))
    return markers


def local_sets(directory):
    directory = Path(directory)
    names = set()
    candidates = list(directory.iterdir())
    for child in tuple(candidates):
        if re.fullmatch(r"(?:vw|pre-restore)-\d{8}-\d{6}(?:-\d+)?", child.name) and child.is_dir() and not child.is_symlink():
            candidates.extend(child.iterdir())
    for path in candidates:
        match = MEMBER_PATTERN.fullmatch(path.name)
        if match and not match[0].endswith(".keep") and path.parent in (directory, directory / match[1]):
            names.add(match[1] + ".tar.gz.age")
    rows = []
    for name in sorted(names, key=lambda value: re.search(r"\d{8}-\d{6}", value)[0], reverse=True):
        members = members_for(name)
        paths = local_group_paths(directory, name)
        protected = any(os.path.lexists(path) for path in local_keep_paths(directory, name))
        safe_files = all(regular_file(path) for path in paths)
        archive = local_member_path(directory, name, name)
        rows.append({
            "name": name,
            "bytes": sum(path.lstat().st_size for path in paths),
            "files": len(paths),
            "protected": protected,
            "ready": safe_files and all(regular_file(local_member_path(directory, name, member)) for member in members[:2]),
            "kind": "恢复前快照" if name.startswith("pre-restore-") else "常规备份",
            "path": str(archive),
        })
    return rows
