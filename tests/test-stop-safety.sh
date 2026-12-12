#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/data"
printf 'db' > "$TMP/data/db.sqlite3"
printf 'restarting\n' > "$TMP/state"
printf '1\n' > "$TMP/count"

cat > "$TMP/bin/docker" <<'FAKEDOCKER'
#!/usr/bin/env bash
set -Eeuo pipefail
case "${1:-}" in
  ps)
    count=$(cat "$VW_TEST_COUNT")
    for ((index=1; index<=count; index++)); do printf 'id%s\n' "$index"; done
    [[ "${VW_TEST_PS_FAIL:-0}" == 0 ]]
    ;;
  inspect)
    if [[ "${2:-}" == --type ]]; then
      if [[ "${VW_TEST_INSPECT_MODE:-}" == disappear && $# -gt 5 ]]; then exit 1; fi
      if [[ "${VW_TEST_INSPECT_MODE:-}" == disappear && "${5:-}" == id2 ]]; then exit 1; fi
      if [[ "${VW_TEST_INSPECT_MODE:-}" == malformed ]]; then printf '[{'; exit 0; fi
      python3 - "${@:5}" <<'PY'
import json
import os
from pathlib import Path
import sys

print(json.dumps([{
    "Id": "wrong" if os.environ.get("VW_TEST_INSPECT_MODE") == "identity" else identifier,
    "Name": "/container" + identifier.removeprefix("id"),
    "Config": {"Image": "vaultwarden/server:test"},
    "State": {"Status": Path(os.environ["VW_TEST_STATE"]).read_text().strip(),
              "Health": {"Status": "healthy"}},
    "Mounts": json.loads(os.environ["VW_TEST_MOUNTS"]),
} for identifier in sys.argv[1:]]))
PY
      exit
    fi
    if [[ "${2:-}" == -f ]]; then
      format="$3"; container="$4"
    else
      container="$2"; format="$4"
    fi
    case "$format" in
      *'.Name'*) printf '/container%s\n' "${container#id}" ;;
      *'.Config.Image'*) printf 'vaultwarden/server:test\n' ;;
      *'.State.Status'*) cat "$VW_TEST_STATE" ;;
      *'.State.Health'*) printf 'healthy\n' ;;
      *'json .Mounts'*) printf '%s\n' "$VW_TEST_MOUNTS" ;;
      *'.Mounts'*) printf '%s\n' "$VW_TEST_DATA" ;;
      *) echo "unexpected inspect template: $format" >&2; exit 2 ;;
    esac
    ;;
  stop)
    printf 'exited\n' > "$VW_TEST_STATE"
    ;;
  unpause)
    printf 'running\n' > "$VW_TEST_STATE"
    ;;
  *) echo "unexpected docker command: $*" >&2; exit 2 ;;
esac
FAKEDOCKER
chmod +x "$TMP/bin/docker"
PATH="$TMP/bin:$PATH"
export PATH
export VW_TEST_STATE="$TMP/state" VW_TEST_COUNT="$TMP/count" VW_TEST_DATA="$TMP/data"
export VW_TEST_MOUNTS="[{\"Type\":\"bind\",\"Source\":\"$TMP/data\",\"Destination\":\"/data\"}]"
# shellcheck disable=SC1091
source "$ROOT/scripts/vw-common.sh"

vw_ensure_target_stopped old-container "$TMP/data" 1
[[ "$VW_DETECTED_CONTAINER" == container1 ]]
[[ "$VW_DETECTED_STATUS" == exited ]]
[[ "$VW_CONTAINER_STOPPED_BY_HELPER" == 1 ]]

printf 'paused\n' > "$VW_TEST_STATE"
vw_ensure_target_stopped container1 "$TMP/data" 1
[[ "$(cat "$VW_TEST_STATE")" == exited ]]

printf 'running\n' > "$VW_TEST_STATE"
nested_mounts="${VW_TEST_MOUNTS%]}, {\"Destination\":\"/data/attachments\"}]"
if VW_TEST_MOUNTS="$nested_mounts" vw_ensure_target_stopped container1 "$TMP/data" 1; then
  echo "FAIL: nested mount was accepted" >&2
  exit 1
fi
if VW_TEST_MOUNTS='[]' vw_ensure_target_stopped container1 "$TMP/data" 1; then
  echo "FAIL: missing /data mount was accepted" >&2
  exit 1
fi
[[ "$(cat "$VW_TEST_STATE")" == running && "$VW_CONTAINER_STOPPED_BY_HELPER" == 0 ]]

if VW_TEST_PS_FAIL=1 vw_ensure_target_stopped container1 "$TMP/data" 1; then
  echo 'FAIL: partial docker ps output was accepted by the stop guard' >&2
  exit 1
fi
if VW_TEST_PS_FAIL=1 vw_find_target container1 "$TMP/data" true; then
  echo 'FAIL: partial docker ps output was accepted by discovery' >&2
  exit 1
fi
[[ "$(cat "$VW_TEST_STATE")" == running && "$VW_CONTAINER_STOPPED_BY_HELPER" == 0 ]]

printf 'unknown\n' > "$VW_TEST_STATE"
if vw_ensure_target_stopped container1 "$TMP/data" 1; then
  echo "FAIL: unknown status was accepted" >&2
  exit 1
fi

printf 'exited\n' > "$VW_TEST_STATE"
printf '2\n' > "$VW_TEST_COUNT"
if vw_ensure_target_stopped container1 "$TMP/data" 1; then
  echo "FAIL: ambiguous shared data mount was accepted" >&2
  exit 1
fi

VW_TEST_INSPECT_MODE=disappear vw_find_container_by_data_dir "$TMP/data"
[[ "$VW_DETECTED_CONTAINER" == container1 ]]
for mode in malformed identity; do
  if VW_TEST_INSPECT_MODE="$mode" vw_container_snapshot id1; then
    echo "FAIL: invalid inspect snapshot was accepted: $mode" >&2
    exit 1
  fi
  ((${#VW_CONTAINER_FIELDS[@]} == 0))
done
printf 'running\n' > "$VW_TEST_STATE"
printf '1\n' > "$VW_TEST_COUNT"
vw_find_target container1 "$TMP/data" true
[[ "$VW_DETECTED_STATUS" == running ]]

echo "PASS: stop guard handles restarting/paused states and rejects unknown, ambiguous, or nested mounts"
