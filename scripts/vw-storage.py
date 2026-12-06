#!/usr/bin/env python3
import argparse
import base64
from contextlib import contextmanager
import hashlib
import http.client
from datetime import datetime, timezone
from email.utils import parsedate_to_datetime
import json
import os
from pathlib import Path
import re
import shutil
import ssl
import stat
import subprocess
import sys
import tempfile
import time
import urllib.parse
import uuid
import xml.etree.ElementTree as ET


ARCHIVE_PATTERN = re.compile(r"(?:vw|pre-restore)-\d{8}-\d{6}(?:-\d+)?\.tar\.gz\.age\Z")
MEMBER_PATTERN = re.compile(
    r"((?:vw|pre-restore)-\d{8}-\d{6}(?:-\d+)?)(?:\.tar\.gz\.age|\.manifest\.json\.age)(?:\.sha256(?:\.sig)?|\.keep)?\Z"
)
DEFAULT_CONFIG = "/etc/vaultwarden-webdav.json"
SIGNING_DIRECTORY = "/etc/vaultwarden-backup-signing"
CHUNK_SIZE = 1024 * 1024
MANIFEST_LIMIT = 1024 * 1024


class WebDAVStatusError(ValueError):
    def __init__(self, method, status):
        self.status = status
        super().__init__(f"WebDAV {method} 返回 HTTP {status}")


class MissingSignature(ValueError):
    pass


class SignerTrustRequired(ValueError):
    pass


class WizardConfigRecoveryRequired(ValueError):
    pass


def regular_file(path):
    return path.is_file() and not path.is_symlink() and path.stat().st_nlink == 1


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


def local_member_path(directory, name, member):
    directory = Path(directory)
    grouped_dir = directory / group_name(name)
    grouped = grouped_dir / member
    flat = directory / member
    if os.path.lexists(grouped_dir) and (grouped_dir.is_symlink() or not grouped_dir.is_dir()):
        raise ValueError("备份组目录不能是链接或非目录文件")
    if grouped_dir.is_dir() and not grouped_dir.is_symlink():
        if any(os.path.lexists(grouped_dir / candidate) for candidate in members_for(name)) or os.path.lexists(grouped_dir / ".keep"):
            return grouped
    return flat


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
    return [local_member_path(directory, name, member) for member in members_for(name)
            if os.path.lexists(local_member_path(directory, name, member))]


def local_is_grouped(directory, name):
    archive = local_member_path(directory, name, name)
    return archive.parent != Path(directory)


def local_keep_paths(directory, name):
    directory = Path(directory)
    group = directory / group_name(name)
    markers = [directory / (member + ".keep") for member in members_for(name)]
    if group.is_dir() and not group.is_symlink():
        markers.append(group / ".keep")
    markers.extend(local_member_path(directory, name, member + ".keep") for member in members_for(name))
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


def checksum_value(content, name):
    try:
        text = content.decode("ascii")
    except UnicodeDecodeError as error:
        raise ValueError("SHA256 文件编码无效") from error
    match = re.fullmatch(r"([a-fA-F0-9]{64}) [ *]([^\r\n]+)(?:\r?\n)?", text)
    if not match or match[2] != name:
        raise ValueError("SHA256 必须且只能校验所选文件的原始文件名")
    return match[1].lower()


def file_digest(path):
    with path.open("rb") as source:
        digest = hashlib.sha256()
        while chunk := source.read(CHUNK_SIZE):
            digest.update(chunk)
        return digest.hexdigest()


def verify_local(archive):
    archive = Path(archive)
    require_archive(archive.name)
    checksum = Path(str(archive) + ".sha256")
    if not regular_file(archive) or not regular_file(checksum):
        raise ValueError("备份及配套 SHA256 必须为独立的普通文件")
    if checksum.stat().st_size > 4096:
        raise ValueError("SHA256 文件过大")
    expected = checksum_value(checksum.read_bytes(), archive.name)
    with archive.open("rb") as source:
        if source.readline(100) != b"age-encryption.org/v1\n":
            raise ValueError("备份的 age 文件头无效")
    if file_digest(archive) != expected:
        raise ValueError("备份 SHA256 不匹配")
    return expected


def verify_member(path):
    path = Path(path)
    if not MEMBER_PATTERN.fullmatch(path.name) or not path.name.endswith(".manifest.json.age"):
        raise ValueError("部署清单文件名无效")
    if not regular_file(path) or path.stat().st_size > MANIFEST_LIMIT:
        raise ValueError("部署清单不是普通文件或超过大小限制")
    checksum = Path(str(path) + ".sha256")
    if not regular_file(checksum) or checksum.stat().st_size > 4096:
        raise ValueError("配套 SHA256 文件缺失或无效")
    expected = checksum_value(checksum.read_bytes(), path.name)
    if file_digest(path) != expected:
        raise ValueError("文件 SHA256 不匹配")
    return expected


def trusted_file(path, *, private=False):
    if not regular_file(path):
        return False
    if os.name != "posix":
        return True
    metadata = path.stat()
    parent = path.parent
    for directory in (parent, *parent.parents):
        if directory.is_symlink() or directory.stat().st_uid != 0 or directory.stat().st_mode & 0o022:
            return False
    return metadata.st_uid == 0 and not metadata.st_mode & 0o022 and (not private or stat.S_IMODE(metadata.st_mode) == 0o600)


def initialize_signing(directory):
    directory = Path(directory)
    directory.mkdir(mode=0o700, exist_ok=True)
    key = directory / "backup"
    signers = directory / "allowed_signers"
    public_key = key.with_suffix(".pub")
    if any(os.path.lexists(path) for path in (key, public_key, signers)):
        raise ValueError("签名目录已有密钥或信任配置，请保留原配置")
    if directory.is_symlink() or (os.name == "posix" and (directory.stat().st_uid != 0 or directory.stat().st_mode & 0o022)):
        raise ValueError("签名目录权限不安全")
    subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "vbm-backup", "-f", str(key)], check=True)
    with signers.open("x", encoding="ascii") as stream:
        stream.write("vbm-backup " + public_key.read_text(encoding="ascii"))


def check_signing_key(directory, deploy_key=None):
    directory = Path(directory)
    key = directory / "backup"
    if not trusted_file(key, private=True) or not trusted_file(directory / "allowed_signers"):
        raise ValueError("签名密钥或可信签名者文件缺失或权限不安全，请在菜单 [03] 初始化")
    if deploy_key and Path(deploy_key).is_file():
        public_keys = [
            subprocess.check_output(["ssh-keygen", "-y", "-P", "", "-f", str(path)], stderr=subprocess.DEVNULL, timeout=10).split()[:2]
            for path in (key, deploy_key)
        ]
        if public_keys[0] == public_keys[1]:
            raise ValueError("备份签名密钥必须独立于 GitHub Deploy Key")
    return key


