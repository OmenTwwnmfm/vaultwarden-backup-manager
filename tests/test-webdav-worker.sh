#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/data"
export PYTHONUTF8=1 VW_TEST_ROOT="$TMP"
VW_TEST_REAL_MKTEMP="$(command -v mktemp)"
VW_TEST_REAL_GIT="$(command -v git)"
VW_TEST_REAL_FLOCK="$(command -v flock || true)"
export VW_TEST_REAL_MKTEMP VW_TEST_REAL_GIT VW_TEST_REAL_FLOCK
printf 'test database\n' > "$TMP/data/db.sqlite3"
cat > "$TMP/common.sh" <<'COMMON'
vw_atomic_replace() { mv -- "$1" "$2"; }
vw_require_secure_config() { return 0; }
vw_save_config() { return 0; }
vw_find_target() {
  VW_DETECTED_CONTAINER=test-vaultwarden
  VW_DETECTED_DATA_DIR="$DATA_DIR"
  VW_DETECTED_IMAGE=vaultwarden/server:test
  VW_DETECTED_HEALTH=healthy
}
vw_ensure_target_stopped() {
  VW_CONTAINER_STOPPED_BY_HELPER=1
  printf 'stop\n' >> "$VW_TEST_ROOT/order"
}
vw_wait_healthy() { printf 'healthy\n' >> "$VW_TEST_ROOT/order"; }
vw_perf_init() { VW_PERF_STARTED=0; }
vw_perf_stage_begin() { return 0; }
vw_perf_stage_end() { return 0; }
vw_perf_downtime_begin() { return 0; }
vw_perf_downtime_end() { return 0; }
vw_perf_record_event() { return 0; }
vw_require_free_space() { return 0; }
vw_require_tmpfs_dir() { "$VW_TEST_REAL_MKTEMP" -d "$VW_TEST_ROOT/$1.XXXXXX"; }
vw_paths_overlap() { [[ "$1" == / || "$2" == / || "$1" == "$2" || "$1" == "$2/"* || "$2" == "$1/"* ]]; }
vw_require_single_data_mount() { return 0; }
vw_notify() { printf '%s\n' "$1" >> "$VW_TEST_ROOT/notifications"; }
vw_format_bytes() { printf '%s bytes' "$1"; }
COMMON
sed -n '/^vw_timeout() {/,/^}/p; /^vw_docker() {/,/^}/p; /^vw_data_preflight() {/,/^}/p; /^vw_github_warn_mib() {/,/^}/p' "$ROOT/scripts/vw-common.sh" >> "$TMP/common.sh"
{
  printf '\nif [[ "${VW_TEST_REAL_PERF:-0}" == 1 ]]; then\n'
  sed -n '/^# ---- Performance metrics/,$p' "$ROOT/scripts/vw-common.sh"
  printf '\nfi\n'
} >> "$TMP/common.sh"
cat > "$TMP/upload-gate.sh" <<'GATE'
target="$1"
other=github
[[ "$target" == github ]] && other=webdav
wait_gate_file() {
  local attempt
  for ((attempt = 0; attempt < 500; attempt++)); do
    [[ ! -s "$1" ]] || return 0
    sleep 0.01
  done
  echo "FAIL: upload gate did not receive $1" >&2
  return 1
}
finish_upload_gate() {
  printf '%s end\n' "$target" >> "$VW_TEST_GATE_DIR/events"
  printf 'finished\n' > "$VW_TEST_GATE_DIR/$target.finished"
  printf 'gate %s end\n' "$target"
}
printf '%s begin\n' "$target" >> "$VW_TEST_GATE_DIR/events"
printf 'started\n' > "$VW_TEST_GATE_DIR/$target.started"
printf 'gate %s begin\n' "$target"
wait_gate_file "$VW_TEST_GATE_DIR/$other.started" || exit 1
if [[ "${VW_TEST_CANCEL:-0}" == 1 ]]; then
  VW_TEST_WORK_DIR=$(cat "$VW_TEST_GATE_DIR/worker-directory")
  sleep 30 &
  ordinary=$!
  printf '%s\n' "$ordinary" > "$VW_TEST_GATE_DIR/$target.ordinary"
  trap 'wait "$ordinary" 2>/dev/null || true; [[ -d "$VW_TEST_WORK_DIR" ]] || exit 1; printf "cleaned\n" > "$VW_TEST_GATE_DIR/$target.cleaned"; exit 143' TERM
  vw_timeout 8 bash "$VW_TEST_ROOT/cancel-payload.sh" "$VW_TEST_GATE_DIR/$target.ready"
  exit 1
