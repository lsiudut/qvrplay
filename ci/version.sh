#!/usr/bin/env bash
# Resolve the checkout on the runner before handing sources to the container.
set -euo pipefail
python3 tests/version.py
args=()
if [[ ${GITHUB_REF_TYPE:-} == tag ]]; then
    args+=(--check-tag "$GITHUB_REF_NAME")
fi
version=$(python3 tools/version.py "${args[@]}")
echo "QVRPLAY_VERSION=$version" | tee -a "$GITHUB_ENV"
