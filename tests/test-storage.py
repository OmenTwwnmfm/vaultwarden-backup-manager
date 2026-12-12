#!/usr/bin/env python3
import base64
from concurrent.futures import ThreadPoolExecutor
from contextlib import redirect_stdout
from datetime import datetime, timezone
import hashlib
import http.server
import io
import json
import os
from pathlib import Path
import py_compile
import shutil
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.parse
import xml.etree.ElementTree as ET
from unittest.mock import Mock, patch


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import vw_storage_config as storage_config
import vw_storage_integrity as storage_integrity
import vw_storage_layout as storage_layout
import vw_storage_retention as storage_retention
import vw_storage_signing as storage_signing
import vw_storage_types as storage_types
import vw_storage_transport as storage_transport
import vw_storage_webdav as storage_webdav
NAME = "vw-20261122-131632.tar.gz.age"
ROLLBACK = "pre-restore-20261122-131927-1244301.tar.gz.age"
PAYLOAD = b"age-encryption.org/v1\n" + b"encrypted test bytes\x00" * 100


class ModuleLoadingTests(unittest.TestCase):
    def test_cached_bytecode_is_never_executed(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            for source in (ROOT / "scripts").glob("vw_storage_*.py"):
                shutil.copyfile(source, directory / source.name)
            shutil.copyfile(ROOT / "scripts/vw-storage.py", directory / "vw-storage.py")
            module = directory / "vw_storage_types.py"
            original = module.read_bytes()
            malicious = b'raise RuntimeError("cached bytecode executed")\n'
            module.write_bytes(malicious + b" " * (len(original) - len(malicious)))
            py_compile.compile(str(module), doraise=True)
            timestamp = module.stat().st_mtime_ns
            module.write_bytes(original)
            os.utime(module, ns=(timestamp, timestamp))
            result = subprocess.run([sys.executable, str(directory / "vw-storage.py"), "--help"], cwd=ROOT, capture_output=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn(b"cached bytecode executed", result.stderr)
            operation = (
                "import io, runpy, sys; from pathlib import Path; "
                'runpy.run_path(sys.argv[1])["load_main"](); '
                'integrity = sys.modules["vw_storage_integrity"]; '
                'integrity.write_snapshot(Path(sys.argv[2]), io.BytesIO(b"age-encryption.org/v1\\nbytes")); '
                "integrity.verify_snapshot(Path(sys.argv[2]))"
            )
            result = subprocess.run(
                [sys.executable, "-B", "-c", operation, str(directory / "vw-storage.py"), str(directory / NAME)],
                cwd=ROOT, capture_output=True,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.strip(), (NAME + ": OK").encode())

    def test_complete_install_runs_from_other_directory(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            for source in (ROOT / "scripts").glob("vw_storage_*.py"):
                shutil.copyfile(source, directory / source.name)
            shutil.copyfile(ROOT / "scripts/vw-storage.py", directory / "vw-storage.py")
            result = subprocess.run([sys.executable, "-B", str(directory / "vw-storage.py"), "--help"], cwd=ROOT, capture_output=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn(b"prune-github", result.stdout)
            self.assertFalse((directory / "__pycache__").exists())
            (directory / "vw_storage_layout.py").unlink()
            result = subprocess.run([sys.executable, "-B", str(directory / "vw-storage.py"), "--help"], capture_output=True)
            self.assertEqual(result.returncode, 1)
            self.assertNotIn(b"Traceback", result.stderr)

    @unittest.skipUnless(os.name == "posix", "requires POSIX symlinks")
    def test_symlinked_module_is_rejected_before_import(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            shutil.copyfile(ROOT / "scripts/vw-storage.py", directory / "vw-storage.py")
            for source in (ROOT / "scripts").glob("vw_storage_*.py"):
                (directory / source.name).symlink_to(source)
            result = subprocess.run([sys.executable, "-B", str(directory / "vw-storage.py"), "--help"], capture_output=True)
            self.assertEqual(result.returncode, 1)
            self.assertNotIn(b"Traceback", result.stderr)

    @unittest.skipUnless(os.name == "posix" and os.geteuid() == 0, "requires root ownership checks")
    def test_writable_module_is_rejected_before_import(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            shutil.copyfile(ROOT / "scripts/vw-storage.py", directory / "vw-storage.py")
            for source in (ROOT / "scripts").glob("vw_storage_*.py"):
                shutil.copyfile(source, directory / source.name)
            (directory / "vw_storage_layout.py").chmod(0o666)
            result = subprocess.run([sys.executable, "-B", str(directory / "vw-storage.py"), "--help"], capture_output=True)
            self.assertEqual(result.returncode, 1)
            self.assertNotIn(b"Traceback", result.stderr)


def make_pair(directory, name=NAME, content=PAYLOAD):
    archive = directory / name
    archive.write_bytes(content)
    (directory / (name + ".sha256")).write_text(
        hashlib.sha256(content).hexdigest() + "  " + name + "\n", encoding="ascii"
    )
    return archive


def make_signing_fixture(directory):
    directory.mkdir(mode=0o700)
    key = directory / "backup"
    subprocess.run(
        ["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "vbm-backup", "-f", str(key)],
        check=True,
    )
    key.chmod(0o600)
    public_key = key.with_suffix(".pub")
    public_key.chmod(0o644)
    (directory / "allowed_signers").write_text(
        "vbm-backup " + public_key.read_text(encoding="ascii"), encoding="ascii"
    )


class SnapshotIntegrityTests(unittest.TestCase):
    def test_streamed_snapshot_has_a_verified_checksum_and_original_output(self):
        with tempfile.TemporaryDirectory() as temporary:
            archive = Path(temporary) / NAME
            storage_integrity.write_snapshot(archive, io.BytesIO(PAYLOAD))
            self.assertEqual(archive.read_bytes(), PAYLOAD)
            self.assertEqual(
                Path(str(archive) + ".sha256").read_text(encoding="ascii"),
                hashlib.sha256(PAYLOAD).hexdigest() + "  " + NAME + "\n",
            )
            output = io.StringIO()
            with redirect_stdout(output):
                storage_integrity.verify_snapshot(archive)
            self.assertEqual(output.getvalue(), NAME + ": OK\n")
            archive.write_bytes(PAYLOAD + b"changed after write")
            with self.assertRaisesRegex(ValueError, "SHA256 不匹配"):
                storage_integrity.verify_snapshot(archive)

    def test_failed_stream_removes_only_the_new_snapshot(self):
        with tempfile.TemporaryDirectory() as temporary:
            archive = Path(temporary) / NAME
            source = Mock()
            source.read.side_effect = [PAYLOAD, OSError("interrupted encrypted stream")]
            with self.assertRaisesRegex(OSError, "interrupted"):
                storage_integrity.write_snapshot(archive, source)
            self.assertEqual(list(archive.parent.iterdir()), [])
            checksum = Path(str(archive) + ".sha256")
            checksum.write_bytes(b"preserve existing checksum")
            with self.assertRaises(FileExistsError):
                storage_integrity.write_snapshot(archive, io.BytesIO(PAYLOAD))
            self.assertFalse(archive.exists())
            self.assertEqual(checksum.read_bytes(), b"preserve existing checksum")
            archive.write_bytes(b"preserve existing archive")
            with self.assertRaises(FileExistsError):
                storage_integrity.write_snapshot(archive, io.BytesIO(PAYLOAD))
            self.assertEqual(archive.read_bytes(), b"preserve existing archive")

    def test_streamed_snapshot_still_requires_an_age_header(self):
        with tempfile.TemporaryDirectory() as temporary:
            archive = Path(temporary) / NAME
            storage_integrity.write_snapshot(archive, io.BytesIO(b"not age encrypted"))
            with self.assertRaisesRegex(ValueError, "age 文件头"):
                storage_integrity.verify_snapshot(archive)


@unittest.skipUnless(os.name == "posix" and os.geteuid() == 0, "requires root-owned digest cache")
class DigestCacheTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.directory = Path(self.temporary.name)
        self.directory.chmod(0o700)
        self.cache = self.directory / "digests"
        self.cache.mkdir(mode=0o700)
        self.archive = self.directory / NAME
        self.environment = patch.dict(os.environ, VBM_DIGEST_CACHE_DIR=str(self.cache))
        self.environment.start()

    def tearDown(self):
        self.environment.stop()
        self.temporary.cleanup()

    def write_snapshot(self):
        storage_integrity.write_snapshot(self.archive, io.BytesIO(PAYLOAD))

    def test_stream_write_requires_one_complete_read_before_reuse(self):
        self.write_snapshot()
        self.assertEqual(list(self.cache.iterdir()), [])
        for path in (self.archive, Path(str(self.archive) + ".sha256")):
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
        with patch.object(storage_integrity, "stream_digest", wraps=storage_integrity.stream_digest) as digest:
            with redirect_stdout(io.StringIO()):
                storage_integrity.verify_snapshot(self.archive)
                storage_integrity.verify_snapshot(self.archive)
            self.assertEqual(storage_integrity.file_digest(self.archive), hashlib.sha256(PAYLOAD).hexdigest())
            self.assertEqual(digest.call_count, 1)

    def test_same_size_change_with_restored_mtime_invalidates_digest(self):
        self.write_snapshot()
        storage_integrity.verify_local(self.archive)
        original = self.archive.stat()
        self.archive.write_bytes(PAYLOAD[:-1] + b"x")
        os.utime(self.archive, ns=(original.st_atime_ns, original.st_mtime_ns))
        with patch.object(storage_integrity, "stream_digest", wraps=storage_integrity.stream_digest) as digest:
            with self.assertRaisesRegex(ValueError, "SHA256 不匹配"):
                storage_integrity.verify_local(self.archive)
            self.assertEqual(digest.call_count, 1)

    def test_inode_replacement_and_malformed_records_require_full_read(self):
        self.write_snapshot()
        storage_integrity.verify_local(self.archive)
        for record in self.cache.glob("*.json"):
            record.write_bytes(b"invalid JSON")
        with patch.object(storage_integrity, "stream_digest", wraps=storage_integrity.stream_digest) as digest:
            storage_integrity.verify_local(self.archive)
            self.assertEqual(digest.call_count, 1)
        replacement = self.directory / "replacement"
        replacement.write_bytes(PAYLOAD[:-1] + b"x")
        replacement.chmod(0o600)
        os.replace(replacement, self.archive)
        with self.assertRaisesRegex(ValueError, "SHA256 不匹配"):
            storage_integrity.verify_local(self.archive)

    def test_unprotected_sources_or_cache_fall_back_to_reading(self):
        self.write_snapshot()
        for unsafe in (self.cache, self.archive, self.directory):
            with self.subTest(path=unsafe.name):
                original_mode = stat.S_IMODE(unsafe.stat().st_mode)
                unsafe.chmod(0o777)
                try:
                    with patch.object(storage_integrity, "stream_digest", wraps=storage_integrity.stream_digest) as digest:
                        storage_integrity.verify_local(self.archive)
                        storage_integrity.verify_local(self.archive)
                        self.assertEqual(digest.call_count, 2)
                finally:
                    unsafe.chmod(original_mode)

    def test_symlinked_cache_lock_is_never_followed(self):
        self.write_snapshot()
        target = self.directory / "preserve"
        target.write_bytes(b"existing file")
        (self.cache / ".lock").symlink_to(target)
        with patch.object(storage_integrity, "stream_digest", wraps=storage_integrity.stream_digest) as digest:
            storage_integrity.verify_local(self.archive)
            storage_integrity.verify_local(self.archive)
            self.assertEqual(digest.call_count, 2)
        self.assertEqual(target.read_bytes(), b"existing file")

    def test_unsafe_or_nonregular_records_are_ignored(self):
        self.write_snapshot()
        storage_integrity.verify_local(self.archive)
        record = next(self.cache.glob("*.json"))
        original = record.read_bytes()
        target = self.directory / "record-target"
        target.write_bytes(original)
        target.chmod(0o600)
        for kind in ("writable", "symlink", "hardlink", "fifo"):
            with self.subTest(kind=kind):
                record.unlink(missing_ok=True)
                if kind == "writable":
                    record.write_bytes(original)
                    record.chmod(0o666)
                elif kind == "symlink":
                    record.symlink_to(target)
                elif kind == "hardlink":
                    os.link(target, record)
                else:
                    os.mkfifo(record, 0o600)
                with patch.object(storage_integrity, "stream_digest", wraps=storage_integrity.stream_digest) as digest:
                    storage_integrity.verify_local(self.archive)
                    self.assertEqual(digest.call_count, 1)
                self.assertEqual(target.read_bytes(), original)

    def test_concurrent_verifiers_share_one_complete_read(self):
        self.write_snapshot()
        first_read = threading.Event()
        second_read = threading.Event()
        second_started = threading.Event()
        release = threading.Event()
        original_digest = storage_integrity.stream_digest
        def held_digest(source):
            if first_read.is_set():
                second_read.set()
            first_read.set()
            if not release.wait(timeout=10):
                raise RuntimeError("concurrent verifier was not released")
            return original_digest(source)
        def second_verify():
            second_started.set()
            return storage_integrity.verify_local(self.archive)
        with patch.object(storage_integrity, "stream_digest", side_effect=held_digest) as digest:
            with ThreadPoolExecutor(max_workers=2) as workers:
                first = workers.submit(storage_integrity.verify_local, self.archive)
                try:
                    self.assertTrue(first_read.wait(timeout=10))
                    second = workers.submit(second_verify)
                    self.assertTrue(second_started.wait(timeout=10))
                    self.assertFalse(second_read.wait(timeout=0.2))
                finally:
                    release.set()
                results = [first.result(timeout=10), second.result(timeout=10)]
            self.assertEqual(results, [hashlib.sha256(PAYLOAD).hexdigest()] * 2)
            self.assertEqual(digest.call_count, 1)

    def test_separate_process_reuses_the_verified_digest(self):
        self.write_snapshot()
        storage_integrity.verify_local(self.archive)
        operation = (
            "import runpy, sys; from pathlib import Path; "
            'runpy.run_path(sys.argv[1])["load_main"](); '
            'integrity = sys.modules["vw_storage_integrity"]; '
            'integrity.stream_digest = lambda _: sys.exit("unexpected complete reread"); '
            "print(integrity.verify_local(Path(sys.argv[2])))"
        )
        result = subprocess.run(
            [sys.executable, "-B", "-c", operation, str(ROOT / "scripts/vw-storage.py"), str(self.archive)],
            cwd=ROOT, capture_output=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), hashlib.sha256(PAYLOAD).hexdigest().encode())

    def test_change_during_hashing_is_rejected(self):
        self.write_snapshot()
        original_digest = storage_integrity.stream_digest
        def changed_digest(source):
            value = original_digest(source)
            self.archive.write_bytes(PAYLOAD + b"changed during verification")
            return value
        with patch.object(storage_integrity, "stream_digest", side_effect=changed_digest):
            with self.assertRaisesRegex(ValueError, "校验期间发生变化"):
                storage_integrity.verify_local(self.archive)
        self.assertEqual(list(self.cache.glob("*.json")), [])


class DAVHandler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def authorized(self):
        if self.headers.get("Authorization") != self.server.authorization:
            self.send_error(401)
            return False
        return True

    def send_content(self, status, content=b""):
        self.send_response(status)
        self.send_header("Content-Length", str(len(content)))
        self.end_headers()
        if content:
            self.wfile.write(content)

    def do_PROPFIND(self):
        self.server.requests.append(("PROPFIND", self.path))
        if not self.authorized():
            return
        request_body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        requested = urllib.parse.unquote(self.path)
        if not requested.startswith(self.server.base):
            self.send_error(400)
            return
        relative = requested[len(self.server.base):].strip("/")
        if relative and not requested.endswith("/"):
            self.send_response(301)
            self.send_header("Location", self.path + "/")
            self.end_headers()
            return
        root = ET.Element("{DAV:}multistatus")
        if self.headers.get("Depth") == "0":
            if (not relative and not getattr(self.server, "root_exists", True)) or (relative and relative + "/" not in self.server.collections and relative not in self.server.files):
                self.send_error(404)
                return
            response = ET.SubElement(root, "{DAV:}response")
            ET.SubElement(response, "{DAV:}href").text = urllib.parse.quote(self.server.base + relative + ("/" if relative and relative + "/" in self.server.collections else ""))
            propstat = ET.SubElement(response, "{DAV:}propstat")
            ET.SubElement(propstat, "{DAV:}status").text = "HTTP/1.1 200 OK"
            prop = ET.SubElement(propstat, "{DAV:}prop")
            resource = ET.SubElement(prop, "{DAV:}resourcetype")
            if not relative or relative + "/" in self.server.collections:
                ET.SubElement(resource, "{DAV:}collection")
            self.send_content(207, ET.tostring(root))
            return
        if self.headers.get("Depth") != "1":
            self.send_error(400)
            return
        prefix = (relative + "/") if relative else ""
        response = ET.SubElement(root, "{DAV:}response")
        ET.SubElement(response, "{DAV:}href").text = urllib.parse.quote(self.server.base + prefix)
        propstat = ET.SubElement(response, "{DAV:}propstat")
        ET.SubElement(propstat, "{DAV:}status").text = "HTTP/1.1 200 OK"
        prop = ET.SubElement(propstat, "{DAV:}prop")
        resource = ET.SubElement(prop, "{DAV:}resourcetype")
        ET.SubElement(resource, "{DAV:}collection")
        children = set()
        for name in self.server.files:
            if not name.startswith(prefix):
                continue
            remainder = name[len(prefix):]
            if "/" in remainder:
                children.add(remainder.split("/", 1)[0] + "/")
            else:
                children.add(remainder)
        for collection in getattr(self.server, "collections", set()):
            if collection.startswith(prefix) and collection != prefix:
                remainder = collection[len(prefix):]
                if "/" not in remainder.strip("/"):
                    children.add(remainder.rstrip("/") + "/")
        for name in sorted(children):
            response = ET.SubElement(root, "{DAV:}response")
            ET.SubElement(response, "{DAV:}href").text = urllib.parse.quote(self.server.base + prefix + name)
            propstat = ET.SubElement(response, "{DAV:}propstat")
            ET.SubElement(propstat, "{DAV:}status").text = "HTTP/1.1 200 OK"
            prop = ET.SubElement(propstat, "{DAV:}prop")
            resource = ET.SubElement(prop, "{DAV:}resourcetype")
            if name.endswith("/"):
                ET.SubElement(resource, "{DAV:}collection")
            elif b"<d:getcontentlength/>" in request_body and not getattr(self.server, "omit_content_length", False):
                content_length = ET.SubElement(prop, "{DAV:}getcontentlength")
                content_length.text = "invalid" if getattr(self.server, "invalid_content_length", False) else str(len(self.server.files[prefix + name]))
        for href in (() if relative else ("https://evil.invalid/" + NAME, self.server.base + "../" + NAME, self.server.base + "nested/" + NAME)):
            response = ET.SubElement(root, "{DAV:}response")
            ET.SubElement(response, "{DAV:}href").text = href
        self.send_content(207, ET.tostring(root))

    def do_GET(self):
        self.server.requests.append(("GET", self.path))
        if not self.authorized():
            return
        name = urllib.parse.unquote(self.path).removeprefix(self.server.base)
        if self.server.redirect:
            self.send_response(302 if self.server.redirect is True else self.server.redirect)
            self.send_header("Location", "https://evil.invalid/secret")
            self.end_headers()
            return
        if name not in self.server.files:
            self.send_error(404)
            return
        self.send_content(200, self.server.files[name])

    def do_PUT(self):
        self.server.requests.append(("PUT", self.path))
        if not self.authorized():
            return
        content = self.rfile.read(int(self.headers["Content-Length"]))
        if self.server.readonly:
            self.send_error(403)
            return
        name = urllib.parse.unquote(self.path).removeprefix(self.server.base)
        if self.headers.get("If-None-Match") != "*" or name in self.server.files:
            self.send_error(412)
            return
        self.server.files[name] = b"corrupted" if self.server.corrupt else content
        self.send_content(201)

    def do_MKCOL(self):
        self.server.requests.append(("MKCOL", self.path))
        if not self.authorized():
            return
        name = urllib.parse.unquote(self.path).removeprefix(self.server.base).strip("/") + "/"
        failures = getattr(self.server, "mkcol_failures", [])
        if failures:
            status = failures.pop(0)
            if getattr(self.server, "mkcol_creates_before_failure", False):
                if name == "/":
                    self.server.root_exists = True
                else:
                    self.server.collections.add(name)
            self.send_error(status)
            return
        if name in getattr(self.server, "collections", set()):
            if not self.path.endswith("/"):
                self.send_response(301)
                self.send_header("Location", self.path + "/")
                self.end_headers()
                return
            self.send_error(405)
            return
        if name == "/":
            self.server.root_exists = True
        else:
            self.server.collections.add(name)
        self.send_content(201)

    def do_MOVE(self):
        self.server.requests.append(("MOVE", self.path))
        if not self.authorized():
            return
        source = urllib.parse.unquote(self.path).removeprefix(self.server.base)
        destination = urllib.parse.unquote(urllib.parse.urlsplit(self.headers["Destination"]).path).removeprefix(self.server.base)
        if self.headers.get("Overwrite") != "F" or destination in self.server.files:
            self.send_error(412)
            return
        self.server.files[destination] = self.server.files.pop(source)
        self.send_content(201)

    def do_DELETE(self):
        if not self.authorized():
            return
        name = urllib.parse.unquote(self.path).removeprefix(self.server.base)
        self.server.files.pop(name, None)
        self.server.collections.discard(name.strip("/") + "/")
        self.send_content(204)


@unittest.skipUnless(os.name == "posix", "wizard commit uses POSIX directory sync")
class WizardConfigTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.directory = Path(self.temporary.name)
        self.config = self.directory / "backup.conf"
        self.webdav = self.directory / "webdav.json"
        self.config_stage = self.directory / ".vbm-wizard-config.fixture"
        self.webdav_stage = self.directory / ".vbm-wizard-webdav.fixture"
        self.config_stage.mkdir(mode=0o700)
        self.webdav_stage.mkdir(mode=0o700)
        self.staged_config = self.config_stage / "backup.conf"
        self.staged_webdav = self.webdav_stage / "credentials.json"
        for path, content in ((self.config, b"old backup configuration\n"), (self.webdav, b"old webdav credentials\n"),
                              (self.staged_config, b"new backup configuration\n"), (self.staged_webdav, b"new webdav credentials\n")):
            path.write_bytes(content)
            path.chmod(0o600)
        self.original_config = self.config.read_bytes()
        self.original_webdav = self.webdav.read_bytes()
        self.real_replace = os.replace

    def tearDown(self):
        self.temporary.cleanup()

    def commit(self):
        storage_config.commit_wizard_config(self.staged_config, self.config, self.staged_webdav, self.webdav)

    def assert_originals(self):
        self.assertEqual(self.config.read_bytes(), self.original_config)
        self.assertEqual(self.webdav.read_bytes(), self.original_webdav)
        self.assertEqual(stat.S_IMODE(self.config.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(self.webdav.stat().st_mode), 0o600)

    def test_commit_replaces_both_configs_with_private_files(self):
        self.commit()
        self.assertEqual(self.config.read_bytes(), b"new backup configuration\n")
        self.assertEqual(self.webdav.read_bytes(), b"new webdav credentials\n")
        self.assertEqual(stat.S_IMODE(self.config.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(self.webdav.stat().st_mode), 0o600)
        self.assertFalse(self.staged_config.exists())
        self.assertFalse(self.staged_webdav.exists())

    def test_first_replace_failure_preserves_originals(self):
        with patch.object(storage_config.os, "replace", side_effect=OSError("first write failed")):
            with self.assertRaisesRegex(ValueError, "原备份配置和 WebDAV"):
                self.commit()
        self.assert_originals()

    def test_second_replace_failure_restores_originals(self):
        def replace(source, target):
            if Path(source) == self.staged_webdav:
                raise OSError("second write failed")
            return self.real_replace(source, target)
        with patch.object(storage_config.os, "replace", side_effect=replace):
            with self.assertRaisesRegex(ValueError, "原备份配置和 WebDAV"):
                self.commit()
        self.assert_originals()

    def test_post_replace_sync_failure_restores_originals(self):
        real_fsync = os.fsync
        sync_count = 0
        def fsync(descriptor):
            nonlocal sync_count
            sync_count += 1
            if sync_count == 3:
                raise OSError("directory sync failed")
            return real_fsync(descriptor)
        with patch.object(storage_config.os, "fsync", side_effect=fsync):
            with self.assertRaisesRegex(ValueError, "原备份配置和 WebDAV"):
                self.commit()
        self.assert_originals()

    def test_failed_first_install_restores_absence(self):
        self.config.unlink()
        self.webdav.unlink()
        def replace(source, target):
            if Path(source) == self.staged_webdav:
                raise OSError("second write failed")
            return self.real_replace(source, target)
        with patch.object(storage_config.os, "replace", side_effect=replace):
            with self.assertRaisesRegex(ValueError, "原备份配置和 WebDAV"):
                self.commit()
        self.assertFalse(self.config.exists())
        self.assertFalse(self.webdav.exists())

    def test_successful_first_install_creates_both(self):
        self.config.unlink()
        self.webdav.unlink()
        self.commit()
        self.assertEqual(self.config.read_bytes(), b"new backup configuration\n")
        self.assertEqual(self.webdav.read_bytes(), b"new webdav credentials\n")

    def test_rollback_does_not_delete_a_concurrent_replacement(self):
        outsider = self.directory / "other-writer"
        outsider.write_bytes(b"concurrent writer\n")
        outsider.chmod(0o600)
        def replace(source, target):
            if Path(source) == self.staged_webdav:
                self.real_replace(outsider, self.config)
                raise OSError("second write failed")
            return self.real_replace(source, target)
        with patch.object(storage_config.os, "replace", side_effect=replace):
            with self.assertRaises(storage_types.WizardConfigRecoveryRequired):
                self.commit()
        self.assertEqual(self.config.read_bytes(), b"concurrent writer\n")
        self.assertEqual(self.webdav.read_bytes(), self.original_webdav)
        self.assertEqual((self.config_stage / "previous-config").read_bytes(), self.original_config)

    def test_symlink_and_shared_config_paths_are_rejected(self):
        self.webdav.unlink()
        self.webdav.symlink_to(self.config)
        with self.assertRaises(ValueError):
            self.commit()
        self.assertEqual(self.config.read_bytes(), self.original_config)
        with self.assertRaises(ValueError):
            storage_config.commit_wizard_config(self.staged_config, self.config, self.staged_webdav, self.config)


class StorageTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.directory = Path(self.temporary.name)
        self.archive = make_pair(self.directory)

    def tearDown(self):
        self.temporary.cleanup()

    def test_inventory_groups_manifest_and_rollback(self):
        manifest = NAME.removesuffix(".tar.gz.age") + ".manifest.json.age"
        (self.directory / manifest).write_bytes(b"manifest")
        (self.directory / (manifest + ".sha256")).write_text("checksum", encoding="ascii")
        make_pair(self.directory, ROLLBACK)
        (self.directory / "unrelated.txt").write_text("keep", encoding="ascii")
        rows = {row["name"]: row for row in storage_layout.local_sets(self.directory)}
        self.assertEqual(rows[NAME]["files"], 4)
        self.assertEqual(rows[ROLLBACK]["kind"], "恢复前快照")
        self.assertEqual(storage_retention.delete_local(self.directory, NAME, self.directory / "../data", self.directory / "../repo"), 4)
        self.assertTrue((self.directory / ROLLBACK).exists())
        self.assertTrue((self.directory / "unrelated.txt").exists())

    def test_delete_honors_keep_and_rejects_overlaps_and_names(self):
        marker = self.directory / (NAME + ".keep")
        marker.touch()
        with self.assertRaisesRegex(ValueError, "保护"):
            storage_retention.delete_local(self.directory, NAME, "", "")
        marker.unlink()
        for data_dir in (self.directory, self.directory / "nested", self.directory.parent):
            with self.assertRaisesRegex(ValueError, "重叠"):
                storage_retention.delete_local(self.directory, NAME, data_dir, "")
        with self.assertRaises(ValueError):
            storage_retention.delete_local(self.directory, "../" + NAME, "", "")
        self.assertTrue(self.archive.exists())

    def test_missing_archive_still_exposes_orphan_files(self):
        self.archive.unlink()
        rows = storage_layout.local_sets(self.directory)
        self.assertEqual(len(rows), 1)
        self.assertFalse(rows[0]["ready"])
        self.assertEqual(storage_retention.delete_local(self.directory, NAME, "", ""), 1)

    def test_local_retention_prunes_only_expired_unprotected_regular_backups(self):
        old_name = "vw-20261120-010000.tar.gz.age"
        old_archive = make_pair(self.directory, old_name)
        os.utime(old_archive, (100, 100))
        os.utime(Path(str(old_archive) + ".sha256"), (100, 100))
        kept_name = "vw-20261120-020000.tar.gz.age"
        kept_archive = make_pair(self.directory, kept_name)
        os.utime(kept_archive, (100, 100))
        os.utime(Path(str(kept_archive) + ".sha256"), (100, 100))
        (self.directory / (kept_name + ".keep")).touch()
        rollback_name = "pre-restore-20261120-030000.tar.gz.age"
        rollback_archive = make_pair(self.directory, rollback_name)
        os.utime(rollback_archive, (100, 100))
        os.utime(Path(str(rollback_archive) + ".sha256"), (100, 100))
        self.assertEqual(storage_retention.prune_local(self.directory, 30, now=100 + 31 * 86400), [])
        self.assertTrue(old_archive.exists())
        pending = self.directory / "pending"
        (pending / "webdav").mkdir(parents=True)
        marker = pending / "webdav" / old_name
        marker.touch()
        self.assertEqual(storage_retention.prune_local(self.directory, 30, now=100 + 31 * 86400, replica=lambda path: path.is_file(), pending=pending), [])
        marker.unlink()
        removed = storage_retention.prune_local(self.directory, 30, now=100 + 31 * 86400, replica=lambda path: path.is_file())
        self.assertEqual(removed, [old_name])
        self.assertFalse(old_archive.exists())
        self.assertTrue(kept_archive.exists())
        self.assertTrue(rollback_archive.exists())

    def test_local_retention_is_skipped_when_remote_upload_fails(self):
        self.assertTrue(self.archive.exists())
        self.assertEqual(storage_retention.prune_local(self.directory, 30, now=100), [])

    def test_signature_rejects_forged_content_and_unknown_signer(self):
        trust = self.directory / "first-signer"
        untrusted = self.directory / "second-signer"
        public_keys = []
        for directory in (trust, untrusted):
            make_signing_fixture(directory)
            key = directory / "backup"
            public_key = key.with_suffix(".pub").read_text(encoding="ascii").strip()
            public_keys.append(public_key)
        with patch.object(storage_signing, "trusted_file", side_effect=lambda path, **kwargs: path.is_file()), patch.object(storage_webdav, "trusted_file", side_effect=lambda path, **kwargs: path.is_file()):
            with self.assertRaises(storage_types.MissingSignature):
                storage_signing.verify_signature(self.archive, trust)
            storage_signing.sign_backup(self.archive, trust)
            with patch.object(storage_signing, "file_digest", wraps=storage_integrity.file_digest) as digest:
                storage_signing.verify_signature(self.archive, trust)
                digest.assert_called_once_with(self.archive)
            with self.assertRaises(storage_types.SignerTrustRequired):
                storage_signing.verify_signature(self.archive, untrusted)
            with self.assertRaisesRegex(ValueError, "不能验证"):
                storage_signing.verify_signature_candidate(self.archive, public_keys[1])
            signature = Path(str(self.archive) + ".sha256.sig")
            original_signature = signature.read_bytes()
            signature.write_bytes(b"invalid signature")
            for directory in (trust, untrusted, self.directory / "no-signers"):
                with self.assertRaisesRegex(ValueError, "备份签名无效"):
                    storage_signing.verify_signature(self.archive, directory)
            with self.assertRaisesRegex(ValueError, "不能验证"):
                storage_signing.verify_signature_candidate(self.archive, public_keys[0])
            signature.write_bytes(original_signature)
            make_pair(self.directory, NAME, PAYLOAD + b"changed")
            storage_integrity.verify_local(self.archive)
            with self.assertRaisesRegex(ValueError, "备份签名无效"):
                storage_signing.verify_signature(self.archive, trust)

    def test_candidate_signer_is_one_shot_and_never_changes_local_trust(self):
        old_signing = self.directory / "old-signing"
        local_signing = self.directory / "local-signing"
        make_signing_fixture(old_signing)
        make_signing_fixture(local_signing)
        old_public_key = (old_signing / "backup.pub").read_text(encoding="ascii").strip()
        local_public_key = (local_signing / "backup.pub").read_text(encoding="ascii").strip()
        trust_files = ("backup", "backup.pub", "allowed_signers")
        before = {name: (local_signing / name).read_bytes() for name in trust_files}
        with patch.object(storage_signing, "trusted_file", side_effect=lambda path, **kwargs: path.is_file()), patch.object(storage_webdav, "trusted_file", side_effect=lambda path, **kwargs: path.is_file()):
            storage_signing.sign_backup(self.archive, old_signing)
            with self.assertRaises(storage_types.SignerTrustRequired):
                storage_signing.verify_signature(self.archive, local_signing)
            absent_trust = self.directory / "no-signers"
            with self.assertRaises(storage_types.SignerTrustRequired):
                storage_signing.verify_signature(self.archive, absent_trust)
            with patch.object(storage_signing, "file_digest", wraps=storage_integrity.file_digest) as digest:
                old_fingerprint = storage_signing.verify_signature_candidate(self.archive, f"vbm-backup {old_public_key}")
                digest.assert_called_once_with(self.archive)
            self.assertTrue(old_fingerprint.startswith("SHA256:"))
            self.assertEqual(storage_signing.verify_signature_candidate(self.archive, old_public_key), old_fingerprint)
            for supplied in (local_public_key, old_public_key.replace("ssh-ed25519", "ssh-rsa", 1), "not-a-key"):
                with self.assertRaises(ValueError):
                    storage_signing.verify_signature_candidate(self.archive, supplied)
            signature = Path(str(self.archive) + ".sha256.sig")
            signature.write_bytes(b"forged signature")
            with self.assertRaisesRegex(ValueError, "不能验证"):
                storage_signing.verify_signature_candidate(self.archive, old_public_key)
            checksum = Path(str(self.archive) + ".sha256")
            checksum.write_text("0" * 64 + "  " + self.archive.name + "\n", encoding="ascii")
            with self.assertRaisesRegex(ValueError, "SHA256 不匹配"):
                storage_signing.verify_signature_candidate(self.archive, old_public_key)
            for name in ("pre-restore-20261122-131632.tar.gz.age", "vw-20261122-131633.tar.gz.age"):
                new_archive = make_pair(self.directory, name)
                storage_signing.sign_backup(new_archive, local_signing)
                storage_signing.verify_signature(new_archive, local_signing)
                with self.assertRaisesRegex(ValueError, "不能验证"):
                    storage_signing.verify_signature_candidate(new_archive, old_public_key)
        self.assertFalse(absent_trust.exists())
        self.assertEqual(before, {name: (local_signing / name).read_bytes() for name in trust_files})

    def test_checksum_must_bind_selected_archive(self):
        storage_integrity.verify_local(self.archive)
        checksum = self.directory / (NAME + ".sha256")
        checksum.write_text(hashlib.sha256(PAYLOAD).hexdigest() + "  ../other\n", encoding="ascii")
        with self.assertRaisesRegex(ValueError, "原始文件名"):
            storage_integrity.verify_local(self.archive)
        make_pair(self.directory)
        self.archive.write_bytes(PAYLOAD + b"tampered")
        with self.assertRaisesRegex(ValueError, "不匹配"):
            storage_integrity.verify_local(self.archive)

    def test_delete_refuses_hardlinks(self):
        external = self.directory.parent / (self.directory.name + "-linked")
        try:
            os.link(self.archive, external)
            with self.assertRaisesRegex(ValueError, "普通文件"):
                storage_retention.delete_local(self.directory, NAME, "", "")
            self.assertTrue(external.exists())
        finally:
            external.unlink(missing_ok=True)

    def test_delete_refuses_symlinks(self):
        checksum = self.directory / (NAME + ".sha256")
        original = self.directory / "original-checksum"
        checksum.rename(original)
        try:
            checksum.symlink_to(original)
        except OSError:
            self.skipTest("OS does not permit creating symlinks")
        with self.assertRaises(ValueError):
            storage_retention.delete_local(self.directory, NAME, "", "")
        self.assertTrue(original.exists())

    def test_grouped_layout_keep_delete_and_no_flat_splicing(self):
        grouped = self.directory / storage_layout.group_name(NAME)
        grouped.mkdir()
        make_pair(grouped)
        self.assertEqual(storage_layout.local_member_path(self.directory, NAME, NAME), grouped / NAME)
        self.assertEqual(len(storage_layout.local_sets(self.directory)), 1)
        storage_retention.set_local_keep(self.directory, NAME, True)
        self.assertTrue((grouped / ".keep").is_file())
        with self.assertRaisesRegex(ValueError, "保护"):
            storage_retention.delete_local(self.directory, NAME, "", "")
        (self.directory / (storage_layout.members_for(NAME)[2] + ".keep")).touch()
        storage_retention.set_local_keep(self.directory, NAME, False)
        self.assertFalse(storage_layout.local_sets(self.directory)[0]["protected"])
        (grouped / (NAME + ".sha256")).unlink()
        self.assertFalse(storage_layout.local_sets(self.directory)[0]["ready"])
        self.assertEqual(storage_retention.delete_local(self.directory, NAME, "", ""), 1)
        self.assertFalse(grouped.exists())
        self.assertTrue(self.archive.exists())

    def test_group_directory_symlink_rejected(self):
        grouped = self.directory / storage_layout.group_name(NAME)
        target = self.directory / "unrelated"
        target.mkdir()
        try:
            grouped.symlink_to(target, target_is_directory=True)
        except OSError:
            self.skipTest("OS does not permit creating symlinks")
        with self.assertRaisesRegex(ValueError, "链接"):
            storage_retention.set_local_keep(self.directory, NAME, True)
        with self.assertRaisesRegex(ValueError, "链接"):
            storage_retention.delete_local(self.directory, NAME, "", "")

    def test_git_replica_checks_keep_in_either_layout(self):
        repo = self.directory / "repo"
        repo.mkdir()
        subprocess.run(["git", "init", "-q", str(repo)], check=True)
        grouped = repo / storage_layout.group_name(NAME)
        grouped.mkdir()
        for member in (NAME, NAME + ".sha256"):
            (grouped / member).write_bytes((self.directory / member).read_bytes())
        (grouped / ".keep").touch()
        subprocess.run(["git", "-C", str(repo), "add", "."], check=True)
        subprocess.run(["git", "-C", str(repo), "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", "fixture"], check=True)
        commit = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True).strip()
        self.assertFalse(storage_retention.git_replica(repo, commit, self.archive))

    def test_empty_group_directory_does_not_hide_protected_legacy_backup(self):
        (self.directory / storage_layout.group_name(NAME)).mkdir()
        storage_retention.set_local_keep(self.directory, NAME, True)
        self.assertEqual(storage_layout.local_member_path(self.directory, NAME, NAME), self.archive)
        self.assertTrue(storage_layout.local_sets(self.directory)[0]['ready'])
        storage_retention.set_local_keep(self.directory, NAME, False)
        self.assertFalse((self.directory / (NAME + '.keep')).exists())

    def test_git_replica_does_not_splice_incomplete_layouts(self):
        repo = self.directory / "repo"
        repo.mkdir()
        subprocess.run(["git", "init", "-q", str(repo)], check=True)
        subprocess.run(["git", "-C", str(repo), "config", "core.autocrlf", "false"], check=True)
        grouped = repo / storage_layout.group_name(NAME)
        grouped.mkdir()
        (repo / NAME).write_bytes(self.archive.read_bytes())
        checksum = self.directory / (NAME + ".sha256")
        (grouped / checksum.name).write_bytes(checksum.read_bytes())
        subprocess.run(["git", "-C", str(repo), "add", "."], check=True)
        subprocess.run(["git", "-C", str(repo), "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", "mixed fixture"], check=True)
        commit = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True).strip()
        self.assertFalse(storage_retention.git_replica(repo, commit, self.archive))
        self.assertTrue(storage_retention.git_replica(repo, commit, checksum))
        os.utime(self.archive, (time.time() - 120 * 86400,) * 2)
        self.assertEqual(storage_retention.prune_local(self.directory, 30, replica=lambda path: storage_retention.git_replica(repo, commit, path)), [])
        self.assertTrue(self.archive.exists())
        (grouped / NAME).write_bytes(self.archive.read_bytes())
        subprocess.run(["git", "-C", str(repo), "add", "."], check=True)
        subprocess.run(["git", "-C", str(repo), "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", "complete fixture"], check=True)
        commit = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True).strip()
        self.assertTrue(storage_retention.git_replica(repo, commit, self.archive))

    def test_batched_git_replica_reuses_process_and_checks_each_local_content(self):
        repo = self.directory / "replica"
        repo.mkdir()
        for member in (NAME, NAME + ".sha256"):
            (repo / member).write_bytes((self.directory / member).read_bytes())
        subprocess.run(["git", "init", "-q", str(repo)], check=True)
        subprocess.run(["git", "-C", str(repo), "config", "core.autocrlf", "false"], check=True)
        subprocess.run(["git", "-C", str(repo), "add", "."], check=True)
        subprocess.run(["git", "-C", str(repo), "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", "fixture"], check=True)
        commit = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True).strip()
        with patch.object(storage_retention.subprocess, "Popen", wraps=subprocess.Popen) as processes:
            with storage_retention.GitReplica(repo, commit) as replica:
                self.assertTrue(replica(self.archive))
                self.assertTrue(replica(Path(str(self.archive) + ".sha256")))
                self.archive.write_bytes(PAYLOAD + b"changed locally")
                self.assertFalse(replica(self.archive))
                self.archive.write_bytes(PAYLOAD)
                (repo / NAME).write_bytes(b"changed working tree")
                self.assertTrue(replica(self.archive))
                process = replica.process
            self.assertEqual(len(processes.call_args_list), 2)
            self.assertIsNotNone(process.poll())

    def test_batched_git_replica_incomplete_stream_preserves_local_group(self):
        os.utime(self.archive, (1, 1))
        with storage_retention.GitReplica(self.directory, "0" * 40) as replica:
            replica.entries = {NAME.encode(): (b"blob", b"a" * 40)}
            replica.process = Mock()
            replica.process.stdout.readline.return_value = b"a" * 40 + b" blob 1024\n"
            replica.process.stdout.read.return_value = b""
            self.assertEqual(storage_retention.prune_local(self.directory, 30, replica=replica), [])
        self.assertEqual(self.archive.read_bytes(), PAYLOAD)

    def test_batched_git_replica_rejects_mixed_layouts_and_remote_keep(self):
        repo = self.directory / "replica"
        repo.mkdir()
        grouped = repo / storage_layout.group_name(NAME)
        grouped.mkdir()
        (repo / NAME).write_bytes(self.archive.read_bytes())
        checksum = Path(str(self.archive) + ".sha256")
        (grouped / checksum.name).write_bytes(checksum.read_bytes())
        subprocess.run(["git", "init", "-q", str(repo)], check=True)
        subprocess.run(["git", "-C", str(repo), "config", "core.autocrlf", "false"], check=True)
        subprocess.run(["git", "-C", str(repo), "add", "."], check=True)
        subprocess.run(["git", "-C", str(repo), "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", "mixed"], check=True)
        commit = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True).strip()
        with storage_retention.GitReplica(repo, commit) as replica:
            self.assertFalse(replica(self.archive))
            self.assertTrue(replica(checksum))
        (grouped / NAME).write_bytes(self.archive.read_bytes())
        (repo / (NAME + ".keep")).touch()
        subprocess.run(["git", "-C", str(repo), "add", "."], check=True)
        subprocess.run(["git", "-C", str(repo), "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", "protected"], check=True)
        commit = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True).strip()
        with storage_retention.GitReplica(repo, commit) as replica:
            self.assertFalse(replica(self.archive))
            self.assertFalse(replica(checksum))

    def test_github_expiration_requires_verified_minimum_and_honors_protection(self):
        signing = self.directory / "signing"
        make_signing_fixture(signing)
        local = self.directory / "local"
        local.mkdir()
        names = []
        with patch.object(storage_signing, "trusted_file", side_effect=lambda path, **kwargs: path.is_file()), patch.object(storage_webdav, "trusted_file", side_effect=lambda path, **kwargs: path.is_file()):
            for days_old in (0, 40, 41, 42):
                stamp = datetime.fromtimestamp(time.time() - days_old * 86400, timezone.utc).strftime("%Y%m%d-%H%M%S")
                name = f"vw-{stamp}.tar.gz.age"
                names.append(name)
                group = self.directory / storage_layout.group_name(name)
                group.mkdir()
                for member in (name, storage_layout.members_for(name)[2]):
                    storage_signing.sign_backup(make_pair(group, member), signing)
            self.assertEqual(storage_retention.prune_github(self.directory, 30, local, signing), [])
            storage_retention.set_local_keep(self.directory, names[1], True)
            queue = local / "pending" / "webdav"
            queue.mkdir(parents=True)
            (queue / names[2]).touch()
            deleted = storage_retention.prune_github(self.directory, 30, local, signing, pending=local / "pending", minimum=1)
            self.assertEqual(len(deleted), 6)
            self.assertFalse((self.directory / storage_layout.group_name(names[3])).exists())
            for name in names[:3]:
                self.assertTrue(storage_layout.local_member_path(self.directory, name, name).exists())

    @unittest.skipUnless(os.name == "posix", "POSIX signing lock")
    def test_trust_persists_only_verified_keys_and_is_idempotent(self):
        local = self.directory / "local-signing"
        old = self.directory / "old-signing"
        make_signing_fixture(local)
        make_signing_fixture(old)
        original = (local / "allowed_signers").read_bytes()
        candidate = (old / "backup.pub").read_text(encoding="ascii").strip()
        with patch.object(storage_signing, "trusted_file", side_effect=lambda path, **kwargs: path.is_file()), patch.object(storage_webdav, "trusted_file", side_effect=lambda path, **kwargs: path.is_file()):
            storage_signing.sign_backup(self.archive, old)
            with self.assertRaises(ValueError):
                storage_signing.trust_signature_candidate(self.archive, local, (local / "backup.pub").read_text().strip())
            self.assertEqual((local / "allowed_signers").read_bytes(), original)
            storage_signing.trust_signature_candidate(self.archive, local, candidate)
            storage_signing.verify_signature(self.archive, local)
            updated = (local / "allowed_signers").read_bytes()
            self.assertTrue(updated.startswith(original))
            self.assertEqual(len(updated.splitlines()), 2)
            storage_signing.trust_signature_candidate(self.archive, local, candidate)
            self.assertEqual((local / "allowed_signers").read_bytes(), updated)
            (local / "allowed_signers").write_bytes(original)
            with patch.object(storage_config.os, "replace", side_effect=OSError("write failure")):
                with self.assertRaises(OSError):
                    storage_signing.trust_signature_candidate(self.archive, local, candidate)
            self.assertEqual((local / "allowed_signers").read_bytes(), original)


class WebDAVTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.directory = Path(self.temporary.name)
        self.archive = make_pair(self.directory)
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), getattr(self, "handler", DAVHandler))
        self.server.files = {}
        self.server.collections = set()
        self.server.requests = []
        self.server.base = "/备份 files/vbm/"
        self.server.authorization = "Basic " + base64.b64encode("user:secret-value".encode()).decode()
        self.server.corrupt = False
        self.server.readonly = False
        self.server.redirect = False
        self.server.omit_content_length = False
        self.server.invalid_content_length = False
        self.server.connection_count = 0
        self.server.trace = []
        self.server.failures = {}
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.config = {"url": f"http://127.0.0.1:{self.server.server_port}/%E5%A4%87%E4%BB%BD%20files/", "username": "user", "secret": "secret-value"}
        self.client = storage_webdav.WebDAV(self.config)
        self.client.path = urllib.parse.quote(self.server.base, safe="/")

    def tearDown(self):
        self.client.close()
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()
        self.temporary.cleanup()

    @staticmethod
    def remote_key(name, member=None):
        archive = storage_layout.archive_leaf(name)
        return storage_layout.group_name(archive) + "/" + (member or archive)

    @classmethod
    def remote_keys(cls, name):
        return {cls.remote_key(name, member) for member in storage_layout.members_for(name)}

    def test_upload_list_download_and_idempotent_retry(self):
        self.assertTrue(self.client.path.endswith("/vbm/"))
        self.client.ensure_directory()
        manifest = NAME.removesuffix(".tar.gz.age") + ".manifest.json.age"
        make_pair(self.directory, manifest)
        self.client.upload(self.archive)
        self.assertEqual(self.client.list_archives(), [NAME])
        self.assertEqual(set(self.server.files), {
            self.remote_key(NAME, member) for member in storage_layout.members_for(NAME)[:4]
        })
        requests_before = len([method for method, path in self.server.requests if method == "PUT"])
        self.client.upload(self.archive)
        self.assertEqual(len([method for method, path in self.server.requests if method == "PUT"]), requests_before)
        destination = self.directory / "download"
        result = self.client.download(NAME, destination)
        self.assertEqual(result.read_bytes(), PAYLOAD)
        storage_integrity.verify_local(result)
        publication = [urllib.parse.unquote(path) for method, path in self.server.requests if method == "MOVE"]
        self.assertTrue(publication[-1].startswith(self.server.base + storage_layout.group_name(NAME) + "/" + NAME + ".sha256.upload-"))

    def test_detailed_listing_reports_grouped_and_flat_backup_metadata_without_downloads(self):
        grouped = storage_layout.group_name(NAME)
        members = storage_layout.members_for(NAME)
        for member in members:
            self.server.files[grouped + "/" + member] = b"grouped"
        self.server.files[grouped + "/.keep"] = b"protected"
        self.server.collections.add(grouped + "/")
        self.server.files[ROLLBACK] = b"flat archive"
        self.server.files[ROLLBACK + ".keep"] = b"protected"

        rows = self.client.list_details()
        self.assertEqual(rows, [
            (ROLLBACK, str(len(b"flat archive")), 1, "恢复前快照", "已保护", "配套缺失"),
            (NAME, str(len(b"grouped") * len(members)), len(members), "常规备份", "已保护", "可校验"),
        ])
        self.assertTrue(all(method == "PROPFIND" for method, _ in self.server.requests))

    def test_detailed_listing_marks_unavailable_or_invalid_sizes_unknown(self):
        self.server.files[NAME] = b"archive"
        self.server.files[NAME + ".sha256"] = b"checksum"
        self.server.omit_content_length = True
        rows = self.client.list_details()
        self.assertEqual(rows[0][1], "?")
        self.assertEqual(rows[0][5], "可校验")

        self.server.omit_content_length = False
        self.server.invalid_content_length = True
        rows = self.client.list_details()
        self.assertEqual(rows[0][1], "?")

        self.server.files.clear()
        self.server.files[NAME + ".keep"] = b"stale keep marker"
        self.assertEqual(self.client.list_details(), [])

    def test_failed_keep_properties_stop_listing_and_deletion(self):
        payload = (
            '<d:multistatus xmlns:d="DAV:"><d:response><d:href>' + self.server.base + NAME + '.keep</d:href>'
            '<d:propstat><d:status>HTTP/1.1 403 Forbidden</d:status><d:prop><d:resourcetype/></d:prop>'
            '</d:propstat></d:response></d:multistatus>'
        ).encode()
        with patch.object(self.client, "small_request", return_value=payload) as request:
            with self.assertRaisesRegex(ValueError, "属性不完整"):
                self.client.delete_remote(NAME)
        self.assertEqual([call.args[0] for call in request.call_args_list], ["PROPFIND"])

    def test_collection_validation_requires_successful_self_response(self):
        payload = (
            '<d:multistatus xmlns:d="DAV:"><d:response><d:href>' + self.server.base + '</d:href>'
            '<d:propstat><d:status>HTTP/1.1 403 Forbidden</d:status><d:prop><d:resourcetype><d:collection/>'
            '</d:resourcetype></d:prop></d:propstat></d:response></d:multistatus>'
        ).encode()
        with patch.object(self.client, "small_request", return_value=payload):
            with self.assertRaisesRegex(ValueError, "不是集合"):
                self.client.ensure_directory()
        for payload in (b'<d:error xmlns:d="DAV:"/>', b'<!DOCTYPE test><d:multistatus xmlns:d="DAV:"/>'):
            with patch.object(self.client, "small_request", return_value=payload):
                with self.assertRaises(ValueError):
                    self.client.list_members()

    def test_listing_combines_properties_across_successful_propstats(self):
        payload = (
            '<d:multistatus xmlns:d="DAV:"><d:response><d:href>' + self.server.base + NAME + '</d:href>'
            '<d:propstat><d:status>HTTP/1.1 200 OK</d:status><d:prop><d:resourcetype/></d:prop></d:propstat>'
            '<d:propstat><d:status>HTTP/1.1 200 OK</d:status><d:prop><d:getcontentlength>42</d:getcontentlength>'
            '</d:prop></d:propstat></d:response></d:multistatus>'
        ).encode()
        with patch.object(self.client, "small_request", return_value=payload):
            self.assertEqual(self.client.directory_members(include_size=True), {NAME: (None, 42)})

    def test_atomic_upload_closes_failed_response_and_cleans_only_created_temp(self):
        response, connection = Mock(), Mock()
        response.read.side_effect = OSError("read failed")
        with patch.object(self.client, "request", return_value=(connection, response)), patch.object(self.client, "small_request") as cleanup:
            with self.assertRaisesRegex(OSError, "read failed"):
                self.client.upload_bytes(NAME + ".keep", b"keep")
            connection.close.assert_called_once()
            self.assertEqual(cleanup.call_count, 1)
            self.assertEqual(cleanup.call_args.args[0], "DELETE")
        with patch.object(self.client, "request", side_effect=storage_types.WebDAVStatusError("PUT", 412)), patch.object(self.client, "small_request") as cleanup:
            with self.assertRaises(storage_types.WebDAVStatusError):
                self.client.upload_bytes(NAME + ".keep", b"keep")
            cleanup.assert_not_called()

    def test_keep_publication_checks_both_temporary_and_final_content(self):
        marker = NAME + ".keep"
        self.server.corrupt = True
        with self.assertRaisesRegex(ValueError, "不匹配"):
            self.client.upload_bytes(marker, b"keep")
        self.assertEqual(self.server.files, {})
        self.server.corrupt = False
        self.client.upload_bytes(marker, b"keep")
        self.client.upload_bytes(marker, b"keep")
        with self.assertRaises(storage_types.WebDAVStatusError):
            self.client.upload_bytes(marker, b"changed")
        self.assertEqual(self.server.files, {marker: b"keep"})

    def test_upload_from_cli_and_private_configuration(self):
        config_path = self.directory / "webdav.json"
        config_path.write_text(json.dumps(self.config), encoding="utf-8")
        config_path.chmod(0o600)
        self.directory.chmod(0o700)
        if os.name == "posix" and os.geteuid() != 0:
            self.skipTest("Production CLI requires root-owned config")
        location = subprocess.check_output([sys.executable, "-B", str(ROOT / "scripts/vw-storage.py"), "--config", str(config_path), "location"], text=True, encoding="utf-8")
        self.assertEqual(location.strip(), self.config["url"] + "vbm/")
        self.assertEqual(self.server.requests, [])
        output = subprocess.check_output([sys.executable, "-B", str(ROOT / "scripts/vw-storage.py"), "--config", str(config_path), "upload", str(self.archive)], text=True, encoding="utf-8")
        self.assertIn("SHA256", output)
        self.assertNotIn("secret-value", output)
        self.server.requests.clear()
        listing = subprocess.check_output([sys.executable, "-B", str(ROOT / "scripts/vw-storage.py"), "--config", str(config_path), "list-details"], text=True, encoding="utf-8")
        fields = listing.rstrip("\n").split("\t")
        self.assertEqual(len(fields), 6)
        self.assertEqual(fields[0], NAME)
        self.assertEqual(fields[4:], ["可删除", "可校验"])
        self.assertTrue(all(method == "PROPFIND" for method, _ in self.server.requests))

    def test_existing_empty_collection_upload_uses_canonical_path(self):
        self.server.collections.add(storage_layout.group_name(NAME) + "/")
        self.client.upload(self.archive)
        self.client.upload(self.archive)
        collections = [path for method, path in self.server.requests if method == "MKCOL"]
        self.assertTrue(collections)
        self.assertTrue(all(path.endswith("/") for path in collections))
        self.assertEqual(self.client.list_archives(), [NAME])

    def test_transient_collection_failure_retries_and_verifies_complete_upload(self):
        members = storage_layout.members_for(NAME)
        make_pair(self.directory, members[2], b"encrypted manifest")
        for signature in members[4:]:
            (self.directory / signature).write_bytes(b"signature fixture")
        group = storage_layout.group_name(NAME) + "/"
        group_path = urllib.parse.quote(self.server.base + group, safe="/")
        self.server.mkcol_failures = [500]
        with patch.object(storage_transport.time, "sleep") as sleep, patch.object(
            self.client, "require_directory", wraps=self.client.require_directory,
        ) as require_directory:
            self.client.upload(self.archive)
        sleep.assert_called_once_with(1)
        self.assertEqual([call.args for call in require_directory.call_args_list], [(), (group,)])
        self.assertEqual(
            [method for method, path in self.server.requests if path == group_path],
            ["MKCOL", "PROPFIND", "MKCOL"],
        )
        self.assertEqual(set(self.server.files), self.remote_keys(NAME))
        for member in members:
            remote_name = self.remote_key(NAME, member)
            self.assertEqual(self.client.remote_digest(remote_name), storage_integrity.file_digest(self.directory / member))
        self.assertEqual(self.client.list_archives(), [NAME])

    def test_transient_collection_failures_stop_after_three_attempts(self):
        group = storage_layout.group_name(NAME) + "/"
        group_path = urllib.parse.quote(self.server.base + group, safe="/")
        for status in (500, 502, 503, 504):
            with self.subTest(status=status):
                self.server.requests.clear()
                self.server.mkcol_failures = [status] * 3
                with patch.object(storage_transport.time, "sleep") as sleep:
                    with self.assertRaises(storage_types.WebDAVStatusError) as failure:
                        self.client.upload(self.archive)
                self.assertEqual(failure.exception.status, status)
                self.assertIn("MKCOL", str(failure.exception))
                self.assertEqual([call.args for call in sleep.call_args_list], [(1,), (2,)])
                self.assertEqual(
                    [method for method, path in self.server.requests if path == group_path],
                    ["MKCOL", "PROPFIND"] * 3,
                )
                self.assertFalse(any(method == "PUT" for method, _ in self.server.requests))
                self.assertFalse(self.server.files)
                self.assertEqual(self.archive.read_bytes(), PAYLOAD)
                storage_integrity.verify_local(self.archive)

    def test_collection_created_before_server_error_is_reconciled(self):
        group = storage_layout.group_name(NAME) + "/"
        for directory in (group, ""):
            with self.subTest(directory=directory):
                self.server.requests.clear()
                self.server.files.clear()
                self.server.collections.clear()
                self.server.root_exists = bool(directory)
                self.server.mkcol_failures = [500]
                self.server.mkcol_creates_before_failure = True
                with patch.object(storage_transport.time, "sleep") as sleep:
                    self.client.upload(self.archive)
                sleep.assert_not_called()
                created_path = urllib.parse.quote(self.server.base + directory, safe="/")
                self.assertEqual(
                    sum(method == "MKCOL" and path == created_path for method, path in self.server.requests),
                    1,
                )
                self.assertTrue(self.server.root_exists)
                self.assertEqual(set(self.server.files), {
                    self.remote_key(NAME), self.remote_key(NAME, NAME + ".sha256"),
                })
                self.assertEqual(self.client.remote_digest(self.remote_key(NAME)), hashlib.sha256(PAYLOAD).hexdigest())

    def test_failed_collection_probe_does_not_retry_or_upload(self):
        group = storage_layout.group_name(NAME) + "/"
        original_propfind = self.client.propfind
        for directory in (group, ""):
            for status in (401, 403, 405, 409, 501):
                with self.subTest(directory=directory, status=status):
                    self.server.requests.clear()
                    self.server.root_exists = bool(directory)
                    self.server.mkcol_failures = [500]

                    def failed_probe(name="", **options):
                        creation_attempted = any(method == "MKCOL" for method, _ in self.server.requests)
                        if name == directory and options.get("depth") == 0 and creation_attempted:
                            raise storage_types.WebDAVStatusError("PROPFIND", status)
                        return original_propfind(name, **options)

                    with patch.object(self.client, "propfind", side_effect=failed_probe), patch.object(
                        storage_transport.time, "sleep",
                    ) as sleep:
                        with self.assertRaises(storage_types.WebDAVStatusError) as failure:
                            self.client.upload(self.archive)
                    self.assertEqual(failure.exception.status, status)
                    self.assertEqual(failure.exception.method, "PROPFIND")
                    sleep.assert_not_called()
                    self.assertEqual(sum(method == "MKCOL" for method, _ in self.server.requests), 1)
                    self.assertFalse(any(method == "PUT" for method, _ in self.server.requests))
                    self.assertEqual(self.archive.read_bytes(), PAYLOAD)

    def test_invalid_collection_probe_cannot_accept_server_error(self):
        group = storage_layout.group_name(NAME) + "/"
        expected_path = self.server.base + group
        original_request = self.client.small_request
        cases = (
            ("file", expected_path, False, "HTTP/1.1 200 OK"),
            ("missing href", None, True, "HTTP/1.1 200 OK"),
            ("empty href", "", True, "HTTP/1.1 200 OK"),
            ("fragment only", "#", True, "HTTP/1.1 200 OK"),
            ("query only", "?", True, "HTTP/1.1 200 OK"),
            ("origin only", urllib.parse.urlunsplit((self.client.parsed.scheme, self.client.parsed.netloc, "", "", "")), True, "HTTP/1.1 200 OK"),
            ("wrong path", self.server.base + "other/", True, "HTTP/1.1 200 OK"),
            ("external href", "https://evil.invalid" + expected_path, True, "HTTP/1.1 200 OK"),
            ("failed properties", expected_path, True, "HTTP/1.1 403 Forbidden"),
            ("malformed XML", expected_path, True, "HTTP/1.1 200 OK"),
        )
        for label, href, collection, property_status in cases:
            with self.subTest(response=label):
                self.server.requests.clear()
                self.server.mkcol_failures = [500]
                root = ET.Element("{DAV:}multistatus")
                response = ET.SubElement(root, "{DAV:}response")
                if href is not None:
                    ET.SubElement(response, "{DAV:}href").text = href
                propstat = ET.SubElement(response, "{DAV:}propstat")
                ET.SubElement(propstat, "{DAV:}status").text = property_status
                resource = ET.SubElement(ET.SubElement(propstat, "{DAV:}prop"), "{DAV:}resourcetype")
                if collection:
                    ET.SubElement(resource, "{DAV:}collection")
                payload = b"<invalid" if label == "malformed XML" else ET.tostring(root)

                def invalid_probe(method, name="", *args, **options):
                    if method == "PROPFIND" and name == group and options.get("headers", {}).get("Depth") == "0":
                        return payload
                    return original_request(method, name, *args, **options)

                with patch.object(self.client, "small_request", side_effect=invalid_probe), patch.object(
                    storage_transport.time, "sleep",
                ) as sleep:
                    with self.assertRaises((ValueError, ET.ParseError)):
                        self.client.upload(self.archive)
                sleep.assert_not_called()
                self.assertEqual(sum(method == "MKCOL" for method, _ in self.server.requests), 1)
                self.assertFalse(any(method == "PUT" for method, _ in self.server.requests))
                self.assertEqual(self.archive.read_bytes(), PAYLOAD)

    def test_group_creation_preserves_normal_and_legacy_status_handling(self):
        for status in (201, 405, 409, 501):
            with self.subTest(status=status):
                self.server.requests.clear()
                self.server.files.clear()
                self.server.collections.clear()
                self.server.mkcol_failures = [] if status == 201 else [status]
                with patch.object(storage_transport.time, "sleep") as sleep, patch.object(
                    self.client, "require_directory", wraps=self.client.require_directory,
                ) as require_directory:
                    self.client.upload(self.archive)
                sleep.assert_not_called()
                self.assertEqual([call.args for call in require_directory.call_args_list], [()])
                self.assertEqual(sum(method == "MKCOL" for method, _ in self.server.requests), 1)
                self.assertEqual(self.client.remote_digest(self.remote_key(NAME)), hashlib.sha256(PAYLOAD).hexdigest())

    def test_root_creation_preserves_normal_and_legacy_status_handling(self):
        for status in (201, 405, 409, 501):
            with self.subTest(status=status):
                self.server.requests.clear()
                self.server.root_exists = False
                self.server.mkcol_failures = [] if status == 201 else [status]
                self.server.mkcol_creates_before_failure = status == 405
                with patch.object(storage_transport.time, "sleep") as sleep:
                    if status in (201, 405):
                        self.client.ensure_directory()
                    elif status == 409:
                        with self.assertRaisesRegex(ValueError, "上级目录不存在"):
                            self.client.ensure_directory()
                    else:
                        with self.assertRaises(storage_types.WebDAVStatusError) as failure:
                            self.client.ensure_directory()
                        self.assertEqual(failure.exception.status, status)
                sleep.assert_not_called()
                self.assertEqual(sum(method == "MKCOL" for method, _ in self.server.requests), 1)
                self.assertEqual(
                    sum(method == "PROPFIND" for method, _ in self.server.requests),
                    2 if status in (201, 405) else 1,
                )

    def test_wrong_auth_and_readonly_fail(self):
        bad = storage_webdav.WebDAV(dict(self.config, secret="wrong"))
        with self.assertRaisesRegex(ValueError, "401"):
            bad.list_archives()
        self.server.readonly = True
        with self.assertRaisesRegex(ValueError, "403"):
            self.client.upload(self.archive)
        self.assertTrue(self.archive.exists())
        self.assertEqual(self.server.files, {})

    def test_corrupt_upload_is_unpublished_and_retry_succeeds(self):
        self.server.corrupt = True
        with self.assertRaisesRegex(ValueError, "不匹配"):
            self.client.upload(self.archive)
        self.assertEqual(self.client.list_archives(), [])
        self.assertEqual(self.server.files, {})
        self.server.corrupt = False
        self.client.upload(self.archive)
        self.assertEqual(self.client.list_archives(), [NAME])

    def test_manifest_can_be_listed_and_downloaded_without_archive(self):
        manifest, checksum = storage_layout.members_for(NAME)[2:4]
        payload = b"encrypted manifest" * 400
        make_pair(self.directory, manifest, payload)
        for name in (manifest, checksum):
            self.server.files[self.remote_key(NAME, name)] = (self.directory / name).read_bytes()
        self.assertEqual(self.client.list_archives(manifests=True), [manifest])
        self.assertEqual(self.client.list_archives(), [])
        destination = self.directory / "download"
        result = self.client.download_manifest(NAME, destination)
        self.assertEqual(result.read_bytes(), payload)
        storage_integrity.verify_member(result)
        with self.assertRaises(FileExistsError):
            self.client.download_manifest(NAME, destination)
        self.assertEqual(result.read_bytes(), payload)
        self.server.files[self.remote_key(NAME, manifest)] = b"broken"
        with self.assertRaisesRegex(ValueError, "SHA256"):
            self.client.download_manifest(NAME, self.directory / "corrupt")

    def test_history_delete_removes_only_selected_group(self):
        for name in (*storage_layout.members_for(NAME), *storage_layout.members_for(ROLLBACK)):
            owner = NAME if name in storage_layout.members_for(NAME) else ROLLBACK
            self.server.files[self.remote_key(owner, name)] = b"payload"
        self.client.delete_remote(NAME)
        self.assertEqual(set(self.server.files), self.remote_keys(ROLLBACK))

    def test_group_directory_removed_and_unknown_children_preserved(self):
        self.client.upload(self.archive)
        group = storage_layout.group_name(NAME)
        self.server.files[group + "/unrelated.txt"] = b"preserve"
        self.client.delete_remote(NAME)
        self.assertIn(group + "/unrelated.txt", self.server.files)
        self.assertIn(group + "/", self.server.collections)
        self.server.files.pop(group + "/unrelated.txt")
        self.client.upload(self.archive)
        self.client.delete_remote(NAME)
        self.assertNotIn(group + "/", self.server.collections)

    def test_empty_or_failed_collection_listing_cannot_delete_directory(self):
        for payload in (
            b'<d:multistatus xmlns:d="DAV:"/>',
            ('<d:multistatus xmlns:d="DAV:"><d:response><d:href>' + self.server.base + storage_layout.group_name(NAME) + '/</d:href><d:propstat><d:status>HTTP/1.1 404 Not Found</d:status><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop></d:propstat></d:response></d:multistatus>').encode(),
        ):
            with patch.object(self.client, "small_request", return_value=payload) as request:
                self.client.remove_empty_group(storage_layout.group_name(NAME))
            self.assertEqual([call.args[0] for call in request.call_args_list], ["PROPFIND"])

    def test_keep_unkeep_and_legacy_roundtrip(self):
        self.client.upload(self.archive)
        self.client.set_keep(NAME, True)
        with self.assertRaisesRegex(ValueError, "保护"):
            self.client.delete_remote(NAME)
        self.client.set_keep(NAME, False)
        self.client.delete_remote(NAME)
        for member in (NAME, NAME + ".sha256"):
            self.server.files[member] = (self.directory / member).read_bytes()
        self.assertEqual(self.client.list_archives(), [NAME])
        self.client.download(NAME, self.directory / "legacy")
        self.client.set_keep(NAME, True)
        self.assertIn(NAME + ".keep", self.server.files)
        self.client.set_keep(NAME, False)
        self.client.delete_remote(NAME)
        self.assertFalse(self.server.files)

    def test_legacy_upload_retry_preserves_layout_and_rejects_ambiguity(self):
        self.server.files[NAME] = self.archive.read_bytes()
        self.client.upload(self.archive)
        self.assertEqual(set(self.server.files), {NAME, NAME + ".sha256"})
        self.client.upload(self.archive)
        self.assertEqual(self.client.list_archives(), [NAME])
        self.server.files[self.remote_key(NAME)] = self.archive.read_bytes()
        with self.assertRaisesRegex(ValueError, "两种布局"):
            self.client.upload(self.archive)

    def test_remote_members_must_match_parent_backup_id(self):
        self.assertFalse(storage_layout.remote_name_valid(storage_layout.group_name(ROLLBACK) + "/" + NAME))
        self.assertFalse(storage_layout.remote_name_valid(storage_layout.group_name(ROLLBACK) + "/" + NAME + ".keep"))
        self.assertTrue(storage_layout.remote_name_valid(storage_layout.group_name(NAME) + "/" + NAME))

    def test_signed_sidecars_roundtrip(self):
        signature_name = NAME + ".sha256.sig"
        (self.directory / signature_name).write_bytes(b"signature-fixture")
        self.client.upload(self.archive)
        restored = self.directory / "restore"
        self.client.download(NAME, restored)
        self.assertEqual((restored / signature_name).read_bytes(), b"signature-fixture")
        self.server.files[self.remote_key(NAME)[:-len(NAME)] + ".keep"] = b"keep"
        with self.assertRaisesRegex(ValueError, "保护"):
            self.client.delete_remote(NAME)

    def test_conflicting_remote_file_is_preserved(self):
        self.server.files[self.remote_key(NAME)] = b"existing different data"
        with self.assertRaisesRegex(ValueError, "同名"):
            self.client.upload(self.archive)
        self.assertEqual(self.server.files[self.remote_key(NAME)], b"existing different data")
        self.assertNotIn(self.remote_key(NAME, NAME + ".sha256"), self.server.files)

    def test_download_checksum_mismatch_removes_partial(self):
        self.client.upload(self.archive)
        self.server.files[self.remote_key(NAME)] += b"corruption"
        destination = self.directory / "download"
        with self.assertRaisesRegex(ValueError, "不匹配"):
            self.client.download(NAME, destination)
        self.assertEqual(list(destination.iterdir()), [])

    def test_download_preserves_files_created_after_empty_directory_check(self):
        self.client.upload(self.archive)
        original_request = self.client.request
        for conflict in (NAME, NAME + ".sha256", NAME + ".sha256.sig"):
            self.server.files[self.remote_key(NAME, NAME + ".sha256.sig")] = b"signature"
            destination = self.directory / ("race-" + conflict)
            destination.mkdir()
            target = destination / conflict
            def conflicting_request(method, name="", *args, **kwargs):
                if method == "GET" and name == self.remote_key(NAME):
                    target.write_bytes(b"preserve concurrent file")
                return original_request(method, name, *args, **kwargs)
            with patch.object(self.client, "request", side_effect=conflicting_request):
                with self.assertRaises(FileExistsError):
                    self.client.download(NAME, destination)
            self.assertEqual(list(destination.iterdir()), [target])
            self.assertEqual(target.read_bytes(), b"preserve concurrent file")

    def test_stream_download_enforces_space_without_content_length(self):
        self.client.upload(self.archive)
        response, connection = Mock(), Mock()
        response.getheader.return_value = None
        response.read.side_effect = [PAYLOAD, b""]
        destination = self.directory / "space-limited"
        destination.mkdir()
        with patch.object(self.client, "request", return_value=(connection, response)), patch.object(storage_transport.shutil, "disk_usage", return_value=Mock(free=1)):
            with self.assertRaisesRegex(ValueError, "剩余空间不足"):
                self.client.download_file(self.remote_key(NAME), destination / NAME, hashlib.sha256(PAYLOAD).hexdigest(), 0)
        self.assertEqual(list(destination.iterdir()), [])
        connection.close.assert_called_once()

    def test_checksum_matching_non_age_payload_is_rejected_and_cleaned(self):
        self.client.upload(self.archive)
        payload = b"not an age file"
        self.server.files[self.remote_key(NAME)] = payload
        self.server.files[self.remote_key(NAME, NAME + ".sha256")] = hashlib.sha256(payload).hexdigest().encode() + b"  " + NAME.encode() + b"\n"
        destination = self.directory / "bad-age-header"
        with self.assertRaisesRegex(ValueError, "age 文件头"):
            self.client.download(NAME, destination)
        self.assertEqual(list(destination.iterdir()), [])

    def test_download_rejects_malicious_checksum_and_existing_directory(self):
        self.client.upload(self.archive)
        with self.assertRaisesRegex(ValueError, "为空"):
            self.client.download(NAME, self.directory)
        self.server.files[self.remote_key(NAME, NAME + ".sha256")] = hashlib.sha256(PAYLOAD).hexdigest().encode() + b"  ../evil\n"
        with self.assertRaisesRegex(ValueError, "原始文件名"):
            self.client.download(NAME, self.directory / "download")

    def test_redirects_and_insecure_remote_urls_are_rejected(self):
        for status in (301, 302, 307, 308):
            self.server.redirect = status
            self.server.requests.clear()
            with self.assertRaisesRegex(ValueError, str(status)):
                self.client.remote_digest(NAME)
            self.assertEqual(len(self.server.requests), 1)
        for url in ("http://example.com/backups/", "https://user@example.com/", "https://example.com/../root", "https://example.com/?token=hidden", "https://example.com/\nroot", "https://example.com:0/", "https://example.com:70000/"):
            with self.assertRaises(ValueError):
                storage_webdav.WebDAV(dict(self.config, url=url))

    def test_existing_vbm_url_is_not_nested_again(self):
        client = storage_webdav.WebDAV(dict(self.config, url=self.config["url"] + "vbm/"))
        self.assertEqual(client.backup_url(), self.config["url"] + "vbm/")

    def test_rollback_archive_roundtrip(self):
        archive = make_pair(self.directory, ROLLBACK)
        self.client.upload(archive)
        self.assertEqual(self.client.list_archives(), [ROLLBACK])
        self.client.download(ROLLBACK, self.directory / "download")

    def signed_group(self, days_old=0, *, prefix="vw", signing=None):
        signing = signing or self.directory / "retention-signing"
        if not signing.exists():
            make_signing_fixture(signing)
        timestamp = time.time() - days_old * 86400
        stamp = datetime.fromtimestamp(timestamp, timezone.utc).strftime("%Y%m%d-%H%M%S")
        name = f"{prefix}-{stamp}.tar.gz.age"
        for member in (name, name.removesuffix(".tar.gz.age") + ".manifest.json.age"):
            archive = make_pair(self.directory, member)
            with patch.object(storage_signing, "trusted_file", side_effect=lambda path, **kwargs: path.is_file()), patch.object(storage_webdav, "trusted_file", side_effect=lambda path, **kwargs: path.is_file()):
                storage_signing.sign_backup(archive, signing)
            os.utime(archive, (timestamp, timestamp))
        self.client.upload(self.directory / name)
        return name

    def prune_groups(self, remote_days=30, local_days=30, minimum=1):
        with patch.object(storage_signing, "trusted_file", side_effect=lambda path, **kwargs: path.is_file()), patch.object(storage_webdav, "trusted_file", side_effect=lambda path, **kwargs: path.is_file()):
            self.client.prune(self.directory, remote_days, minimum, local_days=local_days,
                              pending=self.directory / "pending", signing_directory=self.directory / "retention-signing")

    def test_coordinated_retention_removes_expired_group_from_both_sides(self):
        expired = self.signed_group(120)
        latest = self.signed_group()
        self.prune_groups()
        for member in storage_layout.members_for(expired):
            self.assertFalse((self.directory / member).exists())
            self.assertNotIn(self.remote_key(expired, member), self.server.files)
        for member in storage_layout.members_for(latest):
            self.assertTrue((self.directory / member).exists())
            self.assertIn(self.remote_key(latest, member), self.server.files)

    def test_local_orphan_is_retained_without_proof_of_remote_deletion(self):
        expired = self.signed_group(45)
        self.signed_group()
        self.prune_groups(remote_days=30, local_days=60)
        self.assertNotIn(self.remote_key(expired), self.server.files)
        self.assertTrue((self.directory / expired).exists())
        future = time.time() + 365 * 86400
        with patch.object(storage_webdav.time, "time", return_value=future):
            self.signed_group()
            self.prune_groups(remote_days=30, local_days=60)
        self.assertTrue((self.directory / expired).exists())

    def test_remote_orphan_expires_without_a_local_copy(self):
        expired = self.signed_group(120)
        for member in storage_layout.members_for(expired):
            (self.directory / member).unlink()
        self.signed_group()
        self.prune_groups()
        self.assertNotIn(self.remote_key(expired), self.server.files)

    def test_retention_preserves_keep_pending_rollback_and_minimum(self):
        local_keep = self.signed_group(120)
        remote_keep = self.signed_group(121)
        pending = self.signed_group(122)
        rollback = self.signed_group(123, prefix="pre-restore")
        latest = self.signed_group()
        (self.directory / (local_keep + ".keep")).touch()
        self.server.files[self.remote_key(remote_keep)[:-len(remote_keep)] + ".keep"] = b"keep"
        queue = self.directory / "pending/webdav"
        queue.mkdir(parents=True)
        (queue / pending).touch()
        self.prune_groups()
        for name in (local_keep, remote_keep, pending, rollback, latest):
            self.assertIn(self.remote_key(name), self.server.files)
            self.assertTrue((self.directory / name).exists())
        unprotected = self.signed_group(124)
        before = dict(self.server.files)
        self.prune_groups(minimum=100)
        self.assertEqual(self.server.files, before)
        self.assertTrue((self.directory / unprotected).exists())

    def test_retention_refuses_untrusted_corrupt_incomplete_or_stale_replacements(self):
        expired = self.signed_group(120)
        latest = self.signed_group()
        original = dict(self.server.files)
        untrusted = self.directory / "untrusted"
        make_signing_fixture(untrusted)
        for scenario in ("untrusted", "corrupt", "incomplete", "stale"):
            self.server.files = dict(original)
            if scenario == "untrusted":
                for member in (latest, latest.removesuffix(".tar.gz.age") + ".manifest.json.age"):
                    Path(str(self.directory / member) + ".sha256.sig").unlink()
                    with patch.object(storage_signing, "trusted_file", side_effect=lambda path, **kwargs: path.is_file()), patch.object(storage_webdav, "trusted_file", side_effect=lambda path, **kwargs: path.is_file()):
                        storage_signing.sign_backup(self.directory / member, untrusted)
                    self.server.files[self.remote_key(latest, member + ".sha256.sig")] = Path(str(self.directory / member) + ".sha256.sig").read_bytes()
            elif scenario == "corrupt":
                self.server.files[self.remote_key(latest)] += b"corrupt"
            elif scenario == "incomplete":
                del self.server.files[self.remote_key(latest, latest + ".sha256.sig")]
            before = dict(self.server.files)
            with patch.object(storage_webdav.time, "time", return_value=time.time() + (365 * 86400 if scenario == "stale" else 0)):
                self.prune_groups()
            self.assertEqual(self.server.files, before, scenario)
            self.assertTrue((self.directory / expired).exists(), scenario)

    def test_retention_disabled_only_prunes_local_with_matching_remote(self):
        expired = self.signed_group(120)
        self.prune_groups(remote_days=0)
        self.assertIn(self.remote_key(expired), self.server.files)
        self.assertFalse((self.directory / expired).exists())

    def test_retention_disabled_honors_remote_keep_on_any_group_member(self):
        expired = self.signed_group(120)
        manifest = storage_layout.members_for(expired)[2]
        self.server.files[self.remote_key(expired, manifest) + ".keep"] = b"keep"
        self.prune_groups(remote_days=0)
        for member in storage_layout.members_for(expired):
            self.assertTrue((self.directory / member).exists())

    def test_retention_network_failure_does_not_delete_local(self):
        expired = self.signed_group(120)
        self.signed_group()
        before = dict(self.server.files)
        self.server.redirect = True
        self.prune_groups()
        self.assertEqual(self.server.files, before)
        self.assertTrue((self.directory / expired).exists())


