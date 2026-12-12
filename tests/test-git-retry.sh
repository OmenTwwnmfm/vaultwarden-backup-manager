#!/usr/bin/env bash
# shellcheck disable=SC2034 # settings are read by the sourced upload_snapshot function
set -Eeuo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/backup" "$TMP/tmp"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
# Environment-injected Git config overrides repository core.hooksPath, so a
# sandbox can silently bypass the rejection hook. Isolate this local fixture.
unset GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS GIT_CONFIG GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
unset GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR
unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL EMAIL

git init --quiet --bare --initial-branch=main "$TMP/remote.git"
git clone --quiet "$TMP/remote.git" "$TMP/seed"
# git < 2.31 names an empty clone's branch after init.defaultBranch, not the remote HEAD.
git -C "$TMP/seed" symbolic-ref HEAD refs/heads/main
git -C "$TMP/seed" config user.name Tester
git -C "$TMP/seed" config user.email test@example.invalid
printf 'seed\n' > "$TMP/seed/README"
git -C "$TMP/seed" add README
git -C "$TMP/seed" commit --quiet -m 'Initial backup branch'
git -C "$TMP/seed" push --quiet origin main

git clone --quiet "$TMP/remote.git" "$TMP/repo"
git -C "$TMP/repo" config user.useConfigOnly true
git clone --quiet "$TMP/remote.git" "$TMP/side"
git -C "$TMP/side" config user.name Tester
git -C "$TMP/side" config user.email test@example.invalid

archive_name=vw-20261127-120000.tar.gz.age
printf 'encrypted archive\n' > "$TMP/backup/$archive_name"
printf 'checksum\n' > "$TMP/backup/$archive_name.sha256"
printf 'signature\n' > "$TMP/backup/$archive_name.sha256.sig"
printf 'manifest\n' > "$TMP/backup/vw-20261127-120000.manifest.json.age"
printf 'manifest checksum\n' > "$TMP/backup/vw-20261127-120000.manifest.json.age.sha256"
printf 'manifest signature\n' > "$TMP/backup/vw-20261127-120000.manifest.json.age.sha256.sig"
printf 'fake deploy key\n' > "$TMP/key"
: > "$TMP/storage.py"

cat > "$TMP/bin/python3" <<'PYTHON'
#!/usr/bin/env bash
[[ "$1" == "$VW_TEST_STORAGE" && "$2" == verify-signature ]] && exit 0
exec "$VW_TEST_REAL_PYTHON" "$@"
PYTHON
cat > "$TMP/bin/git" <<'GIT'
#!/usr/bin/env bash
if [[ "$1" == -C && "$2" == "${VW_TEST_REPO:-}" ]]; then
  printf '%s\n' "$3" >> "$VW_TEST_COMMANDS"
  if [[ "$3" == fetch && "${VW_TEST_FETCH_FAIL:-0}" == 1 ]]; then
    printf 'injected fetch failure\n' >&2
    exit 1
  fi
  if [[ "$3" == ls-remote && "${VW_TEST_REMOTE_FAIL:-0}" == 1 ]]; then exit 1; fi
fi
if [[ "$1" == -C && "$3" == push && ! -e "$VW_TEST_INJECTED" ]]; then
  touch "$VW_TEST_INJECTED"
  printf 'remote change\n' > "$VW_TEST_SIDE/remote-change.txt"
  "$VW_TEST_REAL_GIT" -C "$VW_TEST_SIDE" add remote-change.txt
  "$VW_TEST_REAL_GIT" -C "$VW_TEST_SIDE" commit -m 'Concurrent remote change' >/dev/null
  "$VW_TEST_REAL_GIT" -C "$VW_TEST_SIDE" push --quiet origin main
  exec "$VW_TEST_REAL_GIT" "$@"
fi
exec "$VW_TEST_REAL_GIT" "$@"
GIT
chmod +x "$TMP/bin/"*

sed -n '/^upload_snapshot() (/,/^)/p' "$ROOT/scripts/vw-backup.sh" > "$TMP/upload-snapshot.sh"
source "$TMP/upload-snapshot.sh"
# shellcheck disable=SC1091
source "$ROOT/scripts/vw-common.sh"

VW_TEST_REAL_GIT="$(command -v git)"
VW_TEST_REAL_PYTHON="$(command -v python3)"
VW_TEST_STORAGE="$TMP/storage.py"
VW_TEST_INJECTED="$TMP/push-was-injected"
VW_TEST_SIDE="$TMP/side"
export VW_TEST_REAL_GIT VW_TEST_REAL_PYTHON VW_TEST_STORAGE VW_TEST_INJECTED VW_TEST_SIDE
export PATH="$TMP/bin:$PATH"

