from datetime import datetime, timezone
from pathlib import Path
import hashlib
import http.client
import os
import re
import subprocess
import sys
import tempfile
import time
import urllib.parse
from vw_storage_integrity import checksum_value, file_digest, verify_local
from vw_storage_layout import archive_leaf, archive_name_for_local_path, group_name, local_keep_paths, member_leaf, members_for, regular_file, remote_group_path, remote_keep_names, remote_members_for, remote_name_valid, resolve_remote_archive, resolve_remote_group
from vw_storage_retention import prune_local, queued
from vw_storage_signing import check_payload_signature, trusted_file
from vw_storage_transport import WebDAVTransport, bounded_webdav_operation, response_properties
from vw_storage_types import MANIFEST_LIMIT, SIGNING_DIRECTORY, WebDAVStatusError


class WebDAV(WebDAVTransport):
    @bounded_webdav_operation
    def list_members(self):
        return set(self.directory_members())

    @bounded_webdav_operation
    def list_archives(self, *, manifests=False):
        names = self.list_members()
        suffix = ".manifest.json.age" if manifests else ".tar.gz.age"
        matches = {member_leaf(name) for name in names if name.endswith(suffix) and name + ".sha256" in names}
        return sorted(matches, key=lambda name: re.search(r"\d{8}-\d{6}", name)[0], reverse=True)

    @bounded_webdav_operation
    def list_details(self):
        details = self.directory_members(include_size=True)
        names = set(details)
        candidates = {}
        for remote_name in names:
            if remote_name.endswith(".keep"):
                continue
            leaf = member_leaf(remote_name)
            if leaf.endswith(".manifest.json.age"):
                leaf = leaf.removesuffix(".manifest.json.age") + ".tar.gz.age"
            try:
                canonical = archive_leaf(leaf)
            except ValueError:
                continue
            candidates.setdefault(canonical, set()).add(remote_name.rpartition("/")[0])
        rows = []
        for canonical in sorted(candidates, key=lambda value: re.search(r"\d{8}-\d{6}", value)[0], reverse=True):
            group = group_name(canonical)
            grouped_archive = group + "/" + canonical
            if grouped_archive in names or (canonical not in names and group in candidates[canonical]):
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
        members = remote_members_for(resolve_remote_archive(names, name))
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

    @bounded_webdav_operation
    def prune(self, local_directory, days, minimum, pending=None, *, local_days=None, signing_directory=SIGNING_DIRECTORY):
        if days < 0 or minimum < 1 or (local_days is not None and local_days < 1):
            raise ValueError("WebDAV 保留配置无效")
        if days == 0 and local_days is None:
            return
        local_directory = Path(local_directory)
        names = self.list_members()
        if days == 0:
            if local_days is not None:
                prune_local(local_directory, local_days, replica=lambda path: self.matching_replica(path, names), pending=pending)
            return
        archives = sorted(
            {archive_leaf(name) for name in names
             if name.endswith(".tar.gz.age") and name + ".sha256" in names
             and archive_leaf(name).startswith("vw-")}, reverse=True,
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
        def timestamp(name):
            stamp = re.search(r"\d{8}-\d{6}", name)[0]
            return datetime.strptime(stamp, "%Y%m%d-%H%M%S").replace(tzinfo=timezone.utc).timestamp()
        if timestamp(verified[0]) < cutoff:
            print("WebDAV 清理跳过：没有保留期内的完整可信备份。", file=sys.stderr)
            return
        protected, removed = set(verified), set()
        for name in archives:
            remote_name = resolve_remote_archive(names, name)
            members = remote_members_for(remote_name)
            if name in protected or name >= verified[-1] or queued(pending, name) or any(marker in names for marker in remote_keep_names(remote_name)) or any(os.path.lexists(path) for path in local_keep_paths(local_directory, name)):
                continue
            if timestamp(name) >= cutoff:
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
                    resolve_remote_archive(names, canonical)
                except ValueError:
                    return canonical in removed
                return self.matching_replica(path, names)
            prune_local(local_directory, local_days, replica=replica_check, pending=pending)

    @bounded_webdav_operation
    def upload(self, archive):
        archive = Path(archive)
        verify_local(archive)
        self.ensure_directory()
        snapshot = self.member_snapshot()
        self.cleanup_uploads(snapshot)
        members = members_for(archive.name)
        remote_prefix = group_name(archive.name) + "/"
        existing_names = {name for name in snapshot if remote_name_valid(name)}
        if any(member in existing_names for member in members):
            if any(remote_prefix + member in existing_names for member in members):
                raise ValueError("远端同名备份存在两种布局，拒绝不明确的补传")
            remote_prefix = ""
        else:
            try:
                self.create_directory(remote_prefix)
            except WebDAVStatusError as create_error:
                if create_error.method != "MKCOL" or create_error.status not in (405, 409, 501):
                    raise
        pairs = [(members[0], members[1])]
        manifest, manifest_checksum = (archive.parent / member for member in members[2:4])
        if os.path.lexists(manifest) or os.path.lexists(manifest_checksum):
            if not regular_file(manifest) or not regular_file(manifest_checksum) or manifest_checksum.stat().st_size > 4096:
                raise ValueError("部署清单及校验文件不完整")
            if file_digest(manifest) != checksum_value(manifest_checksum.read_bytes(), manifest.name):
                raise ValueError("部署清单 SHA256 不匹配")
            pairs.insert(0, (members[2], members[3]))
        pending = []
        for encrypted, checksum in pairs:
            signature = checksum + ".sig"
            files = (encrypted, checksum, signature) if os.path.lexists(archive.parent / signature) else (encrypted, checksum)
            for name in files:
                path = archive.parent / name
                if not regular_file(path):
                    raise ValueError("备份组包含非普通文件")
                expected = file_digest(path)
                remote_name = remote_prefix + name
                if remote_name in existing_names:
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

    @bounded_webdav_operation
    def delete_remote(self, name):
        names = self.list_members()
        remote_name = resolve_remote_archive(names, name)
        if any(marker in names for marker in remote_keep_names(remote_name)):
            raise ValueError("该 WebDAV 备份组受 .keep 保护")
        for member in remote_members_for(remote_name):
            try:
                self.small_request("DELETE", member, limit=None, statuses=(200, 204))
            except WebDAVStatusError as error:
                if error.status != 404:
                    raise
        group = remote_group_path(remote_name)
        if group:
            self.remove_empty_group(group)

    def remove_empty_group(self, group):
        expected = urllib.parse.unquote(self.path) + group
        confirmed_collection = False
        for entry in self.propfind(group + "/").findall("{DAV:}response"):
            path = self.response_path(entry, expected + "/")
            if path is None or path.rstrip("/") != expected:
                return
            resource = response_properties(entry).get("{DAV:}resourcetype")
            if resource is None or resource.find("{DAV:}collection") is None:
                return
            confirmed_collection = True
        if confirmed_collection:
            self.small_request("DELETE", group + "/")

    @bounded_webdav_operation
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

    def get_signature(self, name):
        try:
            return self.small_request("GET", name + ".sha256.sig")
        except WebDAVStatusError as error:
            if error.status != 404:
                raise
            return None

    def write_download_members(self, files):
        created = []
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
        return created

    @bounded_webdav_operation
    def download(self, name, directory, min_free_mb=0):
        archive_name = archive_leaf(name)
        remote_archive = resolve_remote_archive(self.list_members(), archive_name)
        directory = Path(directory)
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        if any(directory.iterdir()):
            raise ValueError("WebDAV 下载目录必须为空")
        checksum = self.small_request("GET", remote_archive + ".sha256")
        expected = checksum_value(checksum, archive_name)
        signature = self.get_signature(remote_archive)
        target = directory / archive_name
        self.download_file(remote_archive, target, expected, min_free_mb)
        files = [(directory / (archive_name + ".sha256"), checksum)]
        if signature is not None:
            files.append((directory / (archive_name + ".sha256.sig"), signature))
        created = [target]
        try:
            created.extend(self.write_download_members(files))
            verify_local(target)
        except BaseException:
            for path in created:
                path.unlink(missing_ok=True)
            raise
        return target

    @bounded_webdav_operation
    def download_manifest(self, archive_name, directory):
        archive_name = archive_leaf(archive_name)
        remote_prefix = resolve_remote_group(self.list_members(), archive_name)
        directory = Path(directory)
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        manifest = members_for(archive_name)[2]
        checksum = self.small_request("GET", remote_prefix + manifest + ".sha256")
        expected = checksum_value(checksum, manifest)
        payload = self.small_request("GET", remote_prefix + manifest, limit=MANIFEST_LIMIT)
        if hashlib.sha256(payload).hexdigest() != expected:
            raise ValueError("部署清单 SHA256 不匹配")
        target = directory / manifest
        files = [(target, payload), (directory / (manifest + ".sha256"), checksum)]
        signature = self.get_signature(remote_prefix + manifest)
        if signature is not None:
            files.append((directory / (manifest + ".sha256.sig"), signature))
        self.write_download_members(files)
        return target
