#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d -t vbm-source-signature.XXXXXX)"
trap 'rm -rf -- "$TMP"' EXIT
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_COUNT=0
unset GIT_CONFIG_PARAMETERS
git_version=$(git version | awk '{print $3}')
if [[ "$(printf '%s\n' 2.34.0 "$git_version" | sort -V | head -n 1)" != 2.34.0 ]]; then
  echo 'SKIP: SSH source signatures require Git 2.34 or newer'
  exit 0
fi
source "$ROOT/scripts/vw-maintenance.sh"
warn() { printf '%s\n' "$*" >&2; }
ok() { printf '%s\n' "$*"; }
err() { printf '%s\n' "$*" >&2; }
install_helper_scripts() { printf '%s\n' 'Synced helpers'; }

mkdir "$TMP/trust"
chmod 700 "$TMP/trust"
ssh-keygen -q -t ed25519 -N '' -f "$TMP/maintainer"
ssh-keygen -q -t ed25519 -N '' -f "$TMP/other"
signers="$TMP/trust/allowed_signers"
printf 'OmenTwwnmfm namespaces="git" %s\n' "$(cat "$TMP/maintainer.pub")" > "$signers"
chmod 600 "$signers"
if (( EUID != 0 )); then
  require_project_signers() {
    [[ -f "$1" && ! -L "$1" ]] || { warn '源码签名信任文件缺失'; return 1; }
  }
else
  require_project_signers "$signers"
  chmod 644 "$signers"
  if require_project_signers "$signers"; then exit 1; fi
  chmod 600 "$signers"
  chmod 755 "$TMP/trust"
  if require_project_signers "$signers"; then exit 1; fi
  chmod 700 "$TMP/trust"
fi
git init --quiet --initial-branch=main "$TMP/origin"
git -C "$TMP/origin" config user.name Tester
git -C "$TMP/origin" config user.email test@example.invalid
git -C "$TMP/origin" config gpg.format ssh
git -C "$TMP/origin" config user.signingkey "$TMP/maintainer"
mkdir "$TMP/origin/scripts"
printf 'VERSION="1.7.3"\n' > "$TMP/origin/scripts/vw-manager.sh"
printf '# Fixture changelog\n' > "$TMP/origin/CHANGELOG.md"
printf 'echo "Restarted signed manager"\n' > "$TMP/origin/run.sh"
git -C "$TMP/origin" add .
git -C "$TMP/origin" -c commit.gpgsign=false commit -qm 'Unsigned legacy installation'
base=$(git -C "$TMP/origin" rev-parse HEAD)
git clone -q "$TMP/origin" "$TMP/client"
printf 'VERSION="1.8.0"\n' > "$TMP/origin/scripts/vw-manager.sh"
git -C "$TMP/origin" commit -S -qam 'Signed update'
target=$(git -C "$TMP/origin" rev-parse HEAD)
git -C "$TMP/origin" tag -s -m 'Signed release' v1.8.0
verify_project_update "$TMP/origin" "$target" "$signers" "$base"
verify_project_update "$TMP/origin" "$target" "$signers" "$target"
alternate=$(printf 'Alternate signed legacy descendant\n' | git -C "$TMP/origin" commit-tree -S -p "$base" "$(git -C "$TMP/origin" rev-parse "$target^{tree}")")
if verify_project_update "$TMP/origin" "$alternate" "$signers" "$target"; then exit 1; fi

eval "$(declare -f verify_project_update | sed '1s/verify_project_update/fixture_verify_project_update/')"
verify_project_update() { fixture_verify_project_update "$1" "$2" "$signers" "$base"; }
export VBM_PROJECT_ROOT="$TMP/client"
VERSION=1.7.3
CONFIG_FILE="$TMP/absent-config"
(check_for_project_updates) <<< no > "$TMP/declined" 2>&1
[[ "$(git -C "$TMP/client" rev-parse HEAD)" == "$base" ]]

reject_update() {
  local reason="$1" status=0
  (check_for_project_updates) <<< yes > "$TMP/rejected" 2>&1 || status=$?
  (( status != 0 ))
  grep -Fq "$reason" "$TMP/rejected" || { cat "$TMP/rejected" >&2; return 1; }
  [[ "$(git -C "$TMP/client" rev-parse HEAD)" == "$base" ]]
  ! grep -Fq 'Synced helpers' "$TMP/rejected"
}

mv "$signers" "$TMP/saved-signers"
reject_update '信任文件'
mv "$TMP/saved-signers" "$signers"
git -C "$TMP/origin" -c commit.gpgsign=false commit --allow-empty -qm Unsigned
reject_update '无 SSH 签名'
git -C "$TMP/origin" -c user.signingkey="$TMP/other" commit -S --allow-empty -qm 'Untrusted signer'
foreign=$(git -C "$TMP/origin" rev-parse HEAD)
reject_update '签名者不在源码信任名单'
printf 'OmenTwwnmfm namespaces="git" %s\n' "$(cat "$TMP/other.pub")" > "$signers"
verify_project_update "$TMP/origin" "$foreign"
printf 'OmenTwwnmfm namespaces="git" %s\n' "$(cat "$TMP/maintainer.pub")" > "$signers"
if verify_project_update "$TMP/origin" "$foreign"; then exit 1; fi

git -C "$TMP/origin" cat-file commit "$target" | sed 's/Signed update/Tampered update/' > "$TMP/tampered"
tampered=$(git -C "$TMP/origin" hash-object -t commit -w --stdin < "$TMP/tampered")
git -C "$TMP/origin" update-ref refs/heads/main "$tampered"
reject_update '源码签名损坏'
git -C "$TMP/origin" update-ref refs/heads/main "$target"
git -C "$TMP/origin" tag v1.8.1
reject_update '发布标签无签名'
git -C "$TMP/origin" tag -d v1.8.1 >/dev/null
git -C "$TMP/client" tag -d v1.8.1 >/dev/null
git -C "$TMP/origin" -c user.signingkey="$TMP/other" tag -s -m 'Untrusted release' v1.8.1
reject_update '签名者不在源码信任名单'
git -C "$TMP/origin" tag -d v1.8.1 >/dev/null
git -C "$TMP/client" tag -d v1.8.1 >/dev/null
tree=$(git -C "$TMP/origin" rev-parse "$target^{tree}")
unrelated=$(printf 'Unrelated signed history\n' | git -C "$TMP/origin" commit-tree -S "$tree")
if verify_project_update "$TMP/origin" "$unrelated"; then exit 1; fi
if verify_project_update "$TMP/origin" "$base"; then exit 1; fi
(check_for_project_updates) <<< yes > "$TMP/accepted" 2>&1
[[ "$(git -C "$TMP/client" rev-parse HEAD)" == "$target" ]]
grep -Fxq 'Synced helpers' "$TMP/accepted"
grep -Fxq 'Restarted signed manager' "$TMP/accepted"
echo 'PASS: signed updates and releases, unsigned migration, rejection without merge, and key rotation'