fi
if [[ "$VW_TEST_FINISH_FIRST" != "$target" ]]; then
  wait_gate_file "$VW_TEST_GATE_DIR/$other.finished" || exit 1
fi
GATE
cat > "$TMP/cancel-payload.sh" <<'PAYLOAD'
#!/usr/bin/env bash
sleep 30 &
child=$!
printf '%s %s\n' "$BASHPID" "$child" > "$1"
wait "$child"
PAYLOAD
cat > "$TMP/bin/git" <<'GIT'
#!/usr/bin/env bash
set -Eeuo pipefail
if [[ -n "${VW_TEST_GATE_DIR:-}" && " $* " == *' push '* ]]; then
  source "$VW_TEST_ROOT/upload-gate.sh" github
  status=0
  if [[ "${VW_TEST_PUSH_FAIL:-0}" == 1 ]]; then
    status=1
  else
    "$VW_TEST_REAL_GIT" "$@" || status=$?
  fi
  finish_upload_gate
  exit "$status"
fi
exec "$VW_TEST_REAL_GIT" "$@"
GIT
cat > "$TMP/bin/docker" <<'DOCKER'
#!/usr/bin/env bash
[[ "$1" == start ]] || exit 1
printf 'start\n' >> "$VW_TEST_ROOT/order"
DOCKER
cat > "$TMP/bin/age" <<'AGE'
#!/usr/bin/env bash
[[ "$1" == -r && "$3" == -o ]] || exit 1
if [[ "$4" == - ]]; then
  printf 'age-encryption.org/v1\n'
  cat
else
  printf 'age-encryption.org/v1\n' > "$4"
  if [[ $# == 5 ]]; then cat "$5" >> "$4"; else cat >> "$4"; fi
fi
AGE
cat > "$TMP/bin/sqlite3" <<'SQLITE'
#!/usr/bin/env bash
if [[ "${3:-}" == '.timeout 10000' ]]; then
  destination="${4#.backup \'}"
  destination="${destination%\'}"
  cp -- "$2" "$destination"
  exit
fi
printf 'ok\n'
SQLITE
cat > "$TMP/bin/flock" <<'FLOCK'
#!/usr/bin/env bash
if [[ "${VW_TEST_REAL_PERF:-0}" == 1 && -n "$VW_TEST_REAL_FLOCK" ]]; then
  exec "$VW_TEST_REAL_FLOCK" "$@"
fi
exit 0
FLOCK
VW_TEST_REAL_PYTHON="$(command -v python || command -v python3)"
export VW_TEST_REAL_PYTHON
cat > "$TMP/bin/python3" <<'PYTHON'
#!/usr/bin/env bash
case "$1" in
  *vw-storage.py)
    case "$2" in
      check-signing|verify-signature) ;;
      sign) printf 'mock signature\n' > "$3.sha256.sig" ;;
      upload)
        [[ -s "$3" && -s "$3.sha256" ]] || exit 1
        printf 'upload\n' >> "$VW_TEST_ROOT/order"
        if [[ -n "${VW_TEST_GATE_DIR:-}" ]]; then
          source "$VW_TEST_ROOT/upload-gate.sh" webdav
          finish_upload_gate
        fi
        [[ "${VW_TEST_UPLOAD_FAIL:-0}" == 0 ]] || exit 1
        ;;
      prune-local|prune-webdav) ;;
      *) exit 1 ;;
    esac
    ;;
  *vw-manifest.py) printf '{}\n' > "$3" ;;
  *) exec "$VW_TEST_REAL_PYTHON" "$@" ;;
esac
PYTHON
cat > "$TMP/bin/mktemp" <<'MKTEMP'
#!/usr/bin/env bash
if [[ "${2:-}" == /var/tmp/vw-backup.* ]]; then
  directory=$("$VW_TEST_REAL_MKTEMP" -d "$VW_TEST_ROOT/work.XXXXXX") || exit 1
  if [[ -n "${VW_TEST_GATE_DIR:-}" ]]; then
    printf '%s\n' "$directory" > "$VW_TEST_GATE_DIR/worker-directory"
  fi
  printf '%s\n' "$directory"
  exit
