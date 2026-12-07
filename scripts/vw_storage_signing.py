from contextlib import contextmanager
from pathlib import Path
import os
import stat
import subprocess
import sys
import tempfile
from vw_storage_integrity import checksum_value, file_digest
from vw_storage_layout import regular_file
from vw_storage_types import MissingSignature, SignerTrustRequired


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