def sign_backup(path, directory):
    key = check_signing_key(directory)
    checksum = Path(str(path) + ".sha256")
    if os.path.lexists(str(checksum) + ".sig"):
        raise ValueError("签名文件已存在")
    subprocess.run(["ssh-keygen", "-Y", "sign", "-f", str(key), "-n", "vbm-backup", str(checksum)], check=True, stderr=subprocess.DEVNULL, timeout=10)
    verify_signature(path, directory)


def signed_payload(path):
    path = Path(path)
    checksum = Path(str(path) + ".sha256")
    signature = Path(str(checksum) + ".sig")
    if not os.path.lexists(signature):
        raise MissingSignature("备份没有签名")
    if not regular_file(path):
        raise ValueError("签名文件对应的备份必须是独立的普通文件")
    if not regular_file(checksum) or checksum.stat().st_size > 4096:
        raise ValueError("签名对应的 SHA256 文件无效")
    if not regular_file(signature) or signature.stat().st_size > 4096:
        raise ValueError("签名文件无效")
    checksum_bytes = checksum.read_bytes()
    expected = checksum_value(checksum_bytes, path.name)
    if file_digest(path) != expected:
        raise ValueError("备份 SHA256 不匹配")
    return checksum_bytes, signature


def check_payload_signature(checksum_bytes, signature, signers=None):
    operation = (
        ["verify", "-f", str(signers), "-I", "vbm-backup"]
        if signers is not None else ["check-novalidate"]
    )
    result = subprocess.run(
        ["ssh-keygen", "-Y", *operation, "-n", "vbm-backup", "-s", str(signature)],
        input=checksum_bytes, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10,
    )
    return result.returncode == 0


def verify_signature(path, directory):
    signers = Path(directory) / "allowed_signers"
    checksum_bytes, signature = signed_payload(path)
    if os.path.lexists(signers):
        if not trusted_file(signers) or signers.stat().st_size > 1024 * 1024:
            raise ValueError("allowed_signers 权限不安全或文件过大")
        if check_payload_signature(checksum_bytes, signature, signers):
            return
    if not check_payload_signature(checksum_bytes, signature):
        raise ValueError("备份签名无效，与配套 SHA256 文件不匹配或签名已损坏")
    raise SignerTrustRequired("当前 allowed_signers 未信任此备份签名者；请为本次操作提供可信签名公钥")


def parse_signer_entry(value):
    if not isinstance(value, str) or len(value) > 8192 or any(ord(character) < 32 or ord(character) == 127 for character in value):
        raise ValueError("公钥行格式无效、过长或含控制字符")
    fields = value.strip().split()
    if fields and fields[0] == "vbm-backup":
        if len(fields) < 3:
            raise ValueError("allowed_signers 行缺少公钥")
        key_type, key_blob = fields[1:3]
    else:
        if len(fields) < 2:
            raise ValueError("请输入 OpenSSH 公钥或 vbm-backup allowed_signers 行")
        key_type, key_blob = fields[:2]
    if not key_type.startswith(("ssh-", "ecdsa-", "sk-")):
        raise ValueError("只接受 OpenSSH 公钥格式")
    with tempfile.TemporaryDirectory(prefix="vbm-signer-key-") as temporary:
        public_key = Path(temporary) / "candidate.pub"
        public_key.write_text(f"{key_type} {key_blob}\n", encoding="ascii")
        try:
            output = subprocess.check_output(
                ["ssh-keygen", "-lf", str(public_key), "-E", "sha256"],
                stderr=subprocess.DEVNULL, timeout=10, text=True,
            )
        except (subprocess.CalledProcessError, UnicodeError) as error:
            raise ValueError("OpenSSH 公钥无效") from error
    fingerprint_fields = output.split()
    if len(fingerprint_fields) < 2 or not fingerprint_fields[1].startswith("SHA256:"):
        raise ValueError("无法计算 OpenSSH 公钥指纹")
    return f"vbm-backup {key_type} {key_blob}", fingerprint_fields[1]


def verify_signature_candidate(path, signer_entry):
    canonical, fingerprint = parse_signer_entry(signer_entry)
    checksum_bytes, signature = signed_payload(path)
    with tempfile.TemporaryDirectory(prefix="vbm-candidate-signers-") as temporary:
        signers = Path(temporary) / "allowed_signers"
        signers.write_text(canonical + "\n", encoding="ascii")
        valid = check_payload_signature(checksum_bytes, signature, signers)
    if not valid:
        raise ValueError("候选公钥不能验证所选备份的签名；请核实签名及公钥来源")
    return fingerprint


@contextmanager
def signer_lock(directory):
    import fcntl
    lock_path = Path(directory) / ".allowed_signers.lock"
    descriptor = os.open(lock_path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        metadata = os.fstat(descriptor)
        if not stat.S_ISREG(metadata.st_mode) or metadata.st_nlink != 1 or not trusted_file(lock_path, private=True):
            raise ValueError("allowed_signers 锁文件权限不安全")
        fcntl.flock(descriptor, fcntl.LOCK_EX)
        yield
    finally:
        os.close(descriptor)


def trust_signature_candidate(path, directory, signer_entry):
    canonical, fingerprint = parse_signer_entry(signer_entry)
    verify_signature_candidate(path, canonical)
    directory = Path(directory)
    with signer_lock(directory):
        append_trusted_signer(directory, canonical)
    return fingerprint


def append_trusted_signer(directory, canonical):
    signers = directory / "allowed_signers"
    if not trusted_file(signers) or signers.stat().st_size > 1024 * 1024:
        raise ValueError("allowed_signers 权限不安全或文件过大")
    try:
        existing = signers.read_text(encoding="ascii")
    except (UnicodeDecodeError, OSError) as error:
        raise ValueError("allowed_signers 不是有效的 ASCII 文本") from error
    lines = [line.strip() for line in existing.splitlines() if line.strip()]
    if any(line.split()[:3] == canonical.split() for line in lines):
        return
    if any(any(ord(character) < 32 or ord(character) == 127 for character in line) for line in lines):
        raise ValueError("allowed_signers 含有控制字符")
    content = existing
    if content and not content.endswith("\n"):
        content += "\n"
    content += canonical + "\n"
    descriptor, temporary = tempfile.mkstemp(prefix=signers.name + ".", dir=signers.parent)
    try:
        with os.fdopen(descriptor, "w", encoding="ascii") as output:
            os.chmod(temporary, stat.S_IMODE(signers.stat().st_mode))
            output.write(content)
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary, signers)
        if os.name == "posix":
            parent_fd = os.open(signers.parent, os.O_RDONLY | os.O_DIRECTORY)
            try:
                os.fsync(parent_fd)
            finally:
                os.close(parent_fd)
    finally:
        Path(temporary).unlink(missing_ok=True)