fi
exec "$VW_TEST_REAL_MKTEMP" "$@"
MKTEMP
chmod +x "$TMP/bin/"*
PATH="$TMP/bin:$PATH"
export PATH
for outcome in success failed online dual both-failed both-success both-scheduled github-failed single-override \
  parallel-success-github parallel-success-webdav parallel-webdav-failed-github parallel-webdav-failed-webdav \
  parallel-github-failed-github parallel-github-failed-webdav; do
  mkdir -p "$TMP/$outcome/backups" "$TMP/$outcome/state"
  : > "$TMP/order"
  {
    printf 'CONTAINER=test-vaultwarden\nAGE_RECIPIENT=age1test\nRETENTION_DAYS=30\nMIN_FREE_MB=0\nBACKUP_TARGET=github\n'
    printf 'DATA_DIR=%q\nBACKUP_DIR=%q\nREPO_DIR=%q\n' "$TMP/data" "$TMP/$outcome/backups" "$TMP/repo"
  } > "$TMP/config"
  export VW_TEST_UPLOAD_FAIL=0 VW_TEST_PUSH_FAIL=0 VW_TEST_GATE_DIR='' VW_TEST_CANCEL=0
  [[ "$outcome" == success ]] || VW_TEST_UPLOAD_FAIL=1
  primary=webdav
  expected_status="$outcome"
  case "$outcome" in
    online)
      printf 'SNAPSHOT_MODE=online\n' >> "$TMP/config"
      VW_TEST_UPLOAD_FAIL=0
      expected_status=success
      ;;
    dual|both-failed|both-success|both-scheduled|github-failed|single-override|parallel-*)
      dual_repo="$TMP/$outcome/git-worktree"
      dual_remote="$TMP/$outcome/remote.git"
      git init --quiet --bare --initial-branch=main "$dual_remote"
      git init --quiet --initial-branch=main "$dual_repo"
      git -C "$dual_repo" config user.name Tester
      git -C "$dual_repo" config user.email test@example.invalid
      git -C "$dual_repo" remote add origin "$dual_remote"
      touch "$TMP/$outcome/deploy-key"
      dual_origin=$(git -C "$dual_repo" remote get-url origin)
      printf 'GITHUB_REPO=%q\nREPO_DIR=%q\nGITHUB_SSH_KEY=%q\nGITHUB_BRANCH=main\nSECONDARY_TARGET=webdav\n' "$dual_origin" "$dual_repo" "$TMP/$outcome/deploy-key" >> "$TMP/config"
      primary=github
      expected_status=success
      if [[ "$outcome" == both-* || "$outcome" == github-failed ]]; then
        primary=both
        expected_status=failed
        case "$outcome" in
          both-success|both-scheduled) VW_TEST_UPLOAD_FAIL=0; expected_status=success ;;
          github-failed)
            VW_TEST_UPLOAD_FAIL=0
            git -C "$dual_repo" remote set-url origin "$TMP/missing-remote.git"
            printf 'GITHUB_REPO=%q\nGIT_PUSH_RETRIES=1\n' "$TMP/missing-remote.git" >> "$TMP/config"
            ;;
        esac
      fi
      if [[ "$outcome" == parallel-* ]]; then
        primary=both
        VW_TEST_UPLOAD_FAIL=0
        VW_TEST_GATE_DIR="$TMP/$outcome/gate"
        export VW_TEST_FINISH_FIRST="${outcome##*-}"
        mkdir -p "$VW_TEST_GATE_DIR"
        printf 'GIT_PUSH_RETRIES=1\n' >> "$TMP/config"
        case "$outcome" in
          parallel-webdav-failed-*) VW_TEST_UPLOAD_FAIL=1; expected_status=failed ;;
          parallel-github-failed-*) VW_TEST_PUSH_FAIL=1; expected_status=failed ;;
        esac
      fi
      ;;
  esac
  arguments=("$primary")
  [[ "$outcome" != dual ]] || arguments=()
  if [[ "$outcome" == both-scheduled ]]; then
    printf 'BACKUP_TARGET=both\nPRIMARY_TARGET=both\nSECONDARY_TARGET=none\n' >> "$TMP/config"
    arguments=()
  fi
  result=0
  VW_CONFIG_FILE="$TMP/config" VW_COMMON_LIB="$TMP/common.sh" \
  VW_MANIFEST_TOOL="$ROOT/scripts/vw-manifest.py" VW_STATE_DIR="$TMP/$outcome/state" \
  VW_LOG_FILE="$TMP/$outcome/log" VW_LOCK_FILE="$TMP/operation.lock" \
  VW_RUN_ID="webdav-$outcome" bash "$ROOT/scripts/vw-backup.sh" "${arguments[@]}" || result=$?
  [[ "$expected_status" != success || "$result" == 0 ]] || { cat "$TMP/$outcome/log"; exit 1; }
  [[ "$expected_status" != failed || "$result" != 0 ]] || exit 1
  grep -Fxq "STATUS=$expected_status" "$TMP/$outcome/state/last-result.env"
  grep -Fxq "BACKUP_TARGET=$primary" "$TMP/$outcome/state/last-result.env"
  grep -Fxq 'SERVICE_RESTORED=true' "$TMP/$outcome/state/last-result.env"
  expected_remote=true
  [[ "$expected_status" == success ]] || expected_remote=false
  grep -Fxq "REMOTE_VERIFIED=$expected_remote" "$TMP/$outcome/state/last-result.env"
  [[ "$(find "$TMP/$outcome/backups" -type f | wc -l)" -eq 6 ]]
  if [[ "$outcome" == online ]]; then
    [[ "$(tr '\n' ' ' < "$TMP/order")" == 'healthy upload ' ]]
  elif [[ "$outcome" == single-override ]]; then
    [[ "$(tr '\n' ' ' < "$TMP/order")" == 'stop start healthy ' ]]
  else
    [[ "$(tr '\n' ' ' < "$TMP/order")" == 'stop start healthy upload ' ]]
  fi
  if [[ "$outcome" == failed || "$outcome" == both-failed || "$outcome" == dual || "$outcome" == parallel-webdav-failed-* ]]; then
    compgen -G "$TMP/$outcome/state/pending/webdav/vw-*.tar.gz.age" >/dev/null
    [[ "$outcome" != parallel-* ]] || grep -Fxq 'REMOTE_VERIFIED_GITHUB=true' "$TMP/$outcome/state/last-result.env"
  elif [[ "$outcome" == github-failed || "$outcome" == parallel-github-failed-* ]]; then
    grep -Fxq 'REMOTE_VERIFIED_GITHUB=false' "$TMP/$outcome/state/last-result.env"
    grep -Fxq 'REMOTE_VERIFIED_WEBDAV=true' "$TMP/$outcome/state/last-result.env"
    compgen -G "$TMP/$outcome/state/pending/github/vw-*.tar.gz.age" >/dev/null
  else
    [[ -z "$(find "$TMP/$outcome/state/pending" -type f -print)" ]]
  fi
  if [[ "$outcome" == dual ]]; then
    grep -Fxq 'REMOTE_VERIFIED_GITHUB=true' "$TMP/dual/state/last-result.env"
    grep -Fxq 'REMOTE_VERIFIED_WEBDAV=false' "$TMP/dual/state/last-result.env"
    [[ "$(git -C "$dual_remote" ls-tree -r --name-only main | wc -l)" -eq 6 ]]
    sleep 1
    : > "$TMP/order"
    VW_TEST_UPLOAD_FAIL=0 VW_CONFIG_FILE="$TMP/config" VW_COMMON_LIB="$TMP/common.sh" \
    VW_MANIFEST_TOOL="$ROOT/scripts/vw-manifest.py" VW_STATE_DIR="$TMP/dual/state" \
    VW_LOG_FILE="$TMP/dual/retry.log" VW_LOCK_FILE="$TMP/operation.lock" \
    VW_RUN_ID=dual-retry bash "$ROOT/scripts/vw-backup.sh" || { cat "$TMP/dual/retry.log"; exit 1; }
    [[ "$(tr '\n' ' ' < "$TMP/order")" == 'stop start healthy upload upload ' ]]
    [[ -z "$(find "$TMP/dual/state/pending" -type f -print)" ]]
  fi
  if [[ "$outcome" == both-success || "$outcome" == both-scheduled || "$outcome" == parallel-success-* ]]; then
    grep -Fxq 'REMOTE_VERIFIED_GITHUB=true' "$TMP/$outcome/state/last-result.env"
    grep -Fxq 'REMOTE_VERIFIED_WEBDAV=true' "$TMP/$outcome/state/last-result.env"
    [[ "$(git -C "$dual_remote" ls-tree -r --name-only main | wc -l)" -eq 6 ]]
    for snapshot in "$TMP/$outcome/backups/"*/*; do
      git -C "$dual_remote" show "main:${snapshot#"$TMP/$outcome/backups/"}" | cmp - "$snapshot"
    done
  fi
  if [[ "$outcome" == parallel-* ]]; then
    python3 - "$VW_TEST_GATE_DIR/events" "$TMP/$outcome/log" "$VW_TEST_FINISH_FIRST" <<'PY'
from pathlib import Path
import sys

events = Path(sys.argv[1]).read_text().splitlines()
first = sys.argv[3]
other = "webdav" if first == "github" else "github"
assert set(events[:2]) == {"github begin", "webdav begin"}, events
assert events[2:] == [first + " end", other + " end"], events
log = Path(sys.argv[2]).read_text()
assert log.index("gate github begin") < log.index("gate github end") < log.index("gate webdav begin") < log.index("gate webdav end"), log
assert not any(line.startswith("[1]") or line.startswith("[2]") for line in log.splitlines()), log
PY
    if [[ "$VW_TEST_PUSH_FAIL" == 0 ]]; then
      [[ "$(git -C "$dual_remote" ls-tree -r --name-only main | wc -l)" -eq 6 ]]
      for snapshot in "$TMP/$outcome/backups/"*/*; do
        git -C "$dual_remote" show "main:${snapshot#"$TMP/$outcome/backups/"}" | cmp - "$snapshot"
      done
    fi
  fi