class PersistentDAVHandler(DAVHandler):
    protocol_version = "HTTP/1.1"
    disable_nagle_algorithm = True

    def setup(self):
        super().setup()
        self.server.connection_count += 1

    def parse_request(self):
        result = super().parse_request()
        if result:
            self.server.trace.append((self.command, urllib.parse.unquote(self.path)))
        return result

    def send_response(self, code, message=None):
        self.sent_length = False
        super().send_response(code, message)

    def send_header(self, keyword, value):
        if keyword.lower() == "content-length":
            self.sent_length = True
        super().send_header(keyword, value)

    def end_headers(self):
        if not self.sent_length:
            self.send_header("Content-Length", "0")
        if getattr(self.server, "force_close", False):
            self.send_header("Connection", "close")
            self.close_connection = True
        super().end_headers()

    def disconnect(self, *_):
        self.close_connection = True
        self.connection.shutdown(socket.SHUT_WR)

    def dispatch(self, method):
        failures = self.server.failures.get(method, [])
        failure = failures.pop(0) if failures else None
        original = getattr(super(), "do_" + method)
        if isinstance(failure, int):
            self.rfile.read(int(self.headers.get("Content-Length", "0")))
            self.send_error(failure)
        elif failure == "before_commit":
            self.rfile.read(int(self.headers.get("Content-Length", "0")))
            self.disconnect()
        elif failure == "after_commit":
            with patch.object(self, "send_content", side_effect=self.disconnect):
                original()
        elif failure == "slow_stream":
            self.send_response(200)
            self.send_header("Content-Length", "100000")
            self.end_headers()
            try:
                for _ in range(100):
                    self.wfile.write(b"x" * 100)
                    self.wfile.flush()
                    time.sleep(0.02)
            except (OSError, ValueError):
                pass
            self.close_connection = True
        elif failure == "truncated":
            name = urllib.parse.unquote(self.path).removeprefix(self.server.base)
            content = self.server.files[name]
            self.send_response(200)
            self.send_header("Content-Length", str(len(content)))
            self.end_headers()
            self.wfile.write(content[:len(content) // 2])
            self.wfile.flush()
            self.disconnect()
        else:
            original()

    def do_GET(self):
        self.dispatch("GET")

    def do_PROPFIND(self):
        self.dispatch("PROPFIND")

    def do_PUT(self):
        self.dispatch("PUT")

    def do_MOVE(self):
        self.dispatch("MOVE")

    def do_MKCOL(self):
        self.dispatch("MKCOL")


class WebDAVPersistentTests(unittest.TestCase):
    handler = PersistentDAVHandler
    setUp = WebDAVTests.setUp
    tearDown = WebDAVTests.tearDown

    def test_total_deadline_stops_continuous_reads_and_removes_partial_download(self):
        self.client.operation_timeout = 0.15
        self.server.failures["GET"] = ["slow_stream"]
        started = time.monotonic()
        with self.assertRaisesRegex(ValueError, "总时限"):
            self.client.remote_digest(NAME)
        self.assertLess(time.monotonic() - started, 1.5)
        self.server.failures["GET"] = ["slow_stream"]
        target = self.directory / "partial-download"
        with self.assertRaisesRegex(ValueError, "总时限"):
            self.client.download_file(NAME, target, "0" * 64, 0)
        self.assertFalse(target.exists())
        self.assertTrue(self.archive.exists())

    def test_upload_reuses_connection_snapshot_and_both_actual_reads(self):
        group = storage_layout.group_name(NAME)
        self.server.collections.add("vw-20200101-000000/")
        self.client.upload(self.archive)
        self.assertEqual(self.server.connection_count, 1)
        listings = [path for method, path in self.server.trace if method == "PROPFIND"]
        self.assertEqual(listings, [self.server.base, self.server.base, self.server.base + "vw-20200101-000000/"])
        for member in (NAME, NAME + ".sha256"):
            final_path = self.server.base + group + "/" + member
            reads = [path for method, path in self.server.trace if method == "GET"
                     and (path == final_path or path.startswith(final_path + ".upload-"))]
            self.assertEqual(len(reads), 2)
            self.assertEqual(reads[-1], final_path)
            self.assertIn(".upload-", reads[0])
        self.client.upload(self.archive)
        self.assertEqual(sum(method == "PUT" for method, _ in self.server.trace), 2)
        self.assertEqual(self.server.connection_count, 2)
        result = self.client.download(NAME, self.directory / "persistent-download")
        self.assertEqual(result.read_bytes(), PAYLOAD)
        self.client.delete_remote(NAME)
        self.assertFalse(self.server.files)
        self.client.close()
        self.client.close()
        self.assertIsNone(self.client._connection)

    def test_transient_reads_retry_three_times_without_nested_requests(self):
        self.server.files[NAME] = PAYLOAD
        for method in ("GET", "PROPFIND"):
            for status in (500, 502, 503, 504):
                with self.subTest(method=method, status=status):
                    self.server.trace.clear()
                    self.server.failures[method] = [status, status]
                    operation = self.client.list_members if method == "PROPFIND" else lambda: self.client.remote_digest(NAME)
                    with patch.object(storage_transport.time, "sleep") as sleep:
                        operation()
                    self.assertEqual(sum(command == method for command, _ in self.server.trace), 3)
                    self.assertEqual([call.args for call in sleep.call_args_list], [(1,), (2,)])
                    self.server.trace.clear()
                    self.server.failures[method] = [status] * 4
                    with patch.object(storage_transport.time, "sleep"), self.assertRaises(storage_types.WebDAVStatusError):
                        operation()
                    self.assertEqual(sum(command == method for command, _ in self.server.trace), 3)
                    self.server.failures.clear()

    def test_directory_creation_reconciles_connection_loss_and_bounds_retries(self):
        for failure in ("before_commit", "after_commit"):
            with self.subTest(failure=failure):
                self.server.collections.clear()
                self.server.trace.clear()
                self.server.failures["MKCOL"] = [failure]
                with patch.object(storage_transport.time, "sleep"):
                    self.client.create_directory("vw-20200101-000000/")
                self.assertIn("vw-20200101-000000/", self.server.collections)
                expected = 2 if failure == "before_commit" else 1
                self.assertEqual(sum(method == "MKCOL" for method, _ in self.server.trace), expected)
        self.server.collections.clear()
        self.server.trace.clear()
        self.server.failures["MKCOL"] = ["before_commit"] * 4
        with patch.object(storage_transport.time, "sleep"), self.assertRaises(ConnectionError):
            self.client.create_directory("vw-20200101-000000/")
        self.assertEqual(sum(method == "MKCOL" for method, _ in self.server.trace), 3)

    def test_truncated_hash_and_download_restart_from_the_first_byte(self):
        self.server.files[NAME] = PAYLOAD
        expected = hashlib.sha256(PAYLOAD).hexdigest()
        self.server.failures["GET"] = ["truncated"]
        with patch.object(storage_transport.time, "sleep"):
            self.assertEqual(self.client.remote_digest(NAME), expected)
        target = self.directory / "downloaded.age"
        self.server.failures["GET"] = ["truncated"]
        with patch.object(storage_transport.time, "sleep"):
            self.client.download_file(NAME, target, expected, 0)
        self.assertEqual(target.read_bytes(), PAYLOAD)
        target.unlink()
        self.server.trace.clear()
        self.server.failures["GET"] = ["truncated"] * 4
        with patch.object(storage_transport.time, "sleep"), self.assertRaises(http.client.IncompleteRead):
            self.client.download_file(NAME, target, expected, 0)
        self.assertFalse(target.exists())
        self.assertEqual(sum(method == "GET" for method, _ in self.server.trace), 3)

    def test_unknown_put_preserves_temp_and_rewinds_the_complete_source(self):
        self.server.failures["PUT"] = ["after_commit"]
        with patch.object(storage_transport.time, "sleep"):
            self.client.upload(self.archive)
        group = storage_layout.group_name(NAME) + "/"
        self.assertEqual(self.server.files[group + NAME], PAYLOAD)
        unknown = [name for name in self.server.files if ".upload-" in name]
        self.assertEqual(len(unknown), 1)
        self.assertEqual(self.server.files[unknown[0]], PAYLOAD)
        attempts = [path for method, path in self.server.trace if method == "PUT" and NAME + ".upload-" in path]
        self.assertEqual(len(attempts), 2)
        self.assertNotEqual(attempts[0], attempts[1])

    def test_put_server_errors_are_bounded_and_never_delete_unknown_temps(self):
        self.server.failures["PUT"] = [503] * 4
        with patch.object(storage_transport.time, "sleep"), self.assertRaises(storage_types.WebDAVStatusError):
            self.client.upload_bytes(NAME + ".keep", b"keep")
        self.assertEqual(sum(method == "PUT" for method, _ in self.server.trace), 3)
        self.assertFalse(any(method == "DELETE" for method, _ in self.server.trace))

    def test_move_response_loss_reconciles_actual_final_bytes(self):
        for failure in ("before_commit", "after_commit"):
            with self.subTest(failure=failure):
                self.server.files.clear()
                self.server.trace.clear()
                self.server.failures["MOVE"] = [failure]
                with patch.object(storage_transport.time, "sleep"):
                    self.client.upload_bytes(NAME + ".keep", b"keep")
                self.assertEqual(self.server.files, {NAME + ".keep": b"keep"})
                self.assertEqual(sum(method == "MOVE" for method, _ in self.server.trace), 2 if failure == "before_commit" else 1)

    def test_move_collision_reads_final_once_and_preserves_conflicting_bytes(self):
        marker = NAME + ".keep"
        self.server.files[marker] = b"keep"
        self.client.upload_bytes(marker, b"keep")
        self.assertEqual(sum(method == "GET" and path == self.server.base + marker for method, path in self.server.trace), 1)
        with self.assertRaises(storage_types.WebDAVStatusError):
            self.client.upload_bytes(marker, b"changed")
        self.assertEqual(self.server.files, {marker: b"keep"})

    def test_unread_body_and_connection_close_force_safe_reconnection(self):
        self.server.files[NAME] = PAYLOAD
        with self.assertRaisesRegex(ValueError, "超过大小限制"):
            self.client.small_request("GET", NAME, limit=1)
        self.assertEqual(self.client.remote_digest(NAME), hashlib.sha256(PAYLOAD).hexdigest())
        self.assertEqual(self.server.connection_count, 2)
        self.server.force_close = True
        self.client.close()
        before = self.server.connection_count
        self.client.remote_digest(NAME)
        self.client.remote_digest(NAME)
        self.assertEqual(self.server.connection_count - before, 2)


if __name__ == "__main__":
    unittest.main()
