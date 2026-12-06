#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT
source "$ROOT/scripts/manager-ui.sh"
source "$ROOT/scripts/manager-backup.sh"
source "$ROOT/scripts/manager-systemd.sh"
source "$ROOT/scripts/manager-restore.sh"
source "$ROOT/scripts/manager-config.sh"

RED='' GREEN='' YELLOW='' BLUE='' NC=''
BACKUP_TARGET=github
GITHUB_REPO=git@github.com:fixture/backups.git
vw_perf_user_wait_begin() { return 0; }
vw_perf_user_wait_end() { return 0; }
load_config() { return 0; }
pause() { return 0; }
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

selected=unchanged
read_choice selected test github github webdav <<< $'misspelled\nWEBDAV' > "$TMP/output" 2>&1
[[ "$selected" == webdav ]] || fail 'invalid choice did not retry or normalize the next valid answer'
number=unchanged
read_validated number test 30 input_decimal_range invalid 1 95 <<< $'wrong\n96\n08\n40' > "$TMP/output" 2>&1
[[ "$number" == 40 ]] || fail 'invalid numeric value did not retry in place'
for answer in 0 00 q Q; do
  selected=preserved
  status=0
  read_choice selected test github github webdav <<< "$answer" > "$TMP/output" 2>&1 || status=$?
  [[ "$status" == 2 && "$selected" == preserved ]] || fail 'cancellation changed a previously accepted value'
done
selected=preserved
status=0
read_choice selected test github github webdav </dev/null > "$TMP/output" 2>&1 || status=$?
[[ "$status" == 2 && "$selected" == preserved ]] || fail 'choice EOF did not exit without changing state'
if value=$(read_default test dangerous-default </dev/null); then fail 'EOF silently accepted a default'; fi
[[ -z "$value" ]] || fail 'EOF emitted the default value'
if confirm_yes_upper test <<< 0 > "$TMP/output" 2>&1; then fail '0 confirmed a destructive action'; fi
secret=preserved
status=0
read_secret secret test <<< 0 > "$TMP/output" 2>&1 || status=$?
[[ "$status" == 2 && "$secret" == preserved ]] || fail 'hidden credential input did not support 0 cancellation'
echo 'PASS: shared prompts retry invalid values and handle 0, q and EOF without mutations'

python3() { return 3; }
STORAGE_TOOL=unused
accept_backup_signature fixture <<< $'incorrect\nUNSIGNED' > "$TMP/output" 2>&1 || fail 'unsigned confirmation did not retry after invalid input'
[[ "$ALLOW_UNSIGNED" == 1 ]] || fail 'unsigned retry did not set the one-run authorization'
status=0
accept_backup_signature fixture <<< 0 > "$TMP/output" 2>&1 || status=$?
[[ "$status" == 2 && "$ALLOW_UNSIGNED" == 0 ]] || fail 'unsigned confirmation 0 did not cancel safely'
unset -f python3
echo 'PASS: unsigned backup confirmation retries in place and supports 0 cancellation'

python3() {
  if [[ "$2" == verify-signature ]]; then return "${fixture_signature_status:-4}"; fi
  if [[ "$2" == verify-signature-candidate ]]; then
    local candidate
    candidate=$(cat)
    if [[ "$candidate" == valid-key || "$candidate" == 'vbm-backup ssh-ed25519 AAAATEST' ]]; then printf 'SHA256:trusted-fingerprint\n'; return 0; fi
    return 1
  fi
  if [[ "$4" == trust-signature-candidate ]]; then cat > "$TMP/trusted-key"; return "${fixture_trust_status:-0}"; fi
  return 1
}
status=0
accept_backup_signature fixture <<< $'invalid-key\nvalid-key\nyes' > "$TMP/output" 2>&1 || status=$?
[[ "$status" == 0 && "$VW_TRUSTED_SIGNER" == valid-key ]] || fail 'valid candidate signer was not accepted for this operation'
grep -Fq 'SHA256:trusted-fingerprint' "$TMP/output" || fail 'candidate fingerprint was not shown for out-of-band confirmation'
grep -Fq '加入 allowed_signers' "$TMP/output" || fail 'candidate trust was not described as persistent'
[[ "$(cat "$TMP/trusted-key")" == valid-key ]] || fail 'confirmed candidate was not persisted'
rm "$TMP/trusted-key"
status=0
accept_backup_signature fixture <<< $'valid-key\nno\n0' > "$TMP/output" 2>&1 || status=$?
[[ "$status" == 2 && -z "$VW_TRUSTED_SIGNER" ]] || fail 'declining signer trust did not return to candidate entry and allow cancellation'
[[ ! -e "$TMP/trusted-key" ]] || fail 'declined candidate was persisted'
status=0
accept_backup_signature fixture <<< 0 > "$TMP/output" 2>&1 || status=$?
[[ "$status" == 2 && -z "$VW_TRUSTED_SIGNER" ]] || fail 'candidate signer 0 did not cancel without trusting it'
status=0
accept_backup_signature fixture <<< $'valid-key\n0' > "$TMP/output" 2>&1 || status=$?
[[ "$status" == 2 && -z "$VW_TRUSTED_SIGNER" ]] || fail 'candidate confirmation 0 did not cancel without trusting it'
status=0
fixture_signature_status=1 accept_backup_signature fixture <<< $'valid-key\nyes' > "$TMP/output" 2>&1 || status=$?
[[ "$status" == 1 && -z "$VW_TRUSTED_SIGNER" && "$ALLOW_UNSIGNED" == 0 ]] || fail 'damaged signature allowed temporary trust or an unsigned override'
status=0
fixture_trust_status=1 accept_backup_signature fixture <<< $'valid-key\nyes' > "$TMP/output" 2>&1 || status=$?
[[ "$status" == 1 && -z "$VW_TRUSTED_SIGNER" ]] || fail 'trust write failure was ignored'
unset -f python3
echo 'PASS: candidate signer is persisted only after verification and confirmation; write failure stops the operation'

