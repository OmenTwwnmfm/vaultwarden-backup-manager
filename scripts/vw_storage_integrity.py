from contextlib import contextmanager
from pathlib import Path
import hashlib
import json
import os
import re
import stat
import tempfile
from vw_storage_layout import regular_file, require_archive
from vw_storage_types import CHUNK_SIZE, MANIFEST_LIMIT, MEMBER_PATTERN


def checksum_value(content, name):
    try:
        text = content.decode("ascii")
    except UnicodeDecodeError as error:
        raise ValueError("SHA256 文件编码无效") from error
    match = re.fullmatch(r"([a-fA-F0-9]{64}) [ *]([^\r\n]+)(?:\r?\n)?", text)
    if not match or match[2] != name:
        raise ValueError("SHA256 必须且只能校验所选文件的原始文件名")
    return match[1].lower()


def stream_digest(source):
    digest = hashlib.sha256()
    while chunk := source.read(CHUNK_SIZE):
        digest.update(chunk)
    return digest.hexdigest()


def protected_metadata(metadata, *, directory=False, private=False):
    expected_type = stat.S_ISDIR if directory else stat.S_ISREG
    return (
        expected_type(metadata.st_mode) and metadata.st_uid == 0
        and not metadata.st_mode & 0o022
        and (directory or metadata.st_nlink == 1)
        and (not private or stat.S_IMODE(metadata.st_mode) == (0o700 if directory else 0o600))
    )


def file_identity(metadata):
    return [
        metadata.st_dev, metadata.st_ino, metadata.st_size,
        metadata.st_mtime_ns, metadata.st_ctime_ns, metadata.st_uid,
        metadata.st_gid, metadata.st_mode, metadata.st_nlink,
    ]


@contextmanager
def digest_cache(path):
    """Only the worker's private, root-owned run directory may hold digests."""
    directory = None
    lock = None
    configured = os.environ.get("VBM_DIGEST_CACHE_DIR")
    if configured and os.name == "posix" and os.geteuid() == 0:
        import fcntl
        candidate = Path(configured)
        try:
            if (
                protected_metadata(candidate.lstat(), directory=True, private=True)
                and protected_metadata(candidate.parent.lstat(), directory=True)
                and protected_metadata(path.parent.lstat(), directory=True)
            ):
                lock = os.open(candidate / ".lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
                if protected_metadata(os.fstat(lock), private=True):
                    fcntl.flock(lock, fcntl.LOCK_EX)
                    directory = candidate
        except OSError:
            pass
    try:
        yield directory
    finally:
        if lock is not None:
            os.close(lock)


def cached_digest(record, identity):
    try:
        descriptor = os.open(record, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(descriptor, "rb") as source:
            metadata = os.fstat(source.fileno())
            if not protected_metadata(metadata, private=True) or metadata.st_size > 4096:
                return None
            value = json.loads(source.read(4097))
        if (
            isinstance(value, dict) and value.get("identity") == identity
            and isinstance(value.get("digest"), str)
            and re.fullmatch(r"[a-f0-9]{64}", value["digest"])
        ):
            return value["digest"]
    except (OSError, ValueError, UnicodeError):
        pass
    return None


def remember_digest(record, identity, digest):
    temporary = None
    try:
        descriptor, temporary = tempfile.mkstemp(prefix=".digest-", dir=record.parent)
        with os.fdopen(descriptor, "w", encoding="ascii") as destination:
            json.dump({"identity": identity, "digest": digest}, destination)
            destination.flush()
            os.fsync(destination.fileno())
        os.replace(temporary, record)
    except OSError:
        pass
    finally:
        if temporary is not None:
            try:
                Path(temporary).unlink(missing_ok=True)
            except OSError:
                pass


def file_digest(path):
    path = Path(path)
    with path.open("rb") as source, digest_cache(path) as directory:
        before = os.fstat(source.fileno())
        if directory is None or not protected_metadata(before):
            return stream_digest(source)
        identity = file_identity(before)
        record = directory / (hashlib.sha256(os.fsencode(path.absolute())).hexdigest() + ".json")
        digest = cached_digest(record, identity)
        cache_hit = digest is not None
        if digest is None:
            digest = stream_digest(source)
        if identity != file_identity(os.fstat(source.fileno())) or identity != file_identity(path.lstat()):
            raise ValueError("备份在 SHA256 校验期间发生变化")
        if not cache_hit:
            remember_digest(record, identity, digest)
        return digest


def write_snapshot(path, source):
    """Hash the encrypted stream while writing, then publish its checksum."""
    path = Path(path)
    require_archive(path.name)
    checksum = Path(str(path) + ".sha256")
    created = []
    try:
        descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(descriptor, "wb") as destination:
            created.append(path)
            digest = hashlib.sha256()
            while chunk := source.read(CHUNK_SIZE):
                destination.write(chunk)
                digest.update(chunk)
            destination.flush()
            os.fsync(destination.fileno())
        descriptor = os.open(checksum, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(descriptor, "w", encoding="ascii") as destination:
            created.append(checksum)
            destination.write(digest.hexdigest() + "  " + path.name + "\n")
            destination.flush()
            os.fsync(destination.fileno())
    except BaseException:
        for created_path in reversed(created):
            created_path.unlink(missing_ok=True)
        raise


def verify_snapshot(path):
    path = Path(path)
    verify_local(path)
    print(path.name + ": OK")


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
