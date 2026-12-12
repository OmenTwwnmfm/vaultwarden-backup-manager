#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/state"
cat > "$TMP/bin/flock" <<'FLOCK'
#!/usr/bin/env bash
exit 0
FLOCK
chmod +x "$TMP/bin/flock"
cat > "$TMP/common.sh" <<'COMMON'
vw_atomic_replace() { mv -- "$1" "$2"; }
vw_require_secure_config() { return 0; }
vw_notify() { printf '%s\n' "$1" >> "$VW_TEST_NOTIFICATIONS"; }
COMMON
export PATH="$TMP/bin:$PATH" VW_TEST_NOTIFICATIONS="$TMP/notifications"
for scenario in missing invalid; do
  printf 'STATUS=success\nRUN_ID=previous\n' > "$TMP/state/last-result.env"
  [[ "$scenario" != invalid ]] || printf 'SNAPSHOT_MODE=invalid\n' > "$TMP/config"
  result=0
  VW_CONFIG_FILE="$TMP/config" VW_COMMON_LIB="$TMP/common.sh" VW_STATE_DIR="$TMP/state" \
    VW_LOG_FILE="$TMP/log" VW_LOCK_FILE="$TMP/lock" VW_RUN_ID="$scenario" \
    bash "$ROOT/scripts/vw-backup.sh" both || result=$?
  [[ "$result" != 0 ]]
  grep -Fxq 'STATUS=failed' "$TMP/state/last-result.env"
  grep -Fxq "RUN_ID=$scenario" "$TMP/state/last-result.env"
  grep -Fxq 'BACKUP_TARGET=both' "$TMP/state/last-result.env"
  cmp "$TMP/state/runs/$scenario.env" "$TMP/state/last-result.env"
done
[[ "$(wc -l < "$TMP/notifications")" -eq 2 ]]
echo 'PASS: missing and invalid configs replace stale success with a failed run and notify'

# Compare the actual scanner with the previous GNU commands, including byte names
# and a tree deeper than Python's recursion limit under a small descriptor budget.
python3 - "$ROOT/scripts/vw-common.sh" "$TMP" <<'PY'
import os
from pathlib import Path
import resource
import socket
import subprocess
import sys

common, temporary = sys.argv[1:]
script = 'source "$1"; vw_data_preflight "$2"'

def compare(root, deep=False):
    old = subprocess.check_output([
        "find", str(root), "-mindepth", "1", "(", "-type", "l", "-o", "-type", "b",
        "-o", "-type", "c", "-o", "-type", "p", "-o", "(", "-type", "f", "-links", "+1",
        ")", "-o", "-perm", "/6000", ")", "-print", "-quit",
    ]).rstrip(b"\n")
    actual, total, database, end = subprocess.check_output([
        "bash", "-c", script, "preflight", common, str(root),
    ]).split(b"\0")
    assert end == b"" and old == actual, (old, actual)
    if not old:
        if deep:
            # uutils du can exhaust descriptors on this deliberately deep tree.
            # The ordinary cases above compare exact sizes with installed du.
            assert int(total) >= 1024 * 1024 and int(database) == 8
            return
        expected = int(subprocess.check_output(["du", "-sb", str(root)]).split(b"\t", 1)[0])
        size = int(subprocess.check_output(["stat", "-c", "%s", str(root / "db.sqlite3")]))
        assert int(total) == expected and int(database) == size, (total, expected, database, size)

for kind in ("normal", "symlink", "hardlink", "fifo", "setuid", "setgid", "root-setgid", "root-link", "deep"):
    root = Path(temporary) / ("scanner-" + kind)
    root.mkdir()
    (root / "db.sqlite3").write_bytes(b"database")
    (root / "directory").mkdir()
    (root / ".hidden").write_bytes(b"hidden")
    descriptor = os.open(os.fsencode(root) + b"/member-\xff\n\t", os.O_CREAT | os.O_WRONLY, 0o600)
    os.write(descriptor, b"bytes")
    os.close(descriptor)
    with (root / "sparse").open("wb") as handle:
        handle.seek(1024 * 1024)
        handle.write(b"s")
    endpoint = socket.socket(socket.AF_UNIX)
    endpoint.bind(str(root / "socket"))
    endpoint.close()
    member = root / "special"
    if kind == "symlink":
        member.symlink_to("db.sqlite3")
    elif kind == "hardlink":
        os.link(root / "db.sqlite3", member)
    elif kind == "fifo":
        os.mkfifo(member)
    elif kind == "setuid":
        member.write_bytes(b"x")
        member.chmod(0o4600)
    elif kind == "setgid":
        member.mkdir()
        member.chmod(0o2700)
    elif kind == "root-setgid":
        root.chmod(0o2700)
    elif kind == "root-link":
        link = root.parent / "scanner-linked-root"
        link.symlink_to(root, target_is_directory=True)
        root = link
    elif kind == "deep":
        descriptor = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
        try:
            for _ in range(1050):
                os.mkdir("d", dir_fd=descriptor)
                child = os.open("d", os.O_RDONLY | os.O_DIRECTORY, dir_fd=descriptor)
                os.close(descriptor)
                descriptor = child
        finally:
            os.close(descriptor)
        resource.setrlimit(resource.RLIMIT_NOFILE, (32, resource.getrlimit(resource.RLIMIT_NOFILE)[1]))
    compare(root, deep=kind == "deep")
    if kind == "normal":
        (root / "db.sqlite3").unlink()
        failed = subprocess.run(["bash", "-c", script, "preflight", common, str(root)], capture_output=True)
        assert failed.returncode != 0 and failed.stdout == b"", failed
print("PASS: single-walk preflight preserves GNU filtering and sizes, fails closed, and handles deep trees with 32 descriptors")
PY