run_backup_now() { printf '%s\n' "$1" >> "$TMP/calls"; }
manual_backup_menu <<< $'wrong\nwebdav' > "$TMP/output" 2>&1
[[ "$(cat "$TMP/calls")" == webdav ]] || fail 'manual backup discarded an invalid target instead of retrying'
rm -f "$TMP/calls"
manual_backup_menu <<< both > "$TMP/output" 2>&1
[[ "$(cat "$TMP/calls")" == both ]] || fail 'manual backup did not accept both targets'
rm -f "$TMP/calls"
manual_backup_menu <<< 0 > "$TMP/output" 2>&1 || true
[[ ! -e "$TMP/calls" ]] || fail '0 started a backup'
manage_local_backups() { printf 'local-history\n' >> "$TMP/calls"; }
manage_backup_history <<< $'wrong\n2' > "$TMP/output" 2>&1
[[ "$(cat "$TMP/calls")" == local-history ]] || fail 'history source did not retry in the same step'
rm -f "$TMP/calls"
manage_backup_history <<< 0 > "$TMP/output" 2>&1 || true
[[ ! -e "$TMP/calls" ]] || fail '0 entered history management'
echo 'PASS: manual backup and history menus retry inputs and return on 0 before executing actions'

printf '%s\n' first.tar.gz.age second.tar.gz.age > "$TMP/listing"
choose_backup_name "$TMP/listing" <<< $'wrong\n3\n2' > "$TMP/output" 2>&1
[[ "$SELECTED_NAME" == second.tar.gz.age ]] || fail 'backup selection did not retain its list after invalid numbers'
status=0
choose_backup_name "$TMP/listing" <<< 0 > "$TMP/output" 2>&1 || status=$?
[[ "$status" == 2 ]] || fail 'backup selection 0 did not cancel'
status=0
choose_backup_name "$TMP/listing" </dev/null > "$TMP/output" 2>&1 || status=$?
[[ "$status" == 2 ]] || fail 'backup selection EOF did not cancel'
echo 'PASS: restore backup selection retries against the same list and supports 0 and EOF'

AGE_RECIPIENT=age1newrecipient
printf 'historical-private-key-fixture\n' > "$TMP/historical-key"
age-keygen() {
  [[ "$1" == -y && "$2" == "$TMP/historical-key" ]] || return 1
  printf 'age1historicalrecipient\n'
}
read_matching_age_identity identity test '' <<< $'missing-private-key\n'"$TMP/historical-key" > "$TMP/output" 2>&1
[[ "$identity" == "$TMP/historical-key" ]] || fail 'historical backup key was rejected after the current recipient changed'
echo 'PASS: historical backup private keys remain selectable after rotating the configured encryption recipient'

vw_update_config_values() { printf '%s\n' "$@" > "$TMP/policy-values"; }
configure_backup_policy <<< $'bad\n40\n96\n80\n99\n1024\n11\n4\n601\n8\ngithub\nwebdav\ninvalid\nstop\nbad\noff\n10000\n8' > "$TMP/output" 2>&1
for assignment in RETENTION_DAYS=40 MAX_FILE_MIB=80 MIN_FREE_MB=1024 GIT_PUSH_RETRIES=4 GIT_RETRY_DELAY=8 SECONDARY_TARGET=webdav SNAPSHOT_MODE=stop WEBDAV_RETENTION_DAYS=0 WEBDAV_MIN_KEEP=8; do
  grep -Fxq "$assignment" "$TMP/policy-values" || fail "policy input retries lost $assignment"
done
rm -f "$TMP/policy-values"
configure_backup_policy <<< 0 > "$TMP/output" 2>&1 || true
[[ ! -e "$TMP/policy-values" ]] || fail '0 saved a partially entered policy'
configure_backup_policy </dev/null > "$TMP/output" 2>&1 || true
[[ ! -e "$TMP/policy-values" ]] || fail 'EOF saved a policy using defaults'
echo 'PASS: policy fields retry independently, preserve earlier values and use off to disable WebDAV retention'
