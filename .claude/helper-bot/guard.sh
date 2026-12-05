#!/usr/bin/env bash
# PreToolUse hook, in the helper repo's .claude/settings.json only
# (tools/helper-kit.sh adds it; this repo's own sessions never run it).
#
# Cloud sessions don't enforce a task's allowed_tools, only its deny list,
# and Bash is a general shell (git, gh, curl). This hook is the allowlist
# that is enforced: every tool call of a Helper Bot run comes here first.
# It allows only
#   - Read, Glob, Grep inside the repo
#   - Write and Edit of a file under .bot/
#   - Bash running ONE `tools/helper-api.sh ...` command, with
#     nothing outside single quotes but plain words: no ; & | < > ` $ ( )
#     { } * ? " \ or newlines, so no chaining, redirection, expansion, or
#     second command
# and refuses everything else, including tools Claude Code adds later.
#
# Any error refuses too (exit 2): a hook that fails any other way lets the
# call through. Tests: tools/tests/helper-gate-test.sh.
# PROTECTED (CODEOWNERS, under .claude/): helper-bot must never edit it.
set -uo pipefail

refuse() {
  echo "Helper Bot guard: $1. Only one tools/helper-api.sh command per Bash call, and files under .bot/ (.claude/helper-bot/INSTRUCTIONS.md)." >&2
  exit 2
}
trap 'refuse "the guard hit an error"' ERR

# Bounded work only: a hook that runs past its timeout lets the call
# through, so nothing here may take long however big the input is.
input="$(head -c 65537)"
LC_ALL=C # lengths below are in bytes
[[ ${#input} -le 65536 ]] || refuse "the tool call is too large"
tool="$(jq -r '.tool_name // empty' <<<"$input")" || refuse "unreadable tool call"
[[ -n "$tool" ]] || refuse "no tool name"
root="${CLAUDE_PROJECT_DIR:-$PWD}"

case "$tool" in
  Read | Glob | Grep)
    # Only inside the repo: nothing else in the container is the bot's
    # business, and what it reads could be sent on through helper-api.sh.
    # Glob's pattern and Grep's glob are paths too: relative, and never up.
    for key in pattern glob; do
      [[ "$tool" != Read ]] || break
      [[ "$tool" == Glob || "$key" == glob ]] || continue
      pat="$(jq -r --arg k "$key" '.tool_input[$k] // empty' <<<"$input")" || refuse "unreadable $key"
      [[ "$pat" != /* && "$pat" != ~* && "$pat" != *..* ]] || refuse "$tool $key outside the repo ($pat)"
    done
    path="$(jq -r '.tool_input.file_path // .tool_input.path // empty' <<<"$input")" || refuse "unreadable path"
    [[ -n "$path" ]] || exit 0 # Glob and Grep default to the repo
    [[ "$path" == /* ]] || path="$root/$path"
    top="$(cd "$root" && pwd -P)" || refuse "no repo"
    if [[ -d "$path" ]]; then
      real="$(cd "$path" 2>/dev/null && pwd -P)" || refuse "$tool outside the repo"
    else
      real="$(cd "$(dirname "$path")" 2>/dev/null && pwd -P)/$(basename "$path")" || refuse "$tool outside the repo"
      [[ ! -L "$path" ]] || refuse "$tool of a link"
    fi
    [[ "$real" == "$top" || "$real" == "$top"/* ]] || refuse "$tool outside the repo ($path)"
    exit 0 ;;

  Write | Edit)
    path="$(jq -r '.tool_input.file_path // empty' <<<"$input")" || refuse "unreadable path"
    [[ -n "$path" ]] || refuse "no file path"
    [[ "$path" == /* ]] || path="$root/$path"
    [[ ! -L "$root/.bot" ]] || refuse ".bot is a link"
    bot="$(cd "$root/.bot" 2>/dev/null && pwd -P)" || refuse ".bot/ doesn't exist"
    dir="$(cd "$(dirname "$path")" 2>/dev/null && pwd -P)" || refuse "$tool outside .bot/"
    name="$(basename "$path")"
    [[ "$dir" == "$bot" && "$name" != .* && "$name" != "" ]] || refuse "$tool outside .bot/ ($path)"
    [[ ! -L "$path" ]] || refuse "$tool of a link"
    exit 0 ;;

  Bash)
    cmd="$(jq -r '.tool_input.command // empty' <<<"$input")" || refuse "unreadable command"
    [[ -n "$cmd" ]] || refuse "empty command"
    # Real commands are short: family words go in .bot/ files.
    [[ ${#cmd} -le 2000 ]] || refuse "the command is too long"
    [[ "$cmd" != *$'\n'* && "$cmd" != *$'\r'* ]] || refuse "more than one line"
    # Single quotes must pair up; outside them, only plain word characters
    # and spaces. One linear pass each (sed, then one match).
    quotes="${cmd//[!\']/}"
    (( ${#quotes} % 2 == 0 )) || refuse "unclosed quote"
    rest="$(printf '%s' "$cmd" | LC_ALL=C sed "s/'[^']*'//g")" || refuse "unreadable command"
    [[ "$rest" =~ ^[A-Za-z0-9\ ._/@=:,+%-]*$ ]] || refuse "only plain words are allowed outside single quotes (no ; & | < > \` \$ ( ) { } [ ] * ? ~ \" or \\)"
    # helper-api.sh reads body files only as @.bot/<name>.json; say so here
    # too, so no argument can name a file anywhere else.
    [[ "$cmd" != *..* ]] || refuse "no '..' in a command"
    ats="${cmd//@.bot\//}"
    [[ "$ats" != *@* ]] || refuse "files are @.bot/<name>.json only"
    first="${cmd%% *}"
    case "$first" in
      tools/helper-api.sh | ./tools/helper-api.sh) exit 0 ;;
      *) refuse "Bash may only run tools/helper-api.sh, not '$first'" ;;
    esac ;;

  *)
    refuse "the $tool tool isn't for Helper Bot" ;;
esac
