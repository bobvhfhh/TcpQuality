#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
for script in "$REPO_ROOT"/*.sh "$REPO_ROOT"/tests/*.sh; do
  bash -n "$script"
  printf 'PASS %s\n' "${script#"$REPO_ROOT"/}"
done
