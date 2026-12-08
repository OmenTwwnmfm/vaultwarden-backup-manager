#!/usr/bin/env python3
import http.client
from importlib.machinery import SourceFileLoader
from importlib.util import module_from_spec, spec_from_file_location
import os
from pathlib import Path
import stat
import subprocess
import sys
import xml.etree.ElementTree as ET


STORAGE_MODULES = (
    "vw_storage_types", "vw_storage_layout", "vw_storage_integrity",
    "vw_storage_signing", "vw_storage_retention", "vw_storage_transport", "vw_storage_webdav",
    "vw_storage_config", "vw_storage_cli",
)


class SourceOnlyLoader(SourceFileLoader):
    def get_code(self, fullname):
        return self.source_to_code(self.get_data(self.path), self.path)


def load_main():
    directory = Path(__file__).resolve().parent
    for path in (directory, *(directory / (name + ".py") for name in STORAGE_MODULES)):
        metadata = path.lstat()
        if path.is_symlink() or (path != directory and (not stat.S_ISREG(metadata.st_mode) or metadata.st_nlink != 1)):
            raise ValueError("存储模块不能是链接或非普通文件")
        if os.name == "posix" and os.geteuid() == 0 and (metadata.st_uid != 0 or metadata.st_mode & 0o022):
            raise ValueError("存储模块及目录必须由 root 所有且不可被组或其他用户写入")
    sys.dont_write_bytecode = True
    for name in STORAGE_MODULES:
        path = str(directory / (name + ".py"))
        spec = spec_from_file_location(name, path, loader=SourceOnlyLoader(name, path))
        module = module_from_spec(spec)
        sys.modules[name] = module
        spec.loader.exec_module(module)
    return sys.modules["vw_storage_cli"].main


if __name__ == "__main__":
    try:
        main = load_main()
    except (OSError, ValueError) as error:
        print(f"[错误] 存储模块加载失败：{error}", file=sys.stderr)
        sys.exit(1)
    from vw_storage_types import MissingSignature, SignerTrustRequired, WizardConfigRecoveryRequired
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
        detail = str(error) if isinstance(error, ValueError) else type(error).__name__
        print(f"[错误] {detail}", file=sys.stderr)
        sys.exit(1)
