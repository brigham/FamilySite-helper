#!/usr/bin/env bash
# Stop hook (.claude/settings.json): when a Helper Bot run stops, give the
# member's run lock back, so their next request doesn't wait for it to
# lapse (server/agents/helper.go: idle and hard caps).
#
# It acts only where FAMILYSITE_URL is set and this checkout holds a
# helper run (.bot/helper-run). Any other session is untouched. It never
# blocks stopping and prints nothing.
#
# PROTECTED (CODEOWNERS, under .claude/): helper-bot must never edit it.
set -uo pipefail

[[ -n "${FAMILYSITE_URL:-}" ]] || exit 0
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
[[ -s "$root/.bot/helper-run" ]] || exit 0
"$root/tools/helper-api.sh" run-finish >/dev/null 2>&1 || true
exit 0
