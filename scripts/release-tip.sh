#!/usr/bin/env bash
# Decides whether Auto Release may release main's tip after Smoke Test passed on
# an earlier commit (.github/workflows/auto-release.yml).
#
# Smoke Test doesn't start for a push that changes only documentation. So when
# main has moved past the tested commit there are two cases:
#   superseded  something Smoke Test builds changed: its run for the newer
#               commit will release.
#   current     nothing it builds changed (or main hasn't moved): no other run is
#               coming, so this one releases, from the tip.
#
# `starts_smoke_test` is the push filter in .github/workflows/smoke-test.yml;
# scripts/check-ci-gating.sh keeps the two in step.
#
# Usage: scripts/release-tip.sh <tested-commit> <tip-commit>

set -euo pipefail

TESTED="${1:?usage: release-tip.sh <tested-commit> <tip-commit>}"
TIP="${2:?usage: release-tip.sh <tested-commit> <tip-commit>}"
cd "$(dirname "$0")/.."

starts_smoke_test() { # path
    case "$1" in
        # Bundled into the app by project.yml, so they are not just documentation.
        TERMS.md|PRIVACY.md|THIRD-PARTY-NOTICES.md) return 0 ;;
        *.md|docs/*) return 1 ;;
        *) return 0 ;;
    esac
}

if [ "$(git rev-parse "$TESTED^{commit}")" = "$(git rev-parse "$TIP^{commit}")" ]; then
    echo "current"
    exit 0
fi
# A tip that doesn't build on the tested commit was never covered by its run.
if ! git merge-base --is-ancestor "$TESTED" "$TIP"; then
    echo "superseded"
    exit 0
fi
CHANGED="$(git -c core.quotePath=false diff --name-only --no-renames "$TESTED" "$TIP")"
while IFS= read -r path; do
    [ -n "$path" ] || continue
    if starts_smoke_test "$path"; then
        echo "superseded"
        exit 0
    fi
done <<EOF
$CHANGED
EOF
echo "current"
