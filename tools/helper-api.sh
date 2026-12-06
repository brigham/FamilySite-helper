#!/usr/bin/env bash
# Helper Bot's only way to talk to the family site.
#
#   tools/helper-api.sh GET /api/agent/helper/queue
#   tools/helper-api.sh GET /api/agent/helper/schema
#   tools/helper-api.sh POST /api/agent/helper/<item>/reply @.bot/reply.json
#   tools/helper-api.sh GET /api/agent/helper/<item>/files/<name>   # saves .bot/files/<name>
#
#   As the member, for one of their open requests (<item>):
#   tools/helper-api.sh --for <item> GET /api/collections/<c>/records [@.bot/query.json] [key=value ...]
#   tools/helper-api.sh --for <item> GET /api/collections/<c>/records/<id>
#   tools/helper-api.sh --for <item> POST /api/collections/<c>/records @.bot/new.json
#   tools/helper-api.sh --for <item> PATCH /api/collections/<c>/records/<id> @.bot/change.json
#   tools/helper-api.sh --for <item> DELETE /api/collections/<c>/records/<id>
#   tools/helper-api.sh --for <item> GET|POST /api/family/<listed route> [@.bot/body.json]
#
#   tools/helper-api.sh run-start    # start this member's run (gate.sh does this)
#   tools/helper-api.sh run-finish   # give it back (finish.sh, the Stop hook, does this)
#
# Credentials (docs/plans/helper-bot.md, 1a):
#   - The member's helper token (X-FamilySite-Helper). The member's own
#     environment's network proxy adds it (a local proxy in dry runs), so
#     this script never holds a token, and neither does the bot.
#   - The run (X-FamilySite-Run), from .bot/helper-run. With no run yet, the
#     first request starts one.
#
# GET query parameters: key=value arguments (fixed values only), or a JSON
# object in a file under .bot/ (anything with family words, such as a
# filter on a title), so family text never passes through a command line.
# Bodies are JSON files under .bot/, or inline JSON with fixed values only.
#
# It calls only FAMILYSITE_URL, only /api/agent/helper/*, record routes,
# and /api/family/*; the server decides the rest. Prints the response body;
# exits 1 on an HTTP error, after printing the body (the error message).
#
# PROTECTED (CODEOWNERS): helper-bot must never edit this file.
set -euo pipefail

self="${BASH_SOURCE[0]}"
root="$(cd "$(dirname "$self")/.." && pwd)"
botdir="$root/.bot"
runfile="$botdir/helper-run"
: "${FAMILYSITE_URL:?FAMILYSITE_URL is not set}"

dir="$(mktemp -d "${TMPDIR:-/tmp}/helper-api.XXXXXX")"
trap 'rm -rf "$dir"' EXIT

die() { echo "helper-api: $*" >&2; exit 2; }

# request METHOD PATH [item] [body] [query args...]: sets $code; the body is in $dir/body.
request() {
  local method="$1" path="$2" item="$3" body="$4"
  shift 4
  local args=(-sS -o "$dir/body" -w '%{http_code}' -X "$method")
  : >"$dir/headers"
  if [[ -s "$runfile" ]]; then printf 'X-FamilySite-Run: %s\n' "$(cat "$runfile")" >>"$dir/headers"; fi
  if [[ -n "$item" ]]; then printf 'X-FamilySite-Item: %s\n' "$item" >>"$dir/headers"; fi
  args+=(-H "@$dir/headers")
  if [[ "$method" == GET && $# -gt 0 ]]; then
    args+=(-G)
    local q
    for q in "$@"; do args+=(--data-urlencode "$q"); done
  elif [[ -n "$body" ]]; then
    printf '%s' "$body" >"$dir/req"
    args+=(-H 'Content-Type: application/json' --data-binary "@$dir/req")
  fi
  code="$(curl "${args[@]}" "$FAMILYSITE_URL$path")"
}

# start_run: 0 = started, 3 = no open requests, 5 = another run has this
# member, 6 = paused, 7 = bad token or key, 1 = anything else.
start_run() {
  rm -f "$runfile"
  local code
  request POST /api/agent/helper/run/start "" ""
  case "$code" in
    200) ;;
    409) if grep -q 'no open requests' "$dir/body"; then return 3; fi; return 5 ;;
    423) return 6 ;;
    401) cat "$dir/body" >&2; echo >&2; return 7 ;;
    *) cat "$dir/body" >&2; echo "helper-api: run start: HTTP $code" >&2; return 1 ;;
  esac
  local id
  id="$(jq -r '.run // empty' "$dir/body")"
  [[ "$id" =~ ^[A-Za-z0-9]+$ ]] || { echo "helper-api: run start gave no run id" >&2; return 1; }
  mkdir -p "$botdir"
  (umask 077 && printf '%s' "$id" >"$runfile")
  jq -c '{member: .member.username, items}' "$dir/body"
}

case "${1:-}" in
  run-start)
    rc=0
    start_run || rc=$?
    case $rc in
      3) echo "helper-api: this member has no open requests" >&2 ;;
      5) echo "helper-api: another Helper Bot run is working for this member" >&2 ;;
      6) echo "helper-api: the family paused the bots" >&2 ;;
    esac
    exit $rc
    ;;
  run-finish)
    [[ -s "$runfile" ]] || exit 0
    request POST /api/agent/helper/run/finish "" ""
    rm -f "$runfile"
    echo "run finished"
    exit 0
    ;;