done
if [[ "$OSTYPE" == linux* ]]; then
  for interrupt in INT TERM HUP; do
    directory="$TMP/cancel-$interrupt"
    mkdir -p "$directory/backups" "$directory/state" "$directory/gate"
    git init --quiet --bare --initial-branch=main "$directory/remote.git"
    git init --quiet --initial-branch=main "$directory/git-worktree"
    git -C "$directory/git-worktree" config user.name Tester
    git -C "$directory/git-worktree" config user.email test@example.invalid
    git -C "$directory/git-worktree" remote add origin "$directory/remote.git"
    touch "$directory/deploy-key"
    {
      printf 'CONTAINER=test-vaultwarden\nAGE_RECIPIENT=age1test\nRETENTION_DAYS=30\nMIN_FREE_MB=0\nBACKUP_TARGET=both\nGITHUB_BRANCH=main\nGIT_PUSH_RETRIES=1\n'
      printf 'DATA_DIR=%q\nBACKUP_DIR=%q\nREPO_DIR=%q\nGITHUB_REPO=%q\nGITHUB_SSH_KEY=%q\n' \
        "$TMP/data" "$directory/backups" "$directory/git-worktree" "$directory/remote.git" "$directory/deploy-key"
    } > "$directory/config"
  done
  python3 - "$ROOT" "$TMP" <<'PY'
