from pathlib import Path
from contextlib import ExitStack
import argparse
import os
import re
import sys
from vw_storage_config import commit_wizard_config, configure_webdav, load_webdav_config
from vw_storage_integrity import file_digest, verify_local, verify_member
from vw_storage_layout import archive_name_for_local_path, local_group_paths, local_member_path, local_sets, members_for, regular_file
from vw_storage_retention import GitReplica, delete_local, prune_github, prune_local, set_local_keep
from vw_storage_signing import check_signing_key, initialize_signing, read_signer_entry, sign_backup, trust_signature_candidate, verify_signature, verify_signature_candidate
from vw_storage_types import DEFAULT_CONFIG, SIGNING_DIRECTORY
from vw_storage_webdav import WebDAV


def main():
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    parser = argparse.ArgumentParser()
    parser.add_argument("--config", default=os.environ.get("VW_WEBDAV_CONFIG_FILE", DEFAULT_CONFIG))
    parser.add_argument("--signing-dir", default=SIGNING_DIRECTORY, type=Path)
    commands = parser.add_subparsers(dest="command", required=True)
    listing = commands.add_parser("local-list")
    listing.add_argument("directory")
    listing.add_argument("--archives", action="store_true")
    listing.add_argument("--manifests", action="store_true")
    local_path = commands.add_parser("local-path")
    local_path.add_argument("directory")
    local_path.add_argument("name")
    deletion = commands.add_parser("local-delete")
    deletion.add_argument("directory")
    deletion.add_argument("name")
    deletion.add_argument("--data-dir", required=True)
    deletion.add_argument("--repo-dir", required=True)
    local_keep = commands.add_parser("local-keep")
    local_keep.add_argument("directory")
    local_keep.add_argument("name")
    local_keep.add_argument("action", choices=("protect", "unprotect"))
    prune = commands.add_parser("prune-local")
    prune.add_argument("directory")
    prune.add_argument("retention_days", type=int)
    replica = prune.add_mutually_exclusive_group()
    replica.add_argument("--replica", type=Path)
    replica.add_argument("--replica-git", nargs=2, metavar=("REPOSITORY", "VERIFIED_COMMIT"))
    replica.add_argument("--webdav", action="store_true")
    prune.add_argument("--pending", type=Path)
    remote_prune = commands.add_parser("prune-webdav")
    remote_prune.add_argument("directory", type=Path)
    remote_prune.add_argument("days", type=int)
    remote_prune.add_argument("minimum", type=int)
    remote_prune.add_argument("--pending", type=Path)
    remote_prune.add_argument("--local-days", type=int)
    github_prune = commands.add_parser("prune-github")
    github_prune.add_argument("directory", type=Path)
    github_prune.add_argument("days", type=int)
    github_prune.add_argument("local_directory", type=Path)
    github_prune.add_argument("--pending", type=Path)
    commands.add_parser("init-signing")
    commands.add_parser("check-signing").add_argument("--deploy-key")
    commands.add_parser("sign").add_argument("path", type=Path)
    commands.add_parser("verify-signature").add_argument("path", type=Path)
    commands.add_parser("verify-signature-candidate").add_argument("path", type=Path)
    trust_candidate = commands.add_parser("trust-signature-candidate")
    trust_candidate.add_argument("path", type=Path)
    verify = commands.add_parser("verify")
    verify.add_argument("archive")
    member_verify = commands.add_parser("verify-member")
    member_verify.add_argument("member")
    commands.add_parser("configure")
    wizard_commit = commands.add_parser("commit-wizard-config")
    wizard_commit.add_argument("staged_config", type=Path)
    wizard_commit.add_argument("config_path", type=Path)
    wizard_commit.add_argument("staged_webdav", type=Path)
    commands.add_parser("location")
    commands.add_parser("list").add_argument("--manifests", action="store_true")
    commands.add_parser("list-details")
    upload = commands.add_parser("upload")
    upload.add_argument("archive")
    remote_delete = commands.add_parser("remote-delete")
    remote_delete.add_argument("name")
    remote_keep = commands.add_parser("remote-keep")
    remote_keep.add_argument("name")
    remote_keep.add_argument("action", choices=("protect", "unprotect"))
    download = commands.add_parser("download")
    download.add_argument("name")
    download.add_argument("directory")
    download.add_argument("--min-free-mb", type=int, default=0)
    manifest_download = commands.add_parser("download-manifest")
    manifest_download.add_argument("archive")
    manifest_download.add_argument("directory")
    args = parser.parse_args()
    if args.command == "local-list":
        for row in local_sets(args.directory):
            if args.manifests:
                manifest = local_member_path(args.directory, row["name"], members_for(row["name"])[2])
                if regular_file(manifest) and regular_file(Path(str(manifest) + ".sha256")):
                    print(manifest.name)
                continue
            if args.archives:
                if row["ready"]:
                    print(row["name"])
            else:
                protection = "已保护" if row["protected"] else "可删除"
                if not all(regular_file(path) for path in local_group_paths(args.directory, row["name"])):
                    protection = "文件类型异常"
                state = "可校验" if row["ready"] else "配套缺失"
                print(f'{row["name"]}\t{row["bytes"]}\t{row["files"]}\t{row["kind"]}\t{protection}\t{state}')
    elif args.command == "local-path":
        canonical = archive_name_for_local_path(Path(args.name))
        if args.name not in members_for(canonical):
            raise ValueError("备份成员名称无效")
        print(local_member_path(args.directory, canonical, args.name))
    elif args.command == "local-delete":
        print(f"已删除 {delete_local(args.directory, args.name, args.data_dir, args.repo_dir)} 个本地文件")
    elif args.command == "local-keep":
        set_local_keep(args.directory, args.name, args.action == "protect")
        print("本地备份组已永久保留" if args.action == "protect" else "本地备份组已取消永久保留")
    elif args.command == "prune-local":
        with ExitStack() as resources:
            replica_check = None
            if args.replica:
                def replica_check(path):
                    replica_path = local_member_path(args.replica, archive_name_for_local_path(path), path.name)
                    return regular_file(replica_path) and file_digest(path) == file_digest(replica_path)
            elif args.replica_git:
                repo, commit = args.replica_git
                if not re.fullmatch(r"[a-f0-9]{40,64}", commit):
                    raise ValueError("Git 副本必须指定已核验的提交")
                replica_check = resources.enter_context(GitReplica(repo, commit))
            elif args.webdav:
                remote = resources.enter_context(WebDAV(load_webdav_config(args.config)))
                remote_names = remote.list_members()
                replica_check = lambda path: remote.matching_replica(path, remote_names)
            removed = prune_local(args.directory, args.retention_days, replica=replica_check, pending=args.pending)
        print(f"已按保留期限清理 {len(removed)} 组本地常规备份")
    elif args.command == "prune-github":
        for name in prune_github(args.directory, args.days, args.local_directory, args.signing_dir, args.pending):
            sys.stdout.write(name + "\0")
    elif args.command == "init-signing":
        initialize_signing(args.signing_dir)
    elif args.command == "check-signing":
        check_signing_key(args.signing_dir, args.deploy_key)
    elif args.command == "sign":
        sign_backup(args.path, args.signing_dir)
    elif args.command == "verify-signature":
        verify_signature(args.path, args.signing_dir)
    elif args.command == "verify-signature-candidate":
        print(verify_signature_candidate(args.path, read_signer_entry()))
    elif args.command == "trust-signature-candidate":
        print(trust_signature_candidate(args.path, args.signing_dir, read_signer_entry()))
    elif args.command == "verify":
        verify_local(Path(args.archive))
    elif args.command == "verify-member":
        verify_member(Path(args.member))
    elif args.command == "commit-wizard-config":
        commit_wizard_config(args.staged_config, args.config_path, args.staged_webdav, args.config)
        print("备份配置与 WebDAV 凭据已一起保存")
    elif args.command == "configure":
        configure_webdav(args.config)
        print("WebDAV 目录读取测试通过，配置已保存")
    else:
        with WebDAV(load_webdav_config(args.config)) as client:
            if args.command == "location":
                print(client.backup_url())
            elif args.command == "list":
                for name in client.list_archives(manifests=args.manifests):
                    print(name)
            elif args.command == "list-details":
                for row in client.list_details():
                    print("\t".join(map(str, row)))
            elif args.command == "upload":
                client.upload(Path(args.archive))
                print("WebDAV 上传与远端回读 SHA256 核验通过")
            elif args.command == "remote-delete":
                client.delete_remote(args.name)
                print("WebDAV 备份组已删除")
            elif args.command == "remote-keep":
                client.set_keep(args.name, args.action == "protect")
                print("WebDAV 备份组已永久保留" if args.action == "protect" else "WebDAV 备份组已取消永久保留")
            elif args.command == "prune-webdav":
                client.prune(args.directory, args.days, args.minimum, args.pending, local_days=args.local_days, signing_directory=args.signing_dir)
            elif args.command == "download":
                print(client.download(args.name, args.directory, args.min_free_mb))
            elif args.command == "download-manifest":
                print(client.download_manifest(args.archive, args.directory))
