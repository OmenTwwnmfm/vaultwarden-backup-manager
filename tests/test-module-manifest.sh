#!/usr/bin/env bash
# The manager sources, installs (menu [22]) and staleness-checks the modules
# listed in MANAGER_MODULES. Every scripts/manager-*.sh must be on that list.
set -Eeuo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
MANAGER="$ROOT/scripts/vw-manager.sh"
line=$(grep -E '^MANAGER_MODULES=\(' "$MANAGER") || { echo "FAIL: MANAGER_MODULES not found" >&2; exit 1; }
eval "$line"
listed=$(printf '%s\n' ${MANAGER_MODULES[@]+"${MANAGER_MODULES[@]}"} | sort)
present=$(find "$ROOT/scripts" -maxdepth 1 -type f -name 'manager-*.sh' -printf '%f\n' | sort)
if [[ "$listed" != "$present" ]]; then
  echo "FAIL: MANAGER_MODULES does not match scripts/manager-*.sh" >&2
  diff <(printf '%s\n' "$listed") <(printf '%s\n' "$present") >&2 || true
  exit 1
fi
grep -Fq 'for module in "${MANAGER_MODULES[@]}"; do' <(sed -n '/^install_helper_scripts() {/,/^}/p' "$MANAGER" "$ROOT"/scripts/manager-*.sh) || {
  echo "FAIL: install_helper_scripts does not install MANAGER_MODULES" >&2; exit 1;
}
grep -Fq 'MANAGER_MODULES[@]' <(sed -n '/^warn_if_helpers_stale() {/,/^}/p' "$ROOT/scripts/vw-maintenance.sh") || {
  echo "FAIL: warn_if_helpers_stale does not check MANAGER_MODULES" >&2; exit 1;
}
if grep -nE '^[[:space:]]*(source|\.)[[:space:]]' "$MANAGER" "$ROOT"/scripts/manager-*.sh 2>/dev/null | grep -v 'vbm_source_trusted' | grep -Fv 'source "$file"' | grep -Fv 'source "$CONFIG_FILE"'; then
  echo "FAIL: manager code sources files without vbm_source_trusted" >&2; exit 1
fi
echo "PASS: manager modules are trusted-sourced, installed and staleness-checked"
PYTHON_BIN="$(command -v python || command -v python3)"
"$PYTHON_BIN" -B - "$ROOT" <<'PY'
import ast
from pathlib import Path
import re
import sys

root = Path(sys.argv[1])
manager = (root / "scripts/vw-manager.sh").read_text(encoding="utf-8")
listed = set(re.search(r"^STORAGE_MODULES=\(([^)]+)\)", manager, re.M)[1].split())
present = {path.name for path in (root / "scripts").glob("vw_storage_*.py")}
assert listed == present, (listed, present)
tree = ast.parse((root / "scripts/vw-storage.py").read_text(encoding="utf-8"))
manifest = next(node.value for node in tree.body if isinstance(node, ast.Assign) and any(isinstance(target, ast.Name) and target.id == "STORAGE_MODULES" for target in node.targets))
assert {name + ".py" for name in ast.literal_eval(manifest)} == listed
installer = (root / "scripts/manager-systemd.sh").read_text(encoding="utf-8")
stale = (root / "scripts/vw-maintenance.sh").read_text(encoding="utf-8")
uninstaller = (root / "scripts/vw-uninstall.sh").read_text(encoding="utf-8")
assert 'for module in "${STORAGE_MODULES[@]}"; do' in installer
assert 'STORAGE_MODULES[@]' in stale
uninstall_list = set(re.search(r"^VBM_UNINSTALL_STORAGE_MODULES=\(([^)]+)\)", uninstaller, re.M)[1].split())
assert uninstall_list == listed
assert uninstaller.count('${VBM_UNINSTALL_STORAGE_MODULES[@]}') == 2
for name in listed:
    module = ast.parse((root / "scripts" / name).read_text(encoding="utf-8"))
    for node in ast.walk(module):
        if isinstance(node, ast.ImportFrom) and node.module.startswith("vw_storage_"):
            assert node.module + ".py" in listed
print("PASS: Python module dependencies, trusted loader, install, staleness and uninstall manifests match")
PY
