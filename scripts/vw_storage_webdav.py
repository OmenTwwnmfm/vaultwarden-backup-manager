from datetime import datetime, timezone
from email.utils import parsedate_to_datetime
from pathlib import Path
import base64
import hashlib
import http.client
import os
import re
import shutil
import ssl
import subprocess
import sys
import tempfile
import time
import urllib.parse
import uuid
import xml.etree.ElementTree as ET
from vw_storage_integrity import checksum_value, file_digest, verify_local
from vw_storage_layout import archive_leaf, archive_name_for_local_path, group_name, local_keep_paths, member_leaf, members_for, regular_file, remote_group_path, remote_keep_names, remote_members_for, remote_name_valid, resolve_remote_archive, resolve_remote_group
from vw_storage_retention import prune_local, queued
from vw_storage_signing import check_payload_signature, trusted_file
from vw_storage_types import CHUNK_SIZE, MANIFEST_LIMIT, SIGNING_DIRECTORY, WebDAVStatusError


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

    def directory_members(self, *, temporary=False, include_size=False):
        properties = b"<d:resourcetype/><d:getlastmodified/>"
        if include_size:
            properties += b"<d:getcontentlength/>"
        body = b'<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop>' + properties + b"</d:prop></d:propfind>"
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
                size = None
                for propstat in entry.findall("{DAV:}propstat"):
                    status_text = propstat.findtext("{DAV:}status", "")
                    resource = propstat.find("{DAV:}prop/{DAV:}resourcetype")
                    if " 200 " in status_text and resource is not None:
                        resource_type = resource
                        properties = propstat.find("{DAV:}prop")
                        modified = properties.findtext("{DAV:}getlastmodified")
                        raw_size = properties.findtext("{DAV:}getcontentlength")
                        if raw_size is not None and raw_size.isdecimal():
                            size = int(raw_size)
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
                names[name] = (modified, size) if include_size else modified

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

    def list_details(self):
        details = self.directory_members(include_size=True)
        names = set(details)
        candidates = {}
        for remote_name in names:
            raw_leaf = remote_name.rsplit("/", 1)[-1]
            if raw_leaf.endswith(".keep"):
                continue
            leaf = member_leaf(raw_leaf)
            if leaf.endswith(".manifest.json.age"):
                archive = leaf.removesuffix(".manifest.json.age") + ".tar.gz.age"
            elif leaf.endswith(".tar.gz.age"):
                archive = leaf
            else:
                continue
            try:
                canonical = archive_leaf(archive)
            except ValueError:
                continue
            group = remote_name.rpartition("/")[0]
            if group and group != group_name(canonical):
                continue
            candidates.setdefault(canonical, set()).add(group)

        rows = []
        for canonical in sorted(candidates, key=lambda value: re.search(r"\d{8}-\d{6}", value)[0], reverse=True):
            group = group_name(canonical)
            grouped_archive = group + "/" + canonical
            if grouped_archive in names:
                remote_archive = grouped_archive
            elif canonical in names:
                remote_archive = canonical
            elif group in candidates[canonical] or any(name.startswith(group + "/") for name in names):
                remote_archive = grouped_archive
            else:
                remote_archive = canonical
            members = remote_members_for(remote_archive)
            present = [member for member in members if member in details]
            sizes = [details[member][1] for member in present]
            total_size = "?" if any(size is None for size in sizes) else str(sum(sizes))
            protection = "已保护" if any(marker in names for marker in remote_keep_names(remote_archive)) else "可删除"
            state = "可校验" if all(member in details for member in members[:2]) else "配套缺失"
            kind = "恢复前快照" if canonical.startswith("pre-restore-") else "常规备份"
            rows.append((canonical, total_size, len(present), kind, protection, state))
        return rows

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
                self.small_request("MKCOL", remote_prefix)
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
