from pathlib import Path
import hashlib
import re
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
