from email.utils import parsedate_to_datetime
from contextlib import contextmanager
from functools import wraps
from pathlib import Path
import base64
import hashlib
import http.client
import os
import re
import shutil
import ssl
import socket
import sys
import threading
import time
import urllib.parse
import uuid
import xml.etree.ElementTree as ET
from vw_storage_layout import remote_name_valid
from vw_storage_types import CHUNK_SIZE, WebDAVStatusError


def bounded_webdav_operation(method):
    @wraps(method)
    def bounded(self, *args, **kwargs):
        with self.operation_deadline():
            return method(self, *args, **kwargs)
    return bounded


def parse_webdav_xml(content):
    xml_text = content.decode("utf-8-sig")
    if "<!DOCTYPE" in xml_text.upper() or "<!ENTITY" in xml_text.upper():
        raise ValueError("WebDAV XML 包含不受支持的声明")
    root = ET.fromstring(xml_text)
    if root.tag != "{DAV:}multistatus":
        raise ValueError("WebDAV 未返回 multistatus 列表")
    return root


def response_properties(entry):
    properties = {}
    for propstat in entry.findall("{DAV:}propstat"):
        if re.fullmatch(r"HTTP/\S+ 200(?: .*)?", propstat.findtext("{DAV:}status", "")):
            properties.update((prop.tag, prop) for prop in propstat.findall("{DAV:}prop/*"))
    return properties