import csv
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

root, temporary = map(Path, sys.argv[1:])

def identity(pid):
    try:
        fields = Path(f"/proc/{pid}/stat").read_text().rsplit(") ", 1)[1].split()
        return fields[19], fields[0]
    except (FileNotFoundError, ProcessLookupError):
        return None

def descendants(pid):
    found = {pid: identity(pid)}
    try:
        children = Path(f"/proc/{pid}/task/{pid}/children").read_text().split()
    except (FileNotFoundError, ProcessLookupError):
        return found
    for child in children:
        found.update(descendants(int(child)))
    return found

for name, status in (("INT", 130), ("TERM", 143), ("HUP", 129)):
    work = temporary / ("cancel-" + name)
    gate = work / "gate"
    notifications = temporary / "notifications"
    notifications.write_text("")
    env = os.environ.copy()
    env.update(VW_CONFIG_FILE=str(work / "config"), VW_COMMON_LIB=str(temporary / "common.sh"),
               VW_MANIFEST_TOOL=str(root / "scripts/vw-manifest.py"), VW_STATE_DIR=str(work / "state"),
               VW_LOG_FILE=str(work / "log"), VW_LOCK_FILE=str(work / "operation.lock"),
               VW_PERF_FILE=str(work / "performance.tsv"), VW_PERF_LOCK_FILE=str(work / "performance.lock"),
               VW_RUN_ID="cancel-" + name, VW_TEST_GATE_DIR=str(gate), VW_TEST_CANCEL="1",
               VW_TEST_REAL_PERF="1", VW_TEST_UPLOAD_FAIL="0", VW_TEST_PUSH_FAIL="0")
    owned = {}
    with (work / "runner.log").open("wb") as log:
        process = subprocess.Popen(["bash", str(root / "scripts/vw-backup.sh"), "both"],
                                   env=env, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        owned[process.pid] = identity(process.pid)
        try:
            deadline = time.monotonic() + 15
            while not all((gate / f"{target}.ready").is_file() for target in ("github", "webdav")):
                if process.poll() is not None or time.monotonic() >= deadline:
                    raise AssertionError(f"{name}: uploads not ready\n{(work / 'log').read_text()}")
                time.sleep(0.01)
            owned.update(descendants(process.pid))
            expected_pids = [int(value) for target in ("github", "webdav")
                             for value in (gate / f"{target}.ready").read_text().split()]
            expected_pids += [int((gate / f"{target}.ordinary").read_text()) for target in ("github", "webdav")]
            assert set(expected_pids).issubset(owned), (name, expected_pids, owned)
            worker_directory = Path((gate / "worker-directory").read_text().strip())
            started = time.monotonic()
            os.kill(process.pid, getattr(signal, "SIG" + name))
            actual = process.wait(timeout=2)
            assert actual == status, (name, actual, status, (work / "log").read_text())
            while True:
                alive = [pid for pid, expected in owned.items()
                         if expected and (current := identity(pid)) and current[0] == expected[0] and current[1] != "Z"]
                if not alive or time.monotonic() - started >= 2:
                    break
                time.sleep(0.01)
            assert not alive, (name, alive)
            assert time.monotonic() - started < 2, name
            assert not worker_directory.exists(), worker_directory
            for target in ("github", "webdav"):
                assert (gate / f"{target}.cleaned").is_file(), (name, target, (work / "log").read_text())
                assert len(list((work / "state/pending" / target).glob("vw-*.tar.gz.age"))) == 1, (name, target)
            assert len(list((work / "backups").glob("*/*"))) == 6, name
            result = (work / "state/last-result.env").read_text()
            assert "STATUS=failed\n" in result and "REMOTE_VERIFIED=false\n" in result, result
            assert "REMOTE_VERIFIED_GITHUB=false\n" in result and "REMOTE_VERIFIED_WEBDAV=false\n" in result, result
            assert notifications.read_text().splitlines() == ["failure"], notifications.read_text()
            output = (work / "log").read_text()
            assert output.count("===== Backup finished with exit code ") == 1, output
            assert not any(line.startswith("[1]") or line.startswith("[2]") for line in output.splitlines()), output
            with (work / "performance.tsv").open(newline="") as handle:
                rows = list(csv.DictReader(handle, delimiter="\t"))
            for target_stage in ("github_sync_retention_push_verify", "webdav_upload_readback_verify"):
                stages = [row for row in rows if row["stage"] == target_stage]
                assert len(stages) == 1 and stages[0]["status"] == "interrupted", (name, stages)
            totals = [row for row in rows if row["stage"] == "TOTAL"]
            assert len(totals) == 1 and totals[0]["status"] == "failed", (name, totals)
            print(f"PASS: {name} cancels both uploads and their sessions within 2s, retaining pending snapshots")
        finally:
            owned.update(descendants(process.pid))
            for pid, expected in reversed(list(owned.items())):
                current = identity(pid)
                if expected and current and current[0] == expected[0]:
                    try:
                        os.kill(pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
            process.wait(timeout=1)
PY
fi
echo "PASS: WebDAV worker needs no GitHub credentials, restores service before upload, and retains snapshots on failure"
