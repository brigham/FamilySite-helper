#!/usr/bin/env bash
# UserPromptSubmit hook (.claude/settings.json): start a Helper Bot run for
# the member named in the scheduled task's prompt, or skip the run before
# the model sees the prompt (a skipped run uses no tokens).
#
# It acts only on Helper Bot's own prompt,
#   Follow .claude/helper-bot/INSTRUCTIONS.md. Member: <username>.
# in a session that has FAMILYSITE_URL (a member's helper environment, or
# make bot-dry-run HELPER=1). Any other session, including yours, passes
# through untouched. The prompt carries no secret: the member's
# environment adds their helper token to every request.
#
# It starts the run (POST /api/agent/helper/run/start; .bot/helper-run).
# It blocks the prompt
# when the member has no open requests, another run is working for them,
# the family paused the bots, every request is waiting on the member's
# answer, the environment's token is refused, or it belongs to someone
# other than the member the prompt names (a setup mistake).
# Anything else, such as a network error, lets the run go ahead, and
# helper-api.sh starts the run on its first request.
#
# PROTECTED (CODEOWNERS, under .claude/): helper-bot must never edit it.
set -uo pipefail

[[ -n "${FAMILYSITE_URL:-}" ]] || exit 0
prompt="$(jq -r '.prompt // empty' 2>/dev/null)" || exit 0
[[ "$prompt" == "Follow .claude/helper-bot/INSTRUCTIONS.md."* ]] || exit 0

block() {
  jq -n --arg r "$1" '{decision: "block", reason: $r}'
  exit 0
}

re='^Follow \.claude/helper-bot/INSTRUCTIONS\.md\. Member: ([A-Za-z0-9_-]+)\.'
[[ "$prompt" =~ $re ]] || block "Helper Bot gate: the prompt doesn't name a member, so this run was skipped."
member="${BASH_REMATCH[1]}"

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
api="$root/tools/helper-api.sh"
mkdir -p "$root/.bot"
"$api" run-finish >/dev/null 2>&1 # a stale run from an earlier turn
printf '%s' "$member" >"$root/.bot/member"

out="$("$api" run-start 2>/dev/null)"
case $? in
  0)
    who="$(jq -r '.member // empty' <<<"$out" 2>/dev/null)"
    if [[ "$who" != "$member" ]]; then
      "$api" run-finish >/dev/null 2>&1
      block "Helper Bot gate: this environment's helper token isn't $member's, so this run was skipped. Fix the task or its environment (docs/helper-setup.md)."
    fi
    # Requests waiting on the member (Helper Bot asked, and they haven't
    # answered) need nothing from this run.
    if q="$("$api" GET /api/agent/helper/queue 2>/dev/null)"; then
      n="$(jq -r 'if (.items | type) == "array" then [.items[] | select(.status != "needs_info" or ((.comments | last // {}).from != "bot"))] | length else empty end' <<<"$q" 2>/dev/null)"
      if [[ "$n" == "0" ]]; then
        "$api" run-finish >/dev/null 2>&1
        block "Helper Bot gate: $member's requests are all waiting on their answer, so this run was skipped."
      fi
    fi
    ;;
  3) block "Helper Bot gate: $member has no open requests, so this run was skipped." ;;
  5) block "Helper Bot gate: another Helper Bot run is working for $member, so this run was skipped." ;;
  6) block "Helper Bot gate: the family paused the bots, so this run was skipped." ;;
  7) block "Helper Bot gate: the site refused this environment's helper token, so this run was skipped. Check the environment's network secret (docs/helper-setup.md)." ;;
esac
exit 0
