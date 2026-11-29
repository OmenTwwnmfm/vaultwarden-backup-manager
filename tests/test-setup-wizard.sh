#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT
source "$ROOT/scripts/vw-common.sh"
source "$ROOT/scripts/manager-ui.sh"
source "$ROOT/scripts/manager-config.sh"
source "$ROOT/scripts/manager-github.sh"

RED='' GREEN='' YELLOW='' BLUE='' NC=''
SCRIPT_DIR="$ROOT/scripts"
CONFIG_FILE="$TMP/backup.conf"
WEBDAV_CONFIG_FILE="$TMP/webdav.json"
BACKUP_SIGNING_DIR="$TMP/signing"
BACKUP_DIR="$TMP/backups"
DATA_DIR="$TMP/data"
DETECTED_DATA_DIR="$DATA_DIR"
GITHUB_SSH_KEY="$TMP/deploy-key"
mkdir -p "$BACKUP_DIR" "$DATA_DIR" "$TMP/keys"
vw_perf_user_wait_begin() { return 0; }
vw_perf_user_wait_end() { return 0; }
[[ "$(uname -s)" == Linux ]] || vw_atomic_replace() { mv -- "$1" "$2"; }

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
fingerprint() { sha256sum -- "$1" | cut -d ' ' -f 1; }

entered=unchanged
wizard_read entered test fallback <<< ''
[[ "$entered" == fallback ]] || fail 'empty input did not preserve the displayed default'
for input in 0 00 q Q; do
  status=0
  wizard_read entered test fallback <<< "$input" >/dev/null 2>&1 || status=$?
  [[ "$status" == 2 ]] || fail 'explicit cancellation was not recognized'
done
status=0
wizard_read entered test fallback </dev/null >/dev/null 2>&1 || status=$?
[[ "$status" == 2 ]] || fail 'EOF was not propagated out of the input helper'
wizard_confirm test <<< $'incorrect\nYeS' >/dev/null 2>&1 || fail 'confirmation did not retry an invalid answer'
if wizard_confirm test <<< no >/dev/null 2>&1; then fail 'no was treated as confirmation'; fi
status=0
wizard_confirm test </dev/null >/dev/null 2>&1 || status=$?
[[ "$status" == 2 ]] || fail 'confirmation EOF did not cancel'

require_docker() { return 0; }
docker() {
  [[ "$1" == ps ]] || return 1
  printf '%s\n' 'first-vaultwarden|vaultwarden/server:test|Up' 'second-bitwarden|vaultwarden/server:test|Up'
}
list_vaultwarden_containers <<< $'wrong\n-1\n999\n2' > "$TMP/containers.log" 2>&1
[[ "$DETECTED_CONTAINER" == second-bitwarden ]] || fail 'invalid container number discarded the selection step'
if list_vaultwarden_containers </dev/null >/dev/null 2>&1; then fail 'container selection accepted EOF'; fi
echo 'PASS: setup input retries preserve defaults and container choice, while EOF and q cancel'

TEST_AGE_FAIL=0
TEST_AGE_PUBLIC=age1fixturepublickey
age-keygen() {
  case "$1" in
    -o)
      [[ ! -e "$2" ]] || return 1
      printf 'NEW-AGE-PRIVATE-FIXTURE\n' > "$2"
      [[ "$TEST_AGE_FAIL" == 0 ]]
      ;;
    -y)
      [[ "$(cat "$2")" == NEW-AGE-PRIVATE-FIXTURE ]] || return 1
      printf '%s\n' "$TEST_AGE_PUBLIC"
      ;;
    *) return 1 ;;
  esac
}
age_identity="$TMP/keys/identity"
printf 'OLD-AGE-PRIVATE-FIXTURE\n' > "$age_identity"
old_age_hash=$(fingerprint "$age_identity")
for answers in no $'yes\nno' $'yes\nyes\nno'; do
  status=0
  wizard_create_age_key "$age_identity" <<< "$answers" > "$TMP/age.log" 2>&1 || status=$?
  [[ "$status" == 2 && "$(fingerprint "$age_identity")" == "$old_age_hash" ]] || fail 'declining an age replacement confirmation changed the existing private key'
