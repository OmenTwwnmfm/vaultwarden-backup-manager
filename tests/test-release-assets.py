#!/usr/bin/env python3
import gzip
import hashlib
import io
from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path
import shutil
import subprocess
import tempfile
import tarfile
import unittest
import zipfile


ROOT = Path(__file__).resolve().parents[1]
SPEC = spec_from_file_location("vbm_release", ROOT / "scripts/vw-release.py")
release = module_from_spec(SPEC)
SPEC.loader.exec_module(release)


class ReleaseAssetTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="vbm-release-test-")
        self.directory = Path(self.temporary.name)
        self.repo = self.directory / "repo"
        self.repo.mkdir()
        self.git("init", "-q")
        self.git("config", "core.autocrlf", "false")
        self.git("config", "core.filemode", "true")
        (self.repo / "scripts").mkdir()
        (self.repo / "scripts/vw-manager.sh").write_bytes(b'VERSION="1.8.0"\n')
        (self.repo / "run.sh").write_bytes(b"#!/usr/bin/env bash\necho fixture\n")
        (self.repo / "README.md").write_bytes(b"Release fixture\n")
        self.git("add", ".")
        self.git("update-index", "--chmod=+x", "run.sh")
        self.git("-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                 "-c", "commit.gpgsign=false", "commit", "-qm", "fixture")
        self.commit = self.git("rev-parse", "HEAD").decode().strip()
        self.tag = "v1.8.0"
        self.git("-c", "tag.gpgsign=false", "tag", self.tag)
        self.assets = self.directory / "assets"

    def tearDown(self):
        self.temporary.cleanup()

    def git(self, *arguments):
        return subprocess.check_output(["git", "-C", str(self.repo), *arguments], stderr=subprocess.PIPE)

    def build(self):
        release.build(self.repo, self.tag, self.commit, self.assets)

    def verify(self, directory=None):
        release.verify(self.repo, self.tag, self.commit, directory or self.assets)

    def test_downloaded_assets_match_exact_tag_tree_and_modes(self):
        self.build()
        downloaded = self.directory / "downloaded"
        shutil.copytree(self.assets, downloaded)
        (self.repo / "README.md").write_bytes(b"uncommitted working tree changes\n")
        self.verify(downloaded)
        self.assertEqual(len(list(downloaded.iterdir())), 3)
        with self.assertRaises(FileExistsError):
            self.build()

    def test_missing_corrupt_or_extra_assets_are_rejected(self):
        self.build()
        archive = self.assets / release.asset_names(self.tag)[0]
        original = archive.read_bytes()
        archive.write_bytes(original + b"corrupted")
        with self.assertRaisesRegex(ValueError, "checksum"):
            self.verify()
        archive.write_bytes(original)
        extra = self.assets / "unexpected"
        extra.touch()
        with self.assertRaisesRegex(ValueError, "exactly"):
            self.verify()
        extra.unlink()
        archive.unlink()
        with self.assertRaisesRegex(ValueError, "exactly"):
            self.verify()

    def test_archive_contents_and_modes_ignore_local_git_configuration(self):
        self.git("config", "core.autocrlf", "true")
        self.git("config", "core.eol", "crlf")
        self.git("config", "tar.umask", "0000")
        self.build()
        self.verify()
        names = release.asset_names(self.tag)
        prefix = "vaultwarden-backup-manager-" + self.tag + "/"
        with gzip.open(self.assets / names[0], "rb") as archive:
            tar_bytes = archive.read()
        reference = self.git("-c", "core.autocrlf=false", "-c", "core.eol=lf", "-c", "tar.umask=0022", "archive",
                             "--format=tar", "--prefix=" + prefix, self.commit)
        self.assertEqual(tar_bytes, reference)
        with tarfile.open(fileobj=io.BytesIO(tar_bytes)) as archive:
            self.assertEqual(archive.extractfile(prefix + "README.md").read(), b"Release fixture\n")
            for member in archive.getmembers():
                self.assertEqual(member.mode & 0o022, 0, member.name)
            self.assertEqual(archive.getmember(prefix + "run.sh").mode & 0o777, 0o755)
        with zipfile.ZipFile(self.assets / names[1]) as archive:
            self.assertEqual(archive.read(prefix + "README.md"), b"Release fixture\n")
            for member in archive.infolist():
                self.assertEqual((member.external_attr >> 16) & 0o022, 0, member.filename)
        self.git("config", "core.autocrlf", "false")
        self.git("config", "core.eol", "lf")
        self.git("config", "tar.umask", "0027")
        self.verify()

    def test_forged_zip_and_recomputed_checksum_still_fail_tree_check(self):
        self.build()
        names = release.asset_names(self.tag)
        with zipfile.ZipFile(self.assets / names[1], "w") as archive:
            archive.writestr("unrelated-file", b"forged payload")
        checksums = "".join(hashlib.sha256((self.assets / name).read_bytes()).hexdigest() + "  " + name + "\n" for name in names)
        (self.assets / "SHA256SUMS").write_bytes(checksums.encode("ascii"))
        with self.assertRaisesRegex(ValueError, "zip archive"):
            self.verify()

    def test_zip_compression_can_differ_without_changing_tree_or_modes(self):
        self.build()
        name = release.asset_names(self.tag)[1]
        path = self.assets / name
        with zipfile.ZipFile(path) as archive:
            entries = [(info, archive.read(info), info.external_attr) for info in archive.infolist()]
            comment = archive.comment
        with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_STORED) as archive:
            archive.comment = comment
            for info, content, attributes in entries:
                archive.writestr(info, content, compress_type=zipfile.ZIP_STORED)
                info.external_attr = attributes
        names = release.asset_names(self.tag)
        checksums = "".join(release.sha256(self.assets / item) + "  " + item + "\n" for item in names)
        (self.assets / "SHA256SUMS").write_bytes(checksums.encode("ascii"))
        self.verify()
        with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_STORED) as archive:
            archive.comment = comment
            for info, content, attributes in entries:
                archive.writestr(info, content, compress_type=zipfile.ZIP_STORED)
                info.external_attr = attributes
                if info.filename.endswith("run.sh"):
                    info.external_attr ^= 0o111 << 16
        checksums = "".join(release.sha256(self.assets / item) + "  " + item + "\n" for item in names)
        (self.assets / "SHA256SUMS").write_bytes(checksums.encode("ascii"))
        with self.assertRaisesRegex(ValueError, "zip archive"):
            self.verify()

    def test_moved_tag_version_mismatch_and_invalid_names_are_rejected(self):
        self.build()
        self.git("-c", "tag.gpgsign=false", "tag", "v1.9.0")
        with self.assertRaisesRegex(ValueError, "VERSION"):
            release.build(self.repo, "v1.9.0", self.commit, self.directory / "wrong-version")
        with self.assertRaises(ValueError):
            release.release_commit(self.repo, "../main", self.commit)
        (self.repo / "README.md").write_bytes(b"new commit\n")
        self.git("add", ".")
        self.git("-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                 "-c", "commit.gpgsign=false", "commit", "-qm", "new commit")
        self.git("-c", "tag.gpgsign=false", "tag", "-f", self.tag)
        with self.assertRaisesRegex(ValueError, "no longer"):
            self.verify()


if __name__ == "__main__":
    unittest.main()