STORAGE_TOOL="$VW_TEST_STORAGE"
REPO_DIR="$TMP/repo"
export VW_TEST_REPO="$REPO_DIR" VW_TEST_COMMANDS="$TMP/git-commands"
GITHUB_REPO="$(git -C "$REPO_DIR" remote get-url origin)"
GITHUB_BRANCH=main
GITHUB_SSH_KEY="$TMP/key"
GIT_PUSH_RETRIES=3
GIT_RETRY_DELAY=0
MIN_FREE_BYTES=0
MAX_FILE_MIB=90
TMP_ROOT="$TMP/tmp"
BACKUP_DIR="$TMP/backup"
vw_require_free_space() { return 0; }

mkdir "$TMP/hooks"
git -C "$REPO_DIR" config core.hooksPath "$TMP/hooks"
printf '#!/bin/sh\nprintf invoked > "%s"\nexit 1\n' "$TMP/hook-invoked" > "$TMP/hooks/pre-commit"
chmod +x "$TMP/hooks/pre-commit"
printf 'unrelated staged change\n' > "$REPO_DIR/other.txt"
git -C "$REPO_DIR" add other.txt
if upload_snapshot github "$BACKUP_DIR/$archive_name"; then exit 1; fi
[[ "$(git -C "$REPO_DIR" diff --cached --name-only)" == other.txt ]]
git -C "$REPO_DIR" reset -q -- other.txt
if upload_snapshot github "$BACKUP_DIR/$archive_name"; then exit 1; fi
[[ -f "$TMP/hook-invoked" ]]
git -C "$REPO_DIR" diff --cached --quiet
cmp "$BACKUP_DIR/$archive_name" "$REPO_DIR/${archive_name%.tar.gz.age}/$archive_name"
[[ ! -e "$VW_TEST_INJECTED" ]]
rm -- "$TMP/hooks/pre-commit"

upload_snapshot github "$BACKUP_DIR/$archive_name"

git -C "$TMP/repo" show-ref --verify --quiet refs/heads/main
history="$(git -C "$TMP/repo" log --oneline --all)"
grep -Fq 'Concurrent remote change' <<<"$history"
git -C "$TMP/remote.git" show refs/heads/main:README >/dev/null
git -C "$TMP/remote.git" show "refs/heads/main:${archive_name%.tar.gz.age}/$archive_name" >/dev/null
git -C "$TMP/remote.git" show refs/heads/main:remote-change.txt >/dev/null
[[ "$(git -C "$TMP/remote.git" log -1 --format='%an|%cn' main)" == 'Vaultwarden Backup|Vaultwarden Backup' ]]
echo 'PASS: rejected commit leaves the index clean, unrelated staging is preserved, and Git identity needs no setup'
echo 'PASS: GitHub push retry refreshes the remote and rebases before retrying'

git -C "$REPO_DIR" mv "${archive_name%.tar.gz.age}/$archive_name" "$archive_name"
for member in "$archive_name.sha256" "$archive_name.sha256.sig" "vw-20261127-120000.manifest.json.age" "vw-20261127-120000.manifest.json.age.sha256" "vw-20261127-120000.manifest.json.age.sha256.sig"; do
  git -C "$REPO_DIR" mv "${archive_name%.tar.gz.age}/$member" "$member"
done
git -C "$REPO_DIR" -c user.name=Tester -c user.email=test@example.invalid commit -qm 'Legacy flat backup fixture'
git -C "$REPO_DIR" push --quiet origin main
upload_snapshot github "$BACKUP_DIR/$archive_name"
[[ -f "$REPO_DIR/$archive_name" && ! -f "$REPO_DIR/${archive_name%.tar.gz.age}/$archive_name" ]]
echo 'PASS: pending legacy upload stays flat and verifies without migration'

: > "$VW_TEST_COMMANDS"
upload_snapshot github "$BACKUP_DIR/$archive_name"
[[ $(grep -c '^fetch$' "$VW_TEST_COMMANDS") == 1 ]]
[[ $(grep -c '^ls-remote$' "$VW_TEST_COMMANDS") == 1 ]]
echo 'PASS: existing branch uses one fetch and retains independent post-push remote verification'

: > "$VW_TEST_COMMANDS"
if VW_TEST_FETCH_FAIL=1 upload_snapshot github "$BACKUP_DIR/$archive_name"; then exit 1; fi
if grep -qx push "$VW_TEST_COMMANDS"; then exit 1; fi
if VW_TEST_FETCH_FAIL=1 VW_TEST_REMOTE_FAIL=1 upload_snapshot github "$BACKUP_DIR/$archive_name"; then exit 1; fi
echo 'PASS: failed fetch and failed branch discovery retain ciphertext and fail closed'

git -C "$TMP/remote.git" update-ref -d refs/heads/main
git -C "$REPO_DIR" show-ref --verify --quiet refs/remotes/origin/main
upload_snapshot github "$BACKUP_DIR/$archive_name"
[[ $(git -C "$TMP/remote.git" rev-parse refs/heads/main) == "$(git -C "$REPO_DIR" rev-parse HEAD)" ]]
echo 'PASS: absent branch with stale tracking state is recreated and independently verified'