def read_signer_entry():
    raw = sys.stdin.buffer.read(8194)
    if len(raw) > 8192:
        raise ValueError("公钥行超过 8192 字节")
    try:
        value = raw.decode("ascii")
    except UnicodeDecodeError as error:
        raise ValueError("OpenSSH 公钥必须是 ASCII 文本") from error
    value = value.removesuffix("\n")
    if "\n" in value or "\r" in value:
        raise ValueError("每次只能输入一行 OpenSSH 公钥")
    return value


def parse_webdav_xml(content):
    xml_text = content.decode("utf-8-sig")
    if "<!DOCTYPE" in xml_text.upper() or "<!ENTITY" in xml_text.upper():
        raise ValueError("WebDAV XML 包含不受支持的声明")
    return ET.fromstring(xml_text)


class WebDAV:
    def __init__(self, config):
        if not isinstance(config, dict) or any(not isinstance(config.get(field, ""), str) for field in ("url", "username", "secret")):
            raise ValueError("WebDAV 配置字段格式无效")
        parsed = urllib.parse.urlsplit(config["url"])
        if parsed.scheme not in ("https", "http") or not parsed.hostname or "@" in parsed.netloc or parsed.query or parsed.fragment or not parsed.netloc.isprintable():
            raise ValueError("WebDAV 地址须为专用目录 URL，凭据请填写到用户名和密码字段")
        if parsed.scheme == "http" and parsed.hostname not in ("localhost", "127.0.0.1", "::1"):
            raise ValueError("远程 WebDAV 必须使用 HTTPS")
        decoded = urllib.parse.unquote(parsed.path)
        if any(part in (".", "..") for part in decoded.split("/")) or any(ord(char) < 32 for char in decoded) or "\\" in decoded:
            raise ValueError("WebDAV 目录路径无效")
        if re.search(r"%[a-fA-F0-9]{2}", decoded):
            raise ValueError("WebDAV 目录路径不接受多重编码")
        components = [part for part in decoded.split("/") if part]
        if not components or components[-1] != "vbm":
            decoded = decoded.rstrip("/") + "/vbm"
        self.parsed = parsed
        self.path = urllib.parse.quote(decoded.rstrip("/") + "/", safe="/")
        if self.path in ("/", ""):
            raise ValueError("WebDAV URL 必须指向专用备份子目录")
        username = config.get("username", "")
        secret = config.get("secret", "")
        if ":" in username or any(char in username + secret for char in "\r\n\x00"):
            raise ValueError("WebDAV 凭据格式无效")
        token = base64.b64encode((username + ":" + secret).encode("utf-8")).decode("ascii")
        self.authorization = "Basic " + token

    def backup_url(self):
        return urllib.parse.urlunsplit((self.parsed.scheme, self.parsed.netloc, self.path, "", ""))

    def request(self, method, name="", body=None, headers=None):
        if name and not remote_name_valid(name, temporary=True):
            raise ValueError("WebDAV 文件名无效")
        connection_type = http.client.HTTPSConnection if self.parsed.scheme == "https" else http.client.HTTPConnection
        options = {"timeout": 60}
        if self.parsed.scheme == "https":
            options["context"] = ssl.create_default_context()
        connection = connection_type(self.parsed.hostname, self.parsed.port, **options)
        request_headers = {"Authorization": self.authorization, "Accept-Encoding": "identity"}
        request_headers.update(headers or {})
        try:
            connection.request(method, self.path + urllib.parse.quote(name, safe="/"), body=body, headers=request_headers)
            response = connection.getresponse()
            if response.status not in (200, 201, 204, 207):
                raise WebDAVStatusError(method, response.status)
            return connection, response
        except BaseException:
            connection.close()
            raise

    def small_request(self, method, name="", body=None, headers=None, limit=4096):
        connection, response = self.request(method, name, body, headers)
        try:
            content = response.read(limit + 1)
            if len(content) > limit:
                raise ValueError("WebDAV 响应超过大小限制")
            return content
        finally:
            connection.close()

    def ensure_directory(self):
        body = b'<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/></d:prop></d:propfind>'
        headers = {"Depth": "0", "Content-Type": "application/xml"}
        try:
            content = self.small_request("PROPFIND", body=body, headers=headers)
        except WebDAVStatusError as error:
            if error.status != 404:
                raise
            try:
                self.small_request("MKCOL")
            except WebDAVStatusError as create_error:
                if create_error.status == 409:
                    raise ValueError("WebDAV 上级目录不存在：请先在 WebDAV 服务端创建所填写的目录，工具只会在其下自动创建 vbm 子目录") from create_error
                if create_error.status not in (405, 409):
                    raise
            content = self.small_request("PROPFIND", body=body, headers=headers)
        root = parse_webdav_xml(content)
        collection = any(
            resource is not None and resource.find("{DAV:}collection") is not None
            for resource in root.findall(".//{DAV:}resourcetype")
        )
        if root.tag != "{DAV:}multistatus" or not collection:
            raise ValueError("WebDAV vbm 目录不存在或不是集合")

    def list_members(self):
        return set(self.directory_members())

    def directory_members(self, *, temporary=False):
        body = b'<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/><d:getlastmodified/></d:prop></d:propfind>'
        content = self.small_request("PROPFIND", body=body, headers={"Depth": "1", "Content-Type": "application/xml"}, limit=8 * 1024 * 1024)
        names = {}
        base_path = urllib.parse.unquote(self.path)
        collections = []

        def collect(payload, prefix="", request_base=base_path):
            root = parse_webdav_xml(payload)
            if root.tag != "{DAV:}multistatus":
                raise ValueError("WebDAV 未返回 multistatus 列表")
            for entry in root.findall("{DAV:}response"):
                href = urllib.parse.urlsplit(entry.findtext("{DAV:}href", ""))
                if href.netloc and (href.netloc != self.parsed.netloc or href.scheme != self.parsed.scheme):
                    continue
                if href.query or href.fragment:
                    continue
                path = urllib.parse.unquote(href.path)
                if not path.startswith("/"):
                    path = request_base + path
                if not path.startswith(request_base):
                    continue
                name = prefix + path[len(request_base):].strip("/")
                resource_type = None
                modified = None
                for propstat in entry.findall("{DAV:}propstat"):
                    status_text = propstat.findtext("{DAV:}status", "")
                    resource = propstat.find("{DAV:}prop/{DAV:}resourcetype")
                    if " 200 " in status_text and resource is not None:
                        resource_type = resource
                        modified = propstat.findtext("{DAV:}prop/{DAV:}getlastmodified")
                        break
                if resource_type is not None and resource_type.find("{DAV:}collection") is not None:
                    if name and "/" not in name and remote_name_valid(name):
                        collections.append(name)
                    continue
                if resource_type is None:
                    continue
                if temporary:
                    basename, separator, suffix = name.rpartition(".upload-")
                    if not separator or not remote_name_valid(name, temporary=True):
                        continue
                elif not remote_name_valid(name):
                    continue
                names[name] = modified

        collect(content)
        for collection in collections:
            child_body = self.small_request(
                "PROPFIND", collection + "/",
                body=body,
                headers={"Depth": "1", "Content-Type": "application/xml"},
                limit=8 * 1024 * 1024,
            )
            child_base = base_path + collection + "/"
            collect(child_body, collection + "/", child_base)
        return names

    def cleanup_uploads(self):
        try:
            for name, modified in self.directory_members(temporary=True).items():
                if not modified:
                    continue
                try:
                    last_modified = parsedate_to_datetime(modified)
                except (ValueError, TypeError, OverflowError):
                    continue
                if last_modified.tzinfo is not None and time.time() - last_modified.timestamp() > 7 * 86400:
                    self.small_request("DELETE", name)
        except (OSError, ValueError, ET.ParseError, http.client.HTTPException):
            print("WebDAV 临时对象清理未完成，下次上传会重试。", file=sys.stderr)

    def list_archives(self, *, manifests=False):
        names = self.list_members()
        suffix = ".manifest.json.age" if manifests else ".tar.gz.age"
        matches = set()
        for name in names:
            if not name.endswith(suffix) or name + ".sha256" not in names:
                continue
            try:
                canonical = archive_leaf(name) if not manifests else member_leaf(name)
            except ValueError:
                continue
            matches.add(canonical)
        return sorted(matches, key=lambda name: re.search(r"\d{8}-\d{6}", name)[0], reverse=True)

    def verify_retention_group(self, name, names, signing_directory):
        remote_archive = resolve_remote_archive(names, name)
        members = remote_members_for(remote_archive)
        if not all(member in names for member in members):
            raise ValueError("远端备份组不完整")
        signers = Path(signing_directory) / "allowed_signers"
        if not trusted_file(signers):
            raise ValueError("无法确认远端保留所需的签名信任")
        with tempfile.TemporaryDirectory(prefix="vw-retention-") as temporary:
            for member in (members[0], members[2]):
                checksum = self.small_request("GET", member + ".sha256")
                expected = checksum_value(checksum, member_leaf(member))
                signature = Path(temporary) / (Path(member).name + ".sig")
                signature.write_bytes(self.small_request("GET", member + ".sha256.sig"))
                if not check_payload_signature(checksum, signature, signers):
                    raise ValueError("远端备份签名不可信")
                if self.remote_digest(member) != expected:
                    raise ValueError("远端备份内容不匹配")

    def matching_replica(self, path, names):
        canonical = archive_name_for_local_path(path)
        remote_name = resolve_remote_archive(names, canonical)
        if any(marker in names for marker in remote_keep_names(remote_name)):
            return False
        expected_members = members_for(canonical)
        if path.name not in expected_members:
            return False
        remote_member = remote_members_for(remote_name)[expected_members.index(path.name)]
        return remote_member in names and file_digest(path) == self.remote_digest(remote_member)

    def prune(self, local_directory, days, minimum, pending=None, *, local_days=None, signing_directory=SIGNING_DIRECTORY):
        if days < 0 or minimum < 1 or (local_days is not None and local_days < 1):
            raise ValueError("WebDAV 保留配置无效")
        local_directory = Path(local_directory)
        if days == 0:
            if local_days is not None:
                names = self.list_members()
                prune_local(local_directory, local_days, replica=lambda path: self.matching_replica(path, names), pending=pending)
            return
        names = self.list_members()
        archives = sorted(
            {archive_leaf(name) for name in names
             if name.endswith(".tar.gz.age") and name + ".sha256" in names
             and archive_leaf(name).startswith("vw-")},
            reverse=True,
        )
        cutoff = time.time() - (days + 1) * 86400
        verified = []
        for name in archives:
            try:
                self.verify_retention_group(name, names, signing_directory)
                verified.append(name)
            except (OSError, ValueError, http.client.HTTPException, subprocess.SubprocessError):
                continue
            if len(verified) >= minimum:
                break
        if len(verified) < minimum:
            print("WebDAV 清理跳过：不足最少数量的完整可信备份。", file=sys.stderr)
            return
        newest_stamp = re.search(r"\d{8}-\d{6}", verified[0])[0]
        if datetime.strptime(newest_stamp, "%Y%m%d-%H%M%S").replace(tzinfo=timezone.utc).timestamp() < cutoff:
            print("WebDAV 清理跳过：没有保留期内的完整可信备份。", file=sys.stderr)
            return
        protected = set(verified)
        removed = set()
        for name in archives:
            remote_name = resolve_remote_archive(names, name)
            members = remote_members_for(remote_name)
            local_name = archive_leaf(name)
            if name in protected or name >= verified[-1] or queued(pending, local_name) or any(marker in names for marker in remote_keep_names(remote_name)) or any(os.path.lexists(path) for path in local_keep_paths(local_directory, local_name)):
                continue
            stamp = re.search(r"\d{8}-\d{6}", name)[0]
            if datetime.strptime(stamp, "%Y%m%d-%H%M%S").replace(tzinfo=timezone.utc).timestamp() >= cutoff:
                continue
            try:
                self.verify_retention_group(name, names, signing_directory)
                self.delete_remote(name)
                names.difference_update(members)
                removed.add(name)
                print(f"WebDAV 已清理：{name}")
            except (OSError, ValueError, http.client.HTTPException, subprocess.SubprocessError):
                print(f"WebDAV 清理未完成，停止删除该组剩余文件：{name}", file=sys.stderr)
        if local_days is not None:
            def replica_check(path):
                canonical = archive_name_for_local_path(path)
                try:
                    remote_name = resolve_remote_archive(names, canonical)
                except ValueError:
                    return canonical in removed
                return self.matching_replica(path, names)
            prune_local(local_directory, local_days, replica=replica_check, pending=pending)

    def remote_digest(self, name):
        connection, response = self.request("GET", name)
        try:
            digest = hashlib.sha256()
            while chunk := response.read(CHUNK_SIZE):
                digest.update(chunk)
            return digest.hexdigest()
        finally:
            connection.close()

    def upload_file(self, path, expected):
        return self.upload_file_as(path, path.name, expected)

    def upload_file_as(self, path, remote_name, expected):
        temporary = remote_name + ".upload-" + uuid.uuid4().hex
        try:
            with path.open("rb") as source:
                connection, response = self.request("PUT", temporary, source, {
                    "Content-Length": str(path.stat().st_size),
                    "Content-Type": "application/octet-stream",
                    "If-None-Match": "*",
                })
                try:
                    response.read(4096)
                finally:
                    connection.close()
            if self.remote_digest(temporary) != expected:
                raise ValueError("WebDAV 上传后回读 SHA256 不匹配，本地密文已保留")
            destination = urllib.parse.urlunsplit((self.parsed.scheme, self.parsed.netloc, self.path + urllib.parse.quote(remote_name, safe="/"), "", ""))
            try:
                self.small_request("MOVE", temporary, headers={"Destination": destination, "Overwrite": "F"})
            except WebDAVStatusError as error:
                if error.status != 412 or self.remote_digest(remote_name) != expected:
                    raise
            if self.remote_digest(remote_name) != expected:
                raise ValueError("WebDAV 发布后的文件核验失败")
        finally:
            try:
                self.small_request("DELETE", temporary)
            except (OSError, ValueError, http.client.HTTPException):
                pass

    def upload(self, archive):
        archive = Path(archive)
        verify_local(archive)
        self.ensure_directory()
        self.cleanup_uploads()
        archive_name = archive_leaf(archive.name)
        members = members_for(archive_name)
        remote_prefix = group_name(archive_name) + "/"
        if archive.parent.name == group_name(archive_name):
            remote_prefix = archive.parent.name + "/"
        existing_names = self.list_members()
        legacy_exists = any(member in existing_names for member in members)
        grouped_exists = any(remote_prefix + member in existing_names for member in members)
        if legacy_exists:
            if grouped_exists:
                raise ValueError("远端同名备份存在两种布局，拒绝不明确的补传")
            remote_prefix = ""
        else:
            try:
                self.small_request("MKCOL", remote_prefix.rstrip("/"))
            except WebDAVStatusError as create_error:
                if create_error.status not in (405, 409, 501):
                    raise
        pairs = [(members[0], members[1])]
        manifest = archive.parent / members[2]
        manifest_checksum = archive.parent / members[3]
        if os.path.lexists(manifest) or os.path.lexists(manifest_checksum):
            if not regular_file(manifest) or not regular_file(manifest_checksum) or manifest_checksum.stat().st_size > 4096:
                raise ValueError("部署清单及校验文件不完整")
            expected = checksum_value(manifest_checksum.read_bytes(), manifest.name)
            if file_digest(manifest) != expected:
                raise ValueError("部署清单 SHA256 不匹配")
            pairs.insert(0, (members[2], members[3]))
        pending = []
        for encrypted, checksum in pairs:
            signature_name = checksum + ".sig"
            files = (encrypted, checksum, signature_name) if os.path.lexists(archive.parent / signature_name) else (encrypted, checksum)
            for name in files:
                path = archive.parent / name
                if not regular_file(path):
                    raise ValueError("备份组包含非普通文件")
                expected = file_digest(path)
                remote_name = remote_prefix + name
                try:
                    existing = self.remote_digest(remote_name)
                except WebDAVStatusError as error:
                    if error.status != 404:
                        raise
                else:
                    if existing != expected:
                        raise ValueError("远端存在同名不同内容文件，上传已停止")
                    continue
                pending.append((path, remote_name, expected))
        for path, remote_name, expected in pending:
            self.upload_file_as(path, remote_name, expected)

    def delete_remote(self, name):
        names = self.list_members()
        remote_name = resolve_remote_archive(names, name)
        members = remote_members_for(remote_name)
        if any(marker in names for marker in remote_keep_names(remote_name)):
            raise ValueError("该 WebDAV 备份组受 .keep 保护")
        for member in members:
            try:
                connection, response = self.request("DELETE", member)
                connection.close()
                if response.status not in (200, 204):
                    raise WebDAVStatusError("DELETE", response.status)
            except WebDAVStatusError as error:
                if error.status != 404:
                    raise
        group = remote_group_path(remote_name)
        if group:
            self.remove_empty_group(group)

    def remove_empty_group(self, group):
        body = b'<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/></d:prop></d:propfind>'
        content = self.small_request("PROPFIND", group + "/", body=body,
                                     headers={"Depth": "1", "Content-Type": "application/xml"}, limit=8 * 1024 * 1024)
        root = parse_webdav_xml(content)
        if root.tag != "{DAV:}multistatus":
            raise ValueError("WebDAV 未返回有效目录列表，保留目录")
        expected = urllib.parse.unquote(self.path) + group
        confirmed_collection = False
        for response in root.findall("{DAV:}response"):
            href = urllib.parse.urlsplit(response.findtext("{DAV:}href", ""))
            path = urllib.parse.unquote(href.path).rstrip("/")
            if (href.netloc and (href.netloc != self.parsed.netloc or href.scheme != self.parsed.scheme)) or href.query or href.fragment or path != expected:
                return
            for propstat in response.findall("{DAV:}propstat"):
                if " 200 " in propstat.findtext("{DAV:}status", "") and propstat.find("{DAV:}prop/{DAV:}resourcetype/{DAV:}collection") is not None:
                    confirmed_collection = True
        if not confirmed_collection:
            return
        self.small_request("DELETE", group + "/")

    def set_keep(self, name, protected):
        names = self.list_members()
        remote_name = resolve_remote_archive(names, name)
        if protected:
            group = remote_group_path(remote_name)
            marker = group + "/.keep" if group else archive_leaf(name) + ".keep"
            if marker not in names:
                self.upload_bytes(marker, b"Protected by Vaultwarden Backup Manager\n")
        else:
            for marker in remote_keep_names(remote_name):
                try:
                    self.small_request("DELETE", marker)
                except WebDAVStatusError as error:
                    if error.status != 404:
                        raise

    def upload_bytes(self, remote_name, content):
        temporary = remote_name + ".upload-" + uuid.uuid4().hex
        try:
            connection, response = self.request("PUT", temporary, content, {
                "Content-Length": str(len(content)),
                "Content-Type": "text/plain",
                "If-None-Match": "*",
            })
            response.read(4096)
            connection.close()
            expected = hashlib.sha256(content).hexdigest()
            if self.remote_digest(temporary) != expected:
                raise ValueError("WebDAV 临时保护标记回读失败")
            destination = urllib.parse.urlunsplit((self.parsed.scheme, self.parsed.netloc, self.path + urllib.parse.quote(remote_name, safe="/"), "", ""))
            try:
                self.small_request("MOVE", temporary, headers={"Destination": destination, "Overwrite": "F"})
            except WebDAVStatusError as error:
                if error.status != 412 or self.remote_digest(remote_name) != expected:
                    raise
            if self.remote_digest(remote_name) != expected:
                raise ValueError("WebDAV 保护标记发布后回读失败")
        finally:
            try:
                self.small_request("DELETE", temporary)
            except (OSError, ValueError, http.client.HTTPException):
                pass

    def get_signature(self, name):
        try:
            return self.small_request("GET", name + ".sha256.sig")
        except WebDAVStatusError as error:
            if error.status != 404:
                raise
            return None

    def download(self, name, directory, min_free_mb=0):
        archive_name = archive_leaf(name)
        remote_name_set = self.list_members()
        remote_archive = resolve_remote_archive(remote_name_set, archive_name)
        directory = Path(directory)
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        if any(directory.iterdir()):
            raise ValueError("WebDAV 下载目录必须为空")
        remote_members = remote_members_for(remote_archive)
        checksum_name = remote_members[1]
        checksum = self.small_request("GET", checksum_name)
        expected = checksum_value(checksum, archive_name)
        target = directory / archive_name
        connection, response = self.request("GET", remote_archive)
        try:
            reserve_bytes = int(min_free_mb) * 1024 * 1024
            if reserve_bytes < 0:
                raise ValueError("恢复空间阈值无效")
            length = response.getheader("Content-Length")
            if length is not None and (not length.isdigit() or int(length) + reserve_bytes > shutil.disk_usage(directory).free):
                raise ValueError("WebDAV 下载目录空间不足或文件大小无效")
            expected_length = int(length) if length is not None else None
            with target.open("xb") as output:
                os.chmod(target, 0o600)
                digest = hashlib.sha256()
                downloaded = 0
                while chunk := response.read(CHUNK_SIZE):
                    downloaded += len(chunk)
                    remaining_bytes = expected_length - downloaded if expected_length is not None else 0
                    if remaining_bytes + reserve_bytes > shutil.disk_usage(directory).free:
                        raise ValueError("WebDAV 下载期间剩余空间不足")
                    output.write(chunk)
                    digest.update(chunk)
                output.flush()
                os.fsync(output.fileno())
            if expected_length is not None and downloaded != expected_length:
                raise ValueError("WebDAV 下载长度与 Content-Length 不符")
            if digest.hexdigest() != expected:
                raise ValueError("WebDAV 下载 SHA256 不匹配")
            checksum_path = directory / (archive_name + ".sha256")
            with checksum_path.open("xb") as output:
                os.chmod(checksum_path, 0o600)
                output.write(checksum)
            signature = self.get_signature(remote_members[0])
            if signature is not None:
                (directory / (archive_name + ".sha256.sig")).write_bytes(signature)
            verify_local(target)
        except BaseException:
            target.unlink(missing_ok=True)
            (directory / (archive_name + ".sha256")).unlink(missing_ok=True)
            (directory / (archive_name + ".sha256.sig")).unlink(missing_ok=True)
            raise
        finally:
            connection.close()
        return target

    def download_manifest(self, archive_name, directory):
        archive_name = archive_leaf(archive_name)
        remote_name_set = self.list_members()
        remote_prefix = resolve_remote_group(remote_name_set, archive_name)
        directory = Path(directory)
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        manifest = archive_name.removesuffix(".tar.gz.age") + ".manifest.json.age"
        checksum = manifest + ".sha256"
        remote_members = [remote_prefix + member for member in members_for(archive_name)]
        remote_checksum = remote_members[3]
        content = self.small_request("GET", remote_checksum)
        expected = checksum_value(content, manifest)
        target = directory / manifest
        checksum_path = directory / checksum
        payload = self.small_request("GET", remote_members[2], limit=MANIFEST_LIMIT)
        if hashlib.sha256(payload).hexdigest() != expected:
            raise ValueError("部署清单 SHA256 不匹配")
        created = []
        signature = self.get_signature(remote_members[2])
        files = [(target, payload), (checksum_path, content)]
        if signature is not None:
            files.append((directory / (manifest + ".sha256.sig"), signature))
        try:
            for path, data in files:
                with path.open("xb") as output:
                    created.append(path)
                    os.chmod(path, 0o600)
                    output.write(data)
        except BaseException:
            for path in created:
                path.unlink(missing_ok=True)
            raise
        return target


