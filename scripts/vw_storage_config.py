from pathlib import Path
import json
import os
import shutil
import stat
import sys
import tempfile
from vw_storage_layout import regular_file
from vw_storage_types import WizardConfigRecoveryRequired
from vw_storage_webdav import WebDAV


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
    with WebDAV(config) as client:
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
