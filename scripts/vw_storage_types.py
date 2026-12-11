import re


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
        self.method = method
        self.status = status
        super().__init__(f"WebDAV {method} 返回 HTTP {status}")


class MissingSignature(ValueError):
    pass


class SignerTrustRequired(ValueError):
    pass


class WizardConfigRecoveryRequired(ValueError):
    pass