def load_webdav_config(path):
    path = Path(path)
    if not regular_file(path):
        raise ValueError("WebDAV 配置不存在或包含链接，请先配置 WebDAV")
    if os.name == "posix":
        if path.stat().st_uid != 0 or stat.S_IMODE(path.stat().st_mode) != 0o600:
            raise ValueError("WebDAV 配置必须由 root 所有且权限为 600")
        if path.parent.stat().st_uid != 0 or path.parent.stat().st_mode & 0o022:
            raise ValueError("WebDAV 配置目录权限无效")
    return json.loads(path.read_text(encoding="utf-8"))


def configure_webdav(path):
    values = sys.stdin.buffer.read(65537)
    if len(values) > 65536:
        raise ValueError("配置输入过长")
    fields = values.decode("utf-8").split("\x00")
    if len(fields) != 4 or fields[-1] != "":
        raise ValueError("配置输入格式无效")
    config = dict(zip(("url", "username", "secret"), fields[:3]))
    client = WebDAV(config)
    client.ensure_directory()
    client.list_archives()
    path = Path(path)
    if path.is_symlink():
        raise ValueError("WebDAV 配置不能是符号链接")
    if os.name == "posix" and (os.geteuid() != 0 or path.parent.stat().st_uid != 0 or path.parent.stat().st_mode & 0o022):
        raise ValueError("WebDAV 配置须由 root 写入安全目录")
    descriptor, temporary = tempfile.mkstemp(prefix=path.name + ".", dir=path.parent)
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as output:
            os.chmod(temporary, 0o600)
            json.dump(config, output, ensure_ascii=False)
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary, path)
        if os.name == "posix":
            descriptor = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
            try:
                os.fsync(descriptor)
            finally:
                os.close(descriptor)
    finally:
        Path(temporary).unlink(missing_ok=True)