done
TEST_AGE_FAIL=1
if wizard_create_age_key "$age_identity" <<< $'yes\nyes\nyes' > "$TMP/age.log" 2>&1; then fail 'age generation failure was accepted'; fi
[[ "$(fingerprint "$age_identity")" == "$old_age_hash" ]] || fail 'failed age generation destroyed the existing key'
TEST_AGE_FAIL=0
wizard_create_age_key "$age_identity" <<< $'yes\nyes\nyes' > "$TMP/age.log" 2>&1
[[ "$(fingerprint "$age_identity")" != "$old_age_hash" && "$AGE_CREATED_RECIPIENT" == "$TEST_AGE_PUBLIC" ]] || fail 'age replacement did not publish the new key'
[[ "$(grep -c '3 次确认' "$TMP/age.log")" == 3 ]] || fail 'age replacement did not display three separate existing-key warnings'
for rejected_path in "$DATA_DIR/key" "$CONFIG_FILE" "$SCRIPT_DIR/key" /etc/vbm-test-key; do
  if wizard_create_age_key "$rejected_path" </dev/null >/dev/null 2>&1; then fail 'age key creation accepted a protected location'; fi
done
if [[ -n "$(find "$TMP/keys" -maxdepth 1 -name '.vbm-age.*' -print -quit)" ]]; then fail 'age generation leaked staging directories'; fi
echo 'PASS: age replacement requires three confirmations and preserves the old key on refusal or failure'

real_ssh_keygen=$(command -v ssh-keygen)
TEST_SSH_FAIL=0
ssh-keygen() {
  if [[ "$TEST_SSH_FAIL" == 1 && " $* " == *' -t '* ]]; then return 1; fi
  "$real_ssh_keygen" "$@"
}
ssh_identity="$TMP/keys/github"
github_generate_key "$ssh_identity" > "$TMP/ssh.log" 2>&1
old_ssh_hash=$(fingerprint "$ssh_identity")
old_ssh_public=$(cat "$ssh_identity.pub")
TEST_SSH_FAIL=1
if github_generate_key "$ssh_identity" > "$TMP/ssh.log" 2>&1; then fail 'SSH generation failure was accepted'; fi
[[ "$(fingerprint "$ssh_identity")" == "$old_ssh_hash" && "$(cat "$ssh_identity.pub")" == "$old_ssh_public" ]] || fail 'failed SSH generation damaged the old key pair'
TEST_SSH_FAIL=0
github_generate_key "$ssh_identity" > "$TMP/ssh.log" 2>&1
[[ "$(fingerprint "$ssh_identity")" != "$old_ssh_hash" ]] || fail 'SSH recreation kept the old private key'
[[ "$(ssh-keygen -y -f "$ssh_identity" | cut -d ' ' -f 1-2)" == "$(cut -d ' ' -f 1-2 "$ssh_identity.pub")" ]] || fail 'new SSH public and private keys do not match'
echo 'PASS: SSH rotation validates a real key pair and generation failure leaves the existing pair intact'