esac

item=""
if [[ "${1:-}" == "--for" ]]; then
  item="${2:?--for needs a request id}"
  shift 2
  [[ "$item" =~ ^[a-z0-9]{15}$ ]] || die "--for takes a request id from the queue"
fi
method="${1:?method}"
path="${2:?path}"
shift 2

[[ "$path" != *..* && "$path" != *\?* && "$path" != *#* ]] || die "no '..', '?', or '#' in the path; give query parameters as arguments"
save=""
case "$path" in
  /api/agent/helper/*/files/*)
    # An attachment on one of the member's requests: saved under
    # .bot/files/, apart from the run file and the JSON bodies.
    [[ -z "$item" ]] || die "Helper Bot's own endpoints don't take --for"
    [[ "$method" == GET && $# -eq 0 ]] || die "fetch an attachment with GET and nothing else"
    [[ "$path" =~ ^/api/agent/helper/[a-z0-9]{15}/files/([A-Za-z0-9][A-Za-z0-9_.-]{0,199})$ ]] || die "that isn't an attachment name from the queue"
    save=".bot/files/${BASH_REMATCH[1]}"
    ;;
  /api/agent/helper/*)
    [[ -z "$item" ]] || die "Helper Bot's own endpoints don't take --for"
    ;;
  /api/collections/*/records|/api/collections/*/records/*|/api/family/*)
    [[ -n "$item" ]] || die "acting as the member needs --for <request id>"
    [[ "$path" =~ ^/api/(collections/[A-Za-z0-9_]+/records(/[A-Za-z0-9]+)?|family/[A-Za-z0-9_/-]+)$ ]] || die "that isn't a record or family route"
    ;;
  *) die "only /api/agent/helper/*, /api/collections/<c>/records, and /api/family/* paths" ;;
esac
case "$method" in
  GET|POST|PATCH|DELETE) ;;
  *) die "only GET, POST, PATCH, and DELETE" ;;
esac

# from_file F: the contents of a JSON file under .bot/.
from_file() {
  local f="$1"
  [[ "$f" == .bot/*.json && "$f" != *..* ]] || die "files must be .bot/<name>.json (got $f)"
  [[ -f "$root/$f" ]] || die "no such file: $f"
  jq -e . "$root/$f" >/dev/null 2>&1 || die "$f isn't valid JSON"
  cat "$root/$f"
}

body=""
query=()
if [[ "$method" == GET ]]; then
  for a in "$@"; do
    if [[ "$a" == @* ]]; then
      j="$(from_file "${a#@}")"
      jq -e 'type == "object"' >/dev/null <<<"$j" || die "${a#@} must be a JSON object of query parameters"
      while IFS= read -r -d '' kv; do query+=("$kv"); done < <(jq -j 'to_entries[] | "\(.key)=\(.value | tostring)\u0000"' <<<"$j")
    elif [[ "$a" =~ ^[A-Za-z]+=.*$ ]]; then
      query+=("$a")
    else
      die "GET takes key=value arguments or @.bot/<name>.json"
    fi
  done
  for kv in ${query[@]+"${query[@]}"}; do
    # Plain names only: curl reads a file for "name@file", so no key may
    # hold anything but letters, digits, and _ (from a file or inline).
    [[ "$kv" =~ ^[A-Za-z][A-Za-z0-9_]*= ]] || die "query parameter names are letters, digits, and _ only"
    [[ "${kv%%=*}" != expand && ! ( "${kv%%=*}" == fields && "$kv" == *expand* ) ]] || die "expand isn't allowed; fetch related records yourself"
  done
else
  [[ $# -le 1 ]] || die "one body at most"
  if [[ $# -eq 1 ]]; then
    if [[ "$1" == @* ]]; then body="$(from_file "${1#@}")"
    else body="$1"; jq -e . >/dev/null 2>&1 <<<"$body" || die "the body isn't valid JSON"
    fi
  fi
fi

if [[ ! -s "$runfile" ]]; then
  rc=0
  start_run >/dev/null || rc=$?
  case $rc in
    0) ;;
    3) echo "helper-api: this member has no open requests now. Stop this run." >&2; exit 1 ;;
    5) echo "helper-api: another Helper Bot run is working for this member. Stop this run." >&2; exit 1 ;;
    6) echo "helper-api: the family paused the bots. Stop this run." >&2; exit 1 ;;
    *) exit 1 ;;
  esac
fi

code=""
request "$method" "$path" "$item" "$body" ${query[@]+"${query[@]}"}
if [[ -n "$save" && "$code" == 200 ]]; then
  [[ ! -L "$botdir" && ! -L "$botdir/files" && ! -L "$root/$save" ]] || die "no links under .bot/"
  mkdir -p "$botdir/files"
  cp "$dir/body" "$root/$save"
  echo "saved $save (read it with Read)"
  exit 0
fi
cat "$dir/body"
echo
if [[ "$code" == 401 ]]; then
  echo "helper-api: not authenticated: this environment's network secret (X-FamilySite-Helper for this host) is missing or wrong. Stop and report this." >&2
fi
if [[ "$code" -ge 400 ]]; then
  echo "helper-api: HTTP $code" >&2
  exit 1
fi