def commit_wizard_config(staged_config, config_path, staged_webdav, webdav_path):
    def identity(path):
        try:
            details = path.lstat()
        except FileNotFoundError:
            return None
        if not stat.S_ISREG(details.st_mode) or details.st_nlink != 1:
            raise ValueError("向导配置路径必须是普通文件，不能是链接")
        return details.st_dev, details.st_ino, details.st_mtime_ns, details.st_size

    def sync_directory(directory):
        descriptor = os.open(directory, os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
        try:
            os.fsync(descriptor)
        finally:
            os.close(descriptor)

    entries = []
    pairs = ((Path(staged_config), Path(config_path)), (Path(staged_webdav), Path(webdav_path)))
    if pairs[0][1].resolve() == pairs[1][1].resolve():
        raise ValueError("备份配置与 WebDAV 凭据必须使用不同文件")
    for source, target in pairs:
        for directory in (source.parent, target.parent):
            details = directory.stat()
            if directory.is_symlink() or (os.name == "posix" and (
                details.st_uid != os.geteuid() or stat.S_IMODE(details.st_mode) & 0o022
            )):
                raise ValueError("向导配置必须位于当前用户拥有的安全目录")
        if os.name == "posix" and stat.S_IMODE(source.parent.stat().st_mode) != 0o700:
            raise ValueError("向导暂存目录权限必须为 700")
        if source.parent.parent.resolve() != target.parent.resolve() or source.parent == target.parent:
            raise ValueError("向导暂存目录必须位于目标配置目录内")
        source_identity = identity(source)
        if source_identity is None:
            raise ValueError("向导暂存配置不存在")
        if os.name == "posix" and (source.stat().st_uid != os.geteuid() or stat.S_IMODE(source.stat().st_mode) != 0o600):
            raise ValueError("向导暂存配置权限必须为 600")
        original_identity = identity(target)
        backup = source.parent / "previous-config"
        if original_identity is not None:
            details = target.stat()
            if os.name == "posix" and (details.st_uid != os.geteuid() or stat.S_IMODE(details.st_mode) != 0o600):
                raise ValueError("已有向导配置权限必须为 600")
            with target.open("rb") as original, backup.open("xb") as saved:
                os.chmod(backup, 0o600)
                shutil.copyfileobj(original, saved)
                saved.flush()
                os.fsync(saved.fileno())
            if identity(target) != original_identity:
                raise ValueError("配置在提交前被其他程序更改，已停止")
        entries.append((source, target, backup, source_identity, original_identity))
    attempted = []
    try:
        for source, target, backup, source_identity, original_identity in entries:
            if identity(target) != original_identity or identity(source) != source_identity:
                raise ValueError("配置在提交前被其他程序更改，已停止")
            attempted.append((target, backup, source_identity, original_identity))
            os.replace(source, target)
            sync_directory(target.parent)
    except BaseException as error:
        recovery_failed = False
        for target, backup, source_identity, original_identity in reversed(attempted):
            try:
                current_identity = identity(target)
                if current_identity == original_identity:
                    continue
                if current_identity != source_identity:
                    raise ValueError("配置在回滚前被其他程序更改")
                if original_identity is None:
                    target.unlink()
                else:
                    os.replace(backup, target)
                sync_directory(target.parent)
            except (OSError, ValueError):
                recovery_failed = True
        if recovery_failed:
            raise WizardConfigRecoveryRequired("配置提交未完成，且检测到恢复冲突；已保留暂存目录供人工检查") from error
        raise ValueError("配置提交失败，原备份配置和 WebDAV 凭据已保留") from error


def main():
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    parser = argparse.ArgumentParser()
    parser.add_argument("--config", default=os.environ.get("VW_WEBDAV_CONFIG_FILE", DEFAULT_CONFIG))
    parser.add_argument("--signing-dir", default=SIGNING_DIRECTORY, type=Path)
    commands = parser.add_subparsers(dest="command", required=True)
    listing = commands.add_parser("local-list")
    listing.add_argument("directory")
    listing.add_argument("--archives", action="store_true")
    listing.add_argument("--manifests", action="store_true")
    local_path = commands.add_parser("local-path")
    local_path.add_argument("directory")
    local_path.add_argument("name")
    deletion = commands.add_parser("local-delete")
    deletion.add_argument("directory")
    deletion.add_argument("name")
    deletion.add_argument("--data-dir", required=True)
    deletion.add_argument("--repo-dir", required=True)
    local_keep = commands.add_parser("local-keep")
    local_keep.add_argument("directory")
    local_keep.add_argument("name")
    local_keep.add_argument("action", choices=("protect", "unprotect"))
    prune = commands.add_parser("prune-local")
    prune.add_argument("directory")
    prune.add_argument("retention_days", type=int)
    replica = prune.add_mutually_exclusive_group()
    replica.add_argument("--replica", type=Path)
    replica.add_argument("--replica-git", nargs=2, metavar=("REPOSITORY", "VERIFIED_COMMIT"))
    replica.add_argument("--webdav", action="store_true")
    prune.add_argument("--pending", type=Path)
    remote_prune = commands.add_parser("prune-webdav")
    remote_prune.add_argument("directory", type=Path)
    remote_prune.add_argument("days", type=int)
    remote_prune.add_argument("minimum", type=int)
    remote_prune.add_argument("--pending", type=Path)
    remote_prune.add_argument("--local-days", type=int)
    github_prune = commands.add_parser("prune-github")
    github_prune.add_argument("directory", type=Path)
    github_prune.add_argument("days", type=int)
    github_prune.add_argument("local_directory", type=Path)
    github_prune.add_argument("--pending", type=Path)
    commands.add_parser("init-signing")
    commands.add_parser("check-signing").add_argument("--deploy-key")
    commands.add_parser("sign").add_argument("path", type=Path)
    commands.add_parser("verify-signature").add_argument("path", type=Path)
    commands.add_parser("verify-signature-candidate").add_argument("path", type=Path)
    trust_candidate = commands.add_parser("trust-signature-candidate")
    trust_candidate.add_argument("path", type=Path)
    verify = commands.add_parser("verify")
    verify.add_argument("archive")
    member_verify = commands.add_parser("verify-member")
    member_verify.add_argument("member")
    commands.add_parser("configure")
    wizard_commit = commands.add_parser("commit-wizard-config")
    wizard_commit.add_argument("staged_config", type=Path)
    wizard_commit.add_argument("config_path", type=Path)
    wizard_commit.add_argument("staged_webdav", type=Path)
    commands.add_parser("location")
    commands.add_parser("list").add_argument("--manifests", action="store_true")
    upload = commands.add_parser("upload")
    upload.add_argument("archive")
    remote_delete = commands.add_parser("remote-delete")
    remote_delete.add_argument("name")
    remote_keep = commands.add_parser("remote-keep")
    remote_keep.add_argument("name")
    remote_keep.add_argument("action", choices=("protect", "unprotect"))
    download = commands.add_parser("download")
    download.add_argument("name")
    download.add_argument("directory")
    download.add_argument("--min-free-mb", type=int, default=0)
    manifest_download = commands.add_parser("download-manifest")
    manifest_download.add_argument("archive")
    manifest_download.add_argument("directory")
    args = parser.parse_args()
    if args.command == "local-list":
        for row in local_sets(args.directory):
            if args.manifests:
                manifest = local_member_path(args.directory, row["name"], members_for(row["name"])[2])
                if regular_file(manifest) and regular_file(Path(str(manifest) + ".sha256")):
                    print(manifest.name)
                continue
            if args.archives:
                if row["ready"]:
                    print(row["name"])
            else:
                protection = "已保护" if row["protected"] else "可删除"
                if not all(regular_file(path) for path in local_group_paths(args.directory, row["name"])):
                    protection = "文件类型异常"
                state = "可校验" if row["ready"] else "配套缺失"
                print(f'{row["name"]}\t{row["bytes"]}\t{row["files"]}\t{row["kind"]}\t{protection}\t{state}')
    elif args.command == "local-path":
        canonical = archive_name_for_local_path(Path(args.name))
        if args.name not in members_for(canonical):
            raise ValueError("备份成员名称无效")
        print(local_member_path(args.directory, canonical, args.name))
    elif args.command == "local-delete":
        print(f"已删除 {delete_local(args.directory, args.name, args.data_dir, args.repo_dir)} 个本地文件")
    elif args.command == "local-keep":
        set_local_keep(args.directory, args.name, args.action == "protect")
        print("本地备份组已永久保留" if args.action == "protect" else "本地备份组已取消永久保留")
    elif args.command == "prune-local":
        replica_check = None
        if args.replica:
            def replica_check(path):
                replica_path = local_member_path(args.replica, archive_name_for_local_path(path), path.name)
                return regular_file(replica_path) and file_digest(path) == file_digest(replica_path)
        elif args.replica_git:
            repo, commit = args.replica_git
            if not re.fullmatch(r"[a-f0-9]{40,64}", commit):
                raise ValueError("Git 副本必须指定已核验的提交")
            replica_check = lambda path: git_replica(repo, commit, path)
        elif args.webdav:
            remote = WebDAV(load_webdav_config(args.config))
            remote_names = remote.list_members()
            replica_check = lambda path: remote.matching_replica(path, remote_names)
        removed = prune_local(args.directory, args.retention_days, replica=replica_check, pending=args.pending)
        print(f"已按保留期限清理 {len(removed)} 组本地常规备份")
    elif args.command == "prune-github":
        for name in prune_github(args.directory, args.days, args.local_directory, args.signing_dir, args.pending):
            sys.stdout.write(name + "\0")
    elif args.command == "init-signing":
        initialize_signing(args.signing_dir)
    elif args.command == "check-signing":
        check_signing_key(args.signing_dir, args.deploy_key)
    elif args.command == "sign":
        sign_backup(args.path, args.signing_dir)
    elif args.command == "verify-signature":
        verify_signature(args.path, args.signing_dir)
    elif args.command == "verify-signature-candidate":
        print(verify_signature_candidate(args.path, read_signer_entry()))
    elif args.command == "trust-signature-candidate":
        print(trust_signature_candidate(args.path, args.signing_dir, read_signer_entry()))
    elif args.command == "verify":
        verify_local(Path(args.archive))
    elif args.command == "verify-member":
        verify_member(Path(args.member))
    elif args.command == "commit-wizard-config":
        commit_wizard_config(args.staged_config, args.config_path, args.staged_webdav, args.config)
        print("备份配置与 WebDAV 凭据已一起保存")
    elif args.command == "configure":
        configure_webdav(args.config)
        print("WebDAV 目录读取测试通过，配置已保存")
    else:
        client = WebDAV(load_webdav_config(args.config))
        if args.command == "location":
            print(client.backup_url())
        elif args.command == "list":
            for name in client.list_archives(manifests=args.manifests):
                print(name)
        elif args.command == "upload":
            client.upload(Path(args.archive))
            print("WebDAV 上传与远端回读 SHA256 核验通过")
        elif args.command == "remote-delete":
            client.delete_remote(args.name)
            print("WebDAV 备份组已删除")
        elif args.command == "remote-keep":
            client.set_keep(args.name, args.action == "protect")
            print("WebDAV 备份组已永久保留" if args.action == "protect" else "WebDAV 备份组已取消永久保留")
        elif args.command == "prune-webdav":
            client.prune(args.directory, args.days, args.minimum, args.pending, local_days=args.local_days, signing_directory=args.signing_dir)
        elif args.command == "download":
            print(client.download(args.name, args.directory, args.min_free_mb))
        elif args.command == "download-manifest":
            print(client.download_manifest(args.archive, args.directory))


if __name__ == "__main__":
    try:
        main()
    except MissingSignature as error:
        print(f"[警告] {error}", file=sys.stderr)
        sys.exit(3)
    except SignerTrustRequired as error:
        print(f"[警告] {error}", file=sys.stderr)
        sys.exit(4)
    except WizardConfigRecoveryRequired as error:
        print(f"[错误] {error}", file=sys.stderr)
        sys.exit(5)
    except (OSError, ValueError, KeyError, TypeError, ET.ParseError, http.client.HTTPException, subprocess.SubprocessError) as error:
        if isinstance(error, ValueError):
            detail = str(error)
        else:
            detail = type(error).__name__
        print(f"[错误] {detail}", file=sys.stderr)
        sys.exit(1)