make_ssh_command() { return 0; }
docker() { [[ "$1" == ps ]]; }
git init --quiet --bare --initial-branch=main "$TMP/remote.git"
git clone --quiet "$TMP/remote.git" "$TMP/seed"
git -C "$TMP/seed" symbolic-ref HEAD refs/heads/main
git -C "$TMP/seed" config user.name Tester
git -C "$TMP/seed" config user.email test@example.invalid
printf 'new-remote\n' > "$TMP/seed/remote-marker"
git -C "$TMP/seed" add remote-marker
git -C "$TMP/seed" commit --quiet -m 'Seed new repository'
git -C "$TMP/seed" push --quiet origin main
remote_repo=$(git -C "$TMP/seed" remote get-url origin)
git init --quiet --initial-branch=main "$TMP/occupied"
git -C "$TMP/occupied" remote add origin "$TMP/old.git"
old_repo=$(git -C "$TMP/occupied" remote get-url origin)
printf 'keep-local\n' > "$TMP/occupied/local-marker"
status=0
init_or_clone_backup_repo "$remote_repo" main "$TMP/occupied" "$ssh_identity" <<< no > "$TMP/repo.log" 2>&1 || status=$?
[[ "$status" == 2 && "$(cat "$TMP/occupied/local-marker")" == keep-local ]] || fail 'declining an occupied worktree replacement changed local files'
[[ "$(git -C "$TMP/occupied" remote get-url origin)" == "$old_repo" ]] || fail 'declining replacement changed the old origin'
init_or_clone_backup_repo "$remote_repo" main "$TMP/occupied" "$ssh_identity" <<< yes > "$TMP/repo.log" 2>&1
[[ -f "$TMP/occupied/remote-marker" && ! -e "$TMP/occupied/local-marker" ]] || fail 'confirmed worktree replacement did not install the selected repository'
[[ "$(git -C "$TMP/occupied" remote get-url origin)" == "$remote_repo" ]] || fail 'replacement points to the wrong repository'
for rejected_path in /opt /root "$DATA_DIR" "$BACKUP_DIR" "$ROOT" "$TMP/parent/../data"; do
  if github_worktree_path_allowed "$rejected_path" >/dev/null 2>&1; then fail "accepted protected worktree path $rejected_path"; fi
done
git -C "$TMP/remote.git" show refs/heads/main:remote-marker > "$TMP/remote-content"
[[ "$(cat "$TMP/remote-content")" == new-remote ]] || fail 'local replacement altered the remote repository'
echo 'PASS: occupied Git worktrees require confirmation and replacement protects data, backups, source and remote history'

(
  BACKUP_LOCK_FILE="$TMP/setup.lock"
  BACKUP_TARGET=github
  install_dependencies() { printf 'dependencies\n' >> "$TMP/setup-events"; }
  install_helper_scripts() { return 0; }
  configure_backup_signing() { return 0; }
  setup_github_ssh() { [[ "$1" == "$ssh_identity" ]]; }
  write_config() { printf '%s\n' "$@" > "$TMP/setup-saved"; }
  inspect_data_mount() { DETECTED_DATA_DIR="$DATA_DIR"; }
  pause() { return 0; }
  flock() { return 0; }
  docker() {
    [[ "$1" == ps ]] || return 1
    printf '%s\n' 'first-vaultwarden|vaultwarden/server:test|Up' 'second-bitwarden|vaultwarden/server:test|Up'
  }
  age() { [[ "$1" == -r && "$2" == "$TEST_AGE_PUBLIC" ]]; }
  init_or_clone_backup_repo() {
    printf '%s\n' "$1" >> "$TMP/setup-repositories"
    [[ "$(wc -l < "$TMP/setup-repositories")" -gt 1 ]]
  }
  printf '%s\n' incorrect github wrong 2 invalid-url git@github.com:fixture/first.git invalid..branch main \
    "$ssh_identity" "$DATA_DIR" "$TMP/wizard-repo" invalid y not-a-key "$TEST_AGE_PUBLIC" \
    "$DATA_DIR/key" "$age_identity" "$DATA_DIR/backup" "$TMP/wizard-backups" bad 45 100 80 \
    yes 1 invalid-url git@github.com:fixture/second.git yes > "$TMP/setup-input"
  if ! configure_wizard < "$TMP/setup-input" > "$TMP/setup.log" 2>&1; then cat "$TMP/setup.log" >&2; fail 'wizard could not recover from invalid fields or failed repository setup'; fi
  mapfile -t saved < "$TMP/setup-saved"
  [[ "${saved[0]}" == second-bitwarden && "${saved[1]}" == "$DATA_DIR" && "${saved[2]}" == "$TEST_AGE_PUBLIC" ]] || fail 'wizard lost the chosen container, data path or public key'
  [[ "${saved[3]}" == git@github.com:fixture/second.git && "${saved[4]}" == main && "${saved[5]}" == "$ssh_identity" ]] || fail 'wizard did not retain GitHub fields while correcting the URL'
  [[ "${saved[6]}" == "$TMP/wizard-backups" && "${saved[7]}" == "$TMP/wizard-repo" && "${saved[8]}" == 45 && "${saved[9]}" == 80 && "${saved[10]}" == "$age_identity" ]] || fail 'wizard discarded earlier directory or retention inputs'
  [[ "$(cat "$TMP/setup-events")" == dependencies ]] || fail 'failed late steps restarted the whole wizard'
  rm -f "$TMP/setup-saved" "$TMP/setup-repositories"
  printf '%s\n' github 2 git@github.com:fixture/first.git main "$ssh_identity" "$TMP/wizard-repo" \
    y "$TEST_AGE_PUBLIC" "$age_identity" "$TMP/wizard-backups" 45 80 yes 0 > "$TMP/setup-input"
  configure_wizard < "$TMP/setup-input" > "$TMP/setup.log" 2>&1 || true
  [[ ! -e "$TMP/setup-saved" ]] || fail 'wizard saved new configuration after repository failure and cancellation'
)
echo 'PASS: full wizard retains earlier values across field errors and repository retries, and never saves failed setup'

