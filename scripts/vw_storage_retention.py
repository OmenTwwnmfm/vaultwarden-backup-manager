from datetime import datetime, timezone
from pathlib import Path
import hashlib
import http.client
import os
import re
import subprocess
import sys
import time
from vw_storage_integrity import file_digest, verify_local, verify_member
from vw_storage_layout import archive_name_for_local_path, group_name, local_group_paths, local_is_grouped, local_keep_paths, local_member_path, local_sets, members_for, regular_file
from vw_storage_signing import verify_signature
from vw_storage_types import CHUNK_SIZE


def delete_local(directory, name, data_dir, repo_dir):
    directory = Path(directory).resolve(strict=True)
    if str(directory) in (directory.anchor, "/var", "/var/lib", "/opt", "/root", "/home", "/etc", "/usr"):
        raise ValueError("本地备份目录必须是专用子目录")
    for other in (data_dir, repo_dir):
        if not other:
            continue
        other = Path(other).resolve()
        if directory == other or directory in other.parents or other in directory.parents:
            raise ValueError("备份目录与数据目录或 Git 工作目录重叠")
    members = members_for(name)
    if any(os.path.lexists(path) for path in local_keep_paths(directory, name)):
        raise ValueError("该备份有 .keep 保护标记，请先确认并取消保护")
    paths = local_group_paths(directory, name)
    if not paths:
        raise ValueError("本地备份组不存在")
    if any(not regular_file(path) for path in paths):
        raise ValueError("备份组包含链接或非普通文件，删除已停止")
    for path in paths:
        path.unlink()
    grouped = directory / group_name(name)
    if grouped.is_dir() and not any(grouped.iterdir()):
        grouped.rmdir()
    return len(paths)


def set_local_keep(directory, name, protected):
    directory = Path(directory).resolve(strict=True)
    members = members_for(name)
    paths = local_group_paths(directory, name)
    if not paths:
        raise ValueError("本地备份组不存在")
    if any(not regular_file(path) for path in paths):
        raise ValueError("备份组包含链接或非普通文件")
    marker_text = f"Protected by Vaultwarden Backup Manager on {datetime.now(timezone.utc).isoformat()}\n"
    if protected:
        if local_is_grouped(directory, name):
            marker = directory / group_name(name) / ".keep"
        else:
            marker = directory / (name + ".keep")
        if not os.path.lexists(marker):
            with marker.open("x", encoding="ascii") as output:
                output.write(marker_text)
        return
    if any(os.path.lexists(marker) and not regular_file(marker) for marker in local_keep_paths(directory, name)):
        raise ValueError("保护标记包含链接或非普通文件")
    for marker in local_keep_paths(directory, name):
        marker.unlink(missing_ok=True)


def prune_local(directory, retention_days, now=None, *, replica=None, pending=None):
    if not isinstance(retention_days, int) or retention_days < 1:
        raise ValueError("本地备份保留天数必须为正整数")
    directory = Path(directory).resolve(strict=True)
    cutoff = (time.time() if now is None else now) - retention_days * 86400
    removed = []
    for row in local_sets(directory):
        name = row["name"]
        if name.startswith("pre-restore-") or queued(pending, name):
            continue
        archive = local_member_path(directory, name, name)
        if not regular_file(archive) or archive.stat().st_mtime >= cutoff:
            continue
        members = members_for(name)
        group = local_group_paths(directory, name)
        if any(os.path.lexists(path) for path in local_keep_paths(directory, name)):
            continue
        if any(not regular_file(path) for path in group):
            continue
        try:
            verify_local(archive)
            if any(path.name.startswith(name.removesuffix(".tar.gz.age") + ".manifest") for path in group):
                verify_member(local_member_path(directory, name, members[2]))
            if replica is None or not all(replica(path) for path in group):
                raise ValueError("副本缺失或内容不同")
        except (OSError, ValueError, http.client.HTTPException):
            print(f"保留本地备份 {name}：无法确认有完整副本。", file=sys.stderr)
            continue
        for path in group:
            path.unlink()
        grouped = directory / group_name(name)
        if grouped.is_dir() and not any(grouped.iterdir()):
            grouped.rmdir()
        removed.append(name)
    return removed


def queued(pending, name):
    return pending is not None and any((pending / target / name).exists() for target in ("github", "webdav"))


def prune_github(directory, days, local_directory, signing_directory, pending=None, minimum=7):
    if days < 1 or minimum < 1:
        raise ValueError("GitHub 保留配置无效")
    directory = Path(directory)
    rows = [row for row in local_sets(directory) if row["name"].startswith("vw-")]
    cutoff = time.time() - (days + 1) * 86400
    verified = []
    for row in rows:
        name = row["name"]
        try:
            if len(local_group_paths(directory, name)) != 6:
                continue
            for member in (name, members_for(name)[2]):
                verify_signature(local_member_path(directory, name, member), signing_directory)
        except (OSError, ValueError, subprocess.SubprocessError):
            continue
        verified.append(name)
        if len(verified) >= minimum:
            break
    if len(verified) < minimum:
        return []
    newest = datetime.strptime(re.search(r"\d{8}-\d{6}", verified[0])[0], "%Y%m%d-%H%M%S").replace(tzinfo=timezone.utc).timestamp()
    if newest < cutoff:
        return []
    deleted = []
    for row in rows:
        name = row["name"]
        if name >= verified[minimum - 1] or queued(pending, name):
            continue
        stamp = datetime.strptime(re.search(r"\d{8}-\d{6}", name)[0], "%Y%m%d-%H%M%S").replace(tzinfo=timezone.utc).timestamp()
        if stamp >= cutoff or any(os.path.lexists(path) for path in local_keep_paths(directory, name) + local_keep_paths(local_directory, name)):
            continue
        try:
            if len(local_group_paths(directory, name)) != 6:
                continue
            for member in (name, members_for(name)[2]):
                verify_signature(local_member_path(directory, name, member), signing_directory)
        except (OSError, ValueError, subprocess.SubprocessError):
            continue
        paths = local_group_paths(directory, name)
        delete_local(directory, name, "", "")
        deleted.extend(str(path.relative_to(directory)) for path in paths)
    return deleted


def git_replica(repo, commit, path):
    canonical = archive_name_for_local_path(path)
    marker_paths = [member + ".keep" for member in members_for(canonical)]
    prefix = group_name(canonical) + "/"
    marker_paths.extend(prefix + member + ".keep" for member in members_for(canonical))
    marker_paths.append(prefix + ".keep")
    if any(subprocess.run(["git", "-C", str(repo), "cat-file", "-e", commit + ":" + marker], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0 for marker in marker_paths):
        return False
    grouped = subprocess.run(["git", "-C", str(repo), "cat-file", "-e", commit + ":" + group_name(canonical)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0
    relative = (prefix if grouped else "") + path.name
    with subprocess.Popen(["git", "-C", str(repo), "cat-file", "blob", commit + ":" + relative], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as process:
        digest = hashlib.sha256()
        while chunk := process.stdout.read(CHUNK_SIZE):
            digest.update(chunk)
        return process.wait() == 0 and digest.hexdigest() == file_digest(path)
