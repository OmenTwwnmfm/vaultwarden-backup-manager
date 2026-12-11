#!/usr/bin/env bash
set -Eeuo pipefail
if [[ "${VBM_SIGNATURE_INTEGRATION:-0}" != 1 ]] || (( EUID != 0 )); then
  echo 'SKIP: set VBM_SIGNATURE_INTEGRATION=1 and run as root in an isolated test environment'
  exit 0
fi
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
bash "$ROOT/tests/test-source-signature.sh"