if [[ "$(uname -s)" == Linux ]]; then
  (
    source "$ROOT/scripts/manager-backup.sh"
    STORAGE_TOOL="$ROOT/scripts/vw-storage.py"
    BACKUP_LOCK_FILE="$TMP/webdav-wizard.lock"
    VW_CONFIG_LOCK_FILE="$TMP/config-write.lock"
    install_dependencies() { return 0; }
    install_helper_scripts() { return 0; }
    configure_backup_signing() { return 0; }
    load_config() { BACKUP_TARGET=github; SECONDARY_TARGET=none; }
    inspect_data_mount() { DETECTED_DATA_DIR="$DATA_DIR"; }
    pause() { return 0; }
    docker() {
      [[ "$1" == ps ]] || return 1
      printf '%s\n' 'fixture-vaultwarden|vaultwarden/server:test|Up'
    }
    age() { [[ "$1" == -r && "$2" == "$TEST_AGE_PUBLIC" ]]; }
    if ((EUID != 0)); then
      install() {
        local -a install_arguments=()
        while (($#)); do
          case "$1" in -o|-g) shift 2 ;; *) install_arguments+=("$1"); shift ;; esac
        done
        command install "${install_arguments[@]}"
      }
    fi
    real_python=$(command -v python3)
    python3() {
      if [[ "${1:-}" == "$STORAGE_TOOL" && "${2:-}" == --config && "${4:-}" == configure ]]; then
        local fixture_url fixture_user fixture_secret
        IFS= read -r -d '' fixture_url || return 1
        IFS= read -r -d '' fixture_user || return 1
        IFS= read -r -d '' fixture_secret || return 1
        [[ "$fixture_url" == https://example.invalid/backups/ && "$fixture_user" == fixture-user && "$fixture_secret" == fixture-password ]] || return 1
        [[ "$3" != "$WEBDAV_CONFIG_FILE" && "$(stat -c '%a' -- "$(dirname -- "$3")")" == 700 ]] || return 1
        printf '%s\n' "$3" >> "$TMP/webdav-staged-paths"
        printf 'new webdav fixture\n' > "$3"
        chmod 600 "$3"
      else
        "$real_python" "$@"
      fi
    }
    reset_webdav_originals() {
      printf 'old backup fixture\n' > "$CONFIG_FILE"
      printf 'old webdav fixture\n' > "$WEBDAV_CONFIG_FILE"
      chmod 600 "$CONFIG_FILE" "$WEBDAV_CONFIG_FILE"
    }
    assert_webdav_staging_clean() {
      [[ -z "$(find "$TMP" -maxdepth 1 -type d -name '.vbm-wizard-*' -print -quit)" ]] || fail 'wizard leaked a private staging directory'
    }
    write_webdav_input() {
      printf '%s\n' webdav https://example.invalid/backups/ fixture-user fixture-password \
        y "$TEST_AGE_PUBLIC" "$age_identity" "$TMP/webdav-wizard-backups" 30 90
    }
    for existing in present absent; do
      for decision in 0 no EOF; do
        reset_webdav_originals
        [[ "$existing" == present ]] || rm -f -- "$CONFIG_FILE" "$WEBDAV_CONFIG_FILE"
        write_webdav_input > "$TMP/webdav-input"
        [[ "$decision" == EOF ]] || printf '%s\n' "$decision" >> "$TMP/webdav-input"
        if configure_wizard < "$TMP/webdav-input" > "$TMP/webdav-wizard.log" 2>&1; then fail 'cancelled WebDAV wizard reported success'; fi
        if [[ "$existing" == present ]]; then
          [[ "$(cat "$CONFIG_FILE")" == 'old backup fixture' && "$(cat "$WEBDAV_CONFIG_FILE")" == 'old webdav fixture' ]] || fail 'late cancellation changed original configurations'
        else
          [[ ! -e "$CONFIG_FILE" && ! -e "$WEBDAV_CONFIG_FILE" ]] || fail 'late cancellation created a configuration file'
        fi
        assert_webdav_staging_clean
      done
    done
    reset_webdav_originals
    printf '%s\n' webdav https://example.invalid/backups/ fixture-user fixture-password 0 > "$TMP/webdav-input"
    configure_wizard < "$TMP/webdav-input" > "$TMP/webdav-wizard.log" 2>&1 || true
    [[ "$(cat "$WEBDAV_CONFIG_FILE")" == 'old webdav fixture' ]] || fail 'cancellation at age input published credentials'
    assert_webdav_staging_clean
    (
      write_config() { return 1; }
      write_webdav_input > "$TMP/webdav-input"
      printf 'yes\n' >> "$TMP/webdav-input"
      if configure_wizard < "$TMP/webdav-input" > "$TMP/webdav-wizard.log" 2>&1; then fail 'failed main staging reported success'; fi
      [[ "$(cat "$CONFIG_FILE")" == 'old backup fixture' && "$(cat "$WEBDAV_CONFIG_FILE")" == 'old webdav fixture' ]] || fail 'failed main staging changed original configurations'
      assert_webdav_staging_clean
    )
    for existing in present absent; do
      reset_webdav_originals
      [[ "$existing" == present ]] || rm -f -- "$CONFIG_FILE" "$WEBDAV_CONFIG_FILE"
      write_webdav_input > "$TMP/webdav-input"
      printf 'yes\n' >> "$TMP/webdav-input"
      if ! configure_wizard < "$TMP/webdav-input" > "$TMP/webdav-wizard.log" 2>&1; then cat "$TMP/webdav-wizard.log" >&2; fail 'confirmed WebDAV configuration could not be saved'; fi
      [[ "$(cat "$WEBDAV_CONFIG_FILE")" == 'new webdav fixture' ]] || fail 'final confirmation did not publish staged credentials'
      grep -Fxq 'BACKUP_TARGET=webdav' "$CONFIG_FILE" || fail 'main configuration did not save the WebDAV target'
      [[ "$(stat -c '%a' -- "$CONFIG_FILE")" == 600 && "$(stat -c '%a' -- "$WEBDAV_CONFIG_FILE")" == 600 ]] || fail 'saved configurations are not private'
      assert_webdav_staging_clean
    done
  )
  echo 'PASS: WebDAV credentials stay staged through cancellation, EOF and write failures; final confirmation saves both private configurations'
fi