class WebDAVTransport:
    def __init__(self, config):
        if not isinstance(config, dict) or any(not isinstance(config.get(field, ""), str) for field in ("url", "username", "secret")):
            raise ValueError("WebDAV 配置字段格式无效")
        if not config.get("url", "").isprintable():
            raise ValueError("WebDAV 地址格式无效")
        parsed = urllib.parse.urlsplit(config.get("url", ""))
        if parsed.scheme not in ("https", "http") or not parsed.hostname or "@" in parsed.netloc or parsed.query or parsed.fragment or not parsed.netloc.isprintable():
            raise ValueError("WebDAV 地址须为专用目录 URL，凭据请填写到用户名和密码字段")
        if parsed.scheme == "http" and parsed.hostname not in ("localhost", "127.0.0.1", "::1"):
            raise ValueError("远程 WebDAV 必须使用 HTTPS")
        if parsed.port == 0:
            raise ValueError("WebDAV 端口无效")
        decoded = urllib.parse.unquote(parsed.path)
        if any(part in (".", "..") for part in decoded.split("/")) or any(ord(char) < 32 for char in decoded) or "\\" in decoded:
            raise ValueError("WebDAV 目录路径无效")
        if re.search(r"%[a-fA-F0-9]{2}", decoded):
            raise ValueError("WebDAV 目录路径不接受多重编码")
        if decoded.rstrip("/").rsplit("/", 1)[-1] != "vbm":
            decoded = decoded.rstrip("/") + "/vbm"
        self.parsed = parsed
        self.path = urllib.parse.quote(decoded.rstrip("/") + "/", safe="/")
        username, secret = config.get("username", ""), config.get("secret", "")
        if ":" in username or any(char in username + secret for char in "\r\n\x00"):
            raise ValueError("WebDAV 凭据格式无效")
        self.authorization = "Basic " + base64.b64encode((username + ":" + secret).encode("utf-8")).decode("ascii")
        self._connection = None
        self._connection_pid = os.getpid()
        self._tls_context = None
        self.operation_timeout = 1800
        self._deadline = None
        self._response_socket = None
        self._deadline_expired = threading.Event()

    def check_deadline(self):
        if self._deadline is not None and (self._deadline_expired.is_set() or time.monotonic() >= self._deadline):
            raise ValueError("WebDAV 操作超过总时限，本地密文已保留")

    def expire_deadline(self):
        self._deadline_expired.set()
        connection = self._connection
        sock = getattr(connection, "sock", None) or self._response_socket
        if sock is not None:
            try:
                sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass

    @contextmanager
    def operation_deadline(self):
        if self._deadline is not None:
            self.check_deadline()
            yield
            return
        self._deadline_expired.clear()
        self._deadline = time.monotonic() + self.operation_timeout
        timer = threading.Timer(self.operation_timeout, self.expire_deadline)
        timer.daemon = True
        timer.start()
        try:
            yield
            self.check_deadline()
        finally:
            timer.cancel()
            timer.join()
            self._deadline = None

    def close(self):
        connection, self._connection = self._connection, None
        self._response_socket = None
        if connection is not None:
            connection.close()

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()

    def retryable(self, error):
        self.check_deadline()
        if isinstance(error, WebDAVStatusError):
            return error.status in (500, 502, 503, 504)
        return isinstance(error, (ConnectionError, TimeoutError, http.client.IncompleteRead, ssl.SSLEOFError))

    def discard_response(self, connection, response):
        try:
            response.close()
        finally:
            if connection is self._connection:
                self._connection = None
            connection.close()

    def finish_response(self, connection, response):
        reusable = (
            response.version == 11 and not response.will_close and response.isclosed()
            and (response.chunked or response.length == 0)
        )
        if reusable:
            response.close()
        else:
            self.discard_response(connection, response)

    @staticmethod
    def require_complete(response):
        if response.length is not None and response.length != 0:
            raise http.client.IncompleteRead(b"", response.length)

    def backup_url(self):
        return urllib.parse.urlunsplit((self.parsed.scheme, self.parsed.netloc, self.path, "", ""))

    def request(self, method, name="", body=None, headers=None):
        self.check_deadline()
        if name and not remote_name_valid(name, temporary=True):
            raise ValueError("WebDAV 文件名无效")
        if self._connection is not None and getattr(self._connection, "sock", None) is None:
            self.close()
        if self._connection_pid != os.getpid():
            self.close()
            self._connection_pid = os.getpid()
        if self._connection is None:
            connection_type = http.client.HTTPSConnection if self.parsed.scheme == "https" else http.client.HTTPConnection
            remaining = 60 if self._deadline is None else max(0.001, self._deadline - time.monotonic())
            options = {"timeout": min(60, remaining)}
            if self.parsed.scheme == "https":
                if self._tls_context is None:
                    self._tls_context = ssl.create_default_context()
                options["context"] = self._tls_context
            self._connection = connection_type(self.parsed.hostname, self.parsed.port, **options)
        connection = self._connection
        request_headers = {"Authorization": self.authorization, "Accept-Encoding": "identity"}
        request_headers.update(headers or {})
        try:
            connection.request(method, self.path + urllib.parse.quote(name, safe="/"), body=body, headers=request_headers)
            self._response_socket = connection.sock
            response = connection.getresponse()
            self.check_deadline()
        except BaseException:
            self.close()
            self.check_deadline()
            raise
        if response.status not in (200, 201, 204, 207):
            error = WebDAVStatusError(method, response.status)
            try:
                response.read(4096)
            finally:
                self.finish_response(connection, response)
            raise error
        return connection, response

    @bounded_webdav_operation
    def small_request(self, method, name="", body=None, headers=None, limit=4096, *, statuses=None):
        attempts = 3 if method in ("GET", "PROPFIND", "DELETE") else 1
        for attempt in range(attempts):
            try:
                connection, response = self.request(method, name, body, headers)
                try:
                    if statuses is not None and response.status not in statuses:
                        raise WebDAVStatusError(method, response.status)
                    content = response.read(limit + 1 if limit is not None else 4096)
                    if limit is not None:
                        if len(content) > limit:
                            raise ValueError("WebDAV 响应超过大小限制")
                        self.require_complete(response)
                except BaseException:
                    self.discard_response(connection, response)
                    raise
                self.finish_response(connection, response)
                return content
            except Exception as error:
                if attempt + 1 == attempts or not self.retryable(error):
                    raise
                time.sleep(attempt + 1)

    def propfind(self, name="", *, depth=1, include_size=False):
        properties = b"<d:resourcetype/><d:getlastmodified/>"
        if include_size:
            properties += b"<d:getcontentlength/>"
        body = b'<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop>' + properties + b"</d:prop></d:propfind>"
        return parse_webdav_xml(self.small_request(
            "PROPFIND", name, body=body,
            headers={"Depth": str(depth), "Content-Type": "application/xml"}, limit=8 * 1024 * 1024,
        ))

    def response_path(self, entry, base):
        href = urllib.parse.urlsplit(entry.findtext("{DAV:}href", ""))
        if href.netloc and (href.netloc != self.parsed.netloc or href.scheme != self.parsed.scheme):
            return None
        if href.query or href.fragment or (href.scheme and not href.netloc):
            return None
        path = urllib.parse.unquote(href.path)
        return path if path.startswith("/") else base + path

    def require_directory(self, name=""):
        root = self.propfind(name, depth=0)
        expected = urllib.parse.unquote(self.path + name).rstrip("/")
        for entry in root.findall("{DAV:}response"):
            if not urllib.parse.urlsplit(entry.findtext("{DAV:}href", "")).path:
                continue
            path = self.response_path(entry, expected + "/")
            resource = response_properties(entry).get("{DAV:}resourcetype")
            if path is not None and path.rstrip("/") == expected and resource is not None and resource.find("{DAV:}collection") is not None:
                return
        raise ValueError("WebDAV 目录不存在或不是集合")

    def create_directory(self, name=""):
        for attempt in range(3):
            try:
                self.small_request("MKCOL", name)
                return
            except Exception as create_error:
                if not self.retryable(create_error):
                    raise
                try:
                    self.require_directory(name)
                    return
                except WebDAVStatusError as probe_error:
                    if probe_error.status != 404:
                        raise
                    if attempt == 2:
                        raise create_error from probe_error
                delay = attempt + 1
                detail = f"HTTP {create_error.status}" if isinstance(create_error, WebDAVStatusError) else "连接中断或超时"
                print(f"WebDAV 创建目录暂时失败（{detail}），{delay} 秒后重试（{attempt + 2}/3）。", file=sys.stderr)
                time.sleep(delay)

    def ensure_directory(self):
        try:
            self.require_directory()
        except WebDAVStatusError as error:
            if error.status != 404:
                raise
            try:
                self.create_directory()
            except WebDAVStatusError as create_error:
                if create_error.method != "MKCOL":
                    raise
                if create_error.status == 409:
                    raise ValueError("WebDAV 上级目录不存在：请先在 WebDAV 服务端创建所填写的目录，工具只会在其下自动创建 vbm 子目录") from create_error
                if create_error.status != 405:
                    raise
            self.require_directory()

    def member_snapshot(self, *, include_size=False):
        names, collections = {}, [""]
        for prefix in collections:
            base = urllib.parse.unquote(self.path) + prefix
            root = self.propfind(prefix, include_size=include_size)
            for entry in root.findall("{DAV:}response"):
                path = self.response_path(entry, base)
                if path is None or not path.startswith(base):
                    continue
                leaf = path[len(base):].strip("/")
                name = prefix + leaf
                if not leaf or not remote_name_valid(name, temporary=True):
                    continue
                properties = response_properties(entry)
                resource = properties.get("{DAV:}resourcetype")
                if resource is None:
                    raise ValueError("WebDAV 备份目录属性不完整，停止处理")
                if resource.find("{DAV:}collection") is not None:
                    if not prefix and "/" not in leaf and remote_name_valid(leaf):
                        collection = leaf + "/"
                        if collection not in collections:
                            collections.append(collection)
                    continue
                modified = properties.get("{DAV:}getlastmodified")
                size = properties.get("{DAV:}getcontentlength")
                modified = modified.text if modified is not None else None
                raw_size = size.text if size is not None else None
                size = int(raw_size) if raw_size and re.fullmatch(r"[0-9]+", raw_size) else None
                names[name] = (modified, size) if include_size else modified
        return names

    def directory_members(self, *, temporary=False, include_size=False):
        return {
            name: details for name, details in self.member_snapshot(include_size=include_size).items()
            if remote_name_valid(name, temporary=temporary) and (not temporary or ".upload-" in name)
        }

    def cleanup_uploads(self, members=None):
        try:
            if members is None:
                members = self.directory_members(temporary=True)
            for name, modified in list(members.items()):
                if ".upload-" not in name:
                    continue
                try:
                    last_modified = parsedate_to_datetime(modified)
                    expired = last_modified.tzinfo is not None and time.time() - last_modified.timestamp() > 7 * 86400
                except (ValueError, TypeError, OverflowError, AttributeError):
                    continue
                if expired:
                    self.small_request("DELETE", name)
                    members.pop(name, None)
        except (OSError, ValueError, ET.ParseError, http.client.HTTPException):
            print("WebDAV 临时对象清理未完成，下次上传会重试。", file=sys.stderr)

    @bounded_webdav_operation
    def remote_digest(self, name):
        for attempt in range(3):
            try:
                connection, response = self.request("GET", name)
                try:
                    digest = hashlib.sha256()
                    while chunk := response.read(CHUNK_SIZE):
                        self.check_deadline()
                        digest.update(chunk)
                    self.require_complete(response)
                except BaseException:
                    self.discard_response(connection, response)
                    raise
                self.finish_response(connection, response)
                return digest.hexdigest()
            except Exception as error:
                if attempt == 2 or not self.retryable(error):
                    raise
                time.sleep(attempt + 1)

    @bounded_webdav_operation
    def upload_atomic(self, remote_name, source, length, expected, content_type):
        temporary = None
        created = False
        position = None if isinstance(source, (bytes, bytearray, memoryview)) else source.tell()
        try:
            for attempt in range(3):
                temporary = remote_name + ".upload-" + uuid.uuid4().hex
                if position is not None:
                    source.seek(position)
                try:
                    connection, response = self.request("PUT", temporary, source, {
                        "Content-Length": str(length), "Content-Type": content_type, "If-None-Match": "*",
                    })
                    created = True
                except Exception as error:
                    if attempt == 2 or not self.retryable(error):
                        raise
                    time.sleep(attempt + 1)
                    continue
                try:
                    response.read(4096)
                except BaseException as error:
                    self.discard_response(connection, response)
                    if not self.retryable(error):
                        raise
                else:
                    self.finish_response(connection, response)
                break
            if self.remote_digest(temporary) != expected:
                raise ValueError("WebDAV 上传后回读 SHA256 不匹配，本地密文已保留")
            destination = self.backup_url() + urllib.parse.quote(remote_name, safe="/")
            for attempt in range(3):
                try:
                    self.small_request("MOVE", temporary, headers={"Destination": destination, "Overwrite": "F"})
                except WebDAVStatusError as error:
                    if error.status == 412:
                        if self.remote_digest(remote_name) != expected:
                            raise
                        break
                    if not self.retryable(error):
                        raise
                    move_error = error
                except Exception as error:
                    if not self.retryable(error):
                        raise
                    move_error = error
                else:
                    if self.remote_digest(remote_name) != expected:
                        raise ValueError("WebDAV 发布后的文件核验失败")
                    break
                try:
                    existing = self.remote_digest(remote_name)
                except WebDAVStatusError as error:
                    if error.status != 404:
                        raise
                else:
                    if existing != expected:
                        raise ValueError("WebDAV 发布后的文件核验失败")
                    break
                if attempt == 2:
                    raise move_error
                if self.remote_digest(temporary) != expected:
                    raise ValueError("WebDAV 上传后回读 SHA256 不匹配，本地密文已保留")
                time.sleep(attempt + 1)
        finally:
            if created:
                try:
                    self.small_request("DELETE", temporary)
                except (OSError, ValueError, http.client.HTTPException):
                    pass

    def upload_file(self, path, expected):
        return self.upload_file_as(path, path.name, expected)

    def upload_file_as(self, path, remote_name, expected):
        with Path(path).open("rb") as source:
            self.upload_atomic(remote_name, source, os.fstat(source.fileno()).st_size, expected, "application/octet-stream")

    def upload_bytes(self, remote_name, content):
        self.upload_atomic(remote_name, content, len(content), hashlib.sha256(content).hexdigest(), "text/plain")

    @bounded_webdav_operation
    def download_file(self, name, target, expected, min_free_mb):
        reserve_bytes = int(min_free_mb) * 1024 * 1024
        if reserve_bytes < 0:
            raise ValueError("恢复空间阈值无效")
        for attempt in range(3):
            created = False
            try:
                connection, response = self.request("GET", name)
                try:
                    length = response.getheader("Content-Length")
                    if length is not None and not re.fullmatch(r"[0-9]+", length):
                        raise ValueError("WebDAV 文件大小无效")
                    expected_length = int(length) if length is not None else None
                    if (expected_length or 0) + reserve_bytes > shutil.disk_usage(target.parent).free:
                        raise ValueError("WebDAV 下载目录空间不足")
                    with target.open("xb") as output:
                        created = True
                        os.chmod(target, 0o600)
                        digest, downloaded = hashlib.sha256(), 0
                        while chunk := response.read(CHUNK_SIZE):
                            self.check_deadline()
                            downloaded += len(chunk)
                            remaining = max(0, expected_length - downloaded) if expected_length is not None else 0
                            if len(chunk) + remaining + reserve_bytes > shutil.disk_usage(target.parent).free:
                                raise ValueError("WebDAV 下载期间剩余空间不足")
                            output.write(chunk)
                            digest.update(chunk)
                        self.require_complete(response)
                        output.flush()
                        os.fsync(output.fileno())
                    if expected_length is not None and downloaded != expected_length:
                        raise ValueError("WebDAV 下载长度与 Content-Length 不符")
                    if digest.hexdigest() != expected:
                        raise ValueError("WebDAV 下载 SHA256 不匹配")
                except BaseException:
                    self.discard_response(connection, response)
                    raise
                self.finish_response(connection, response)
                return
            except BaseException as error:
                if created:
                    target.unlink(missing_ok=True)
                if attempt == 2 or not self.retryable(error):
                    raise
                time.sleep(attempt + 1)
