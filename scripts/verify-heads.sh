#!/usr/bin/env bash
# Compare the branch and tag heads of every repository of a GitHub org (or user) with the
# forge's copy. Read-only: it lists remotes and reads the forge API, and never pushes,
# creates or deletes anything.
#
# Credentials are read from the environment, never from arguments. They reach git through
# GIT_CONFIG_* and curl through a config read on stdin, so they do not appear in `ps`:
#   GITHUB_TOKEN   token that can read the repositories (read-only is enough)
#   FORGE_TOKEN    forge access token (read access is enough)
#   FORGE_USER     forge username that owns FORGE_TOKEN
# Optional: GITHUB_API (default https://api.github.com), GITHUB_GIT_BASE (default
# https://github.com; where `git ls-remote` reads GitHub repositories from).
#
# usage: verify-heads.sh --github ORG --forge-url https://forge.example.com
#                        [--forge-owner NAME] [--user] [--include-archived]
#                        [--status-file PATH]
#   --github ORG        GitHub organisation (or user, with --user) to read
#   --forge-owner NAME  forge organisation/user to compare against (default: same as --github)
#   --include-archived  also compare archived repositories
#   --status-file PATH  write the final line to PATH (atomically: temp file, then rename;
#                       mode 0644 so a reader under another user can open it). PATH must not
#                       be empty or start with `--`; a PATH that starts with `-` is written as
#                       ./PATH, relative to the current directory
# Each option that takes a value also accepts it in one word: --status-file=PATH,
# --github=ORG, --forge-url=URL, --forge-owner=NAME.
#
# For each repository, `git ls-remote` on both sides over refs/heads/* and refs/tags/*
# (HEAD, refs/pull/* and peeled ^{} entries are ignored). Each repository is one of:
#   match   both sides list the same refs with the same commits
#   diff    a ref differs, or exists on one side only (ref name and 12-character SHAs printed)
#   error   a listing or lookup failed; nothing is concluded about that repository
#   absent  the repository does not exist on the forge
# Archived repositories are NOT compared by default and are NOT counted as absent_on_forge;
# they are reported as skipped_archived. With --include-archived they are compared like any
# other, and one with no forge copy counts as absent_on_forge. (A figure that counts archived
# repositories as absent equals absent_on_forge + skipped_archived of a default run.)
#
# One summary line is printed on stdout, and written to --status-file if given:
#   summary: listed=N match=N diff=N error=N absent_on_forge=N skipped_archived=N at=UTC
# where UTC is the time of the run, like 2026-11-28T10:00:00Z, so a reader can tell a stale
# file from a fresh one.
# If the run stops before it has a summary, --status-file is still replaced, so a previous
# run's success line cannot be mistaken for this run's result. It then holds
#   summary: failed reason=WORD at=UTC
# with WORD one of repository_list_unreadable (the GitHub listing failed, including an empty
# or non-JSON page), no_repositories, or aborted (anything else: a bad or misspelt option, a
# missing credential, an unexpected failure, a signal after the listing). It never holds a
# host name, a token or a URL. This is measured for every ordinary exit and for exactly four
# signals: HUP, INT, PIPE and TERM (exit 129, 130, 141, 143). Any other signal, catchable or
# not, may leave the previous line in place: SIGKILL, a power cut or a crashed host cannot be
# caught; USR1 (exit 138) and ALRM (exit 142) were seen to leave it; QUIT is ignored. A reader
# must therefore also check that the line starts with `summary: listed=` and that `at=` is
# fresh. --status-file=PATH is found as early as --status-file PATH. A --status-file with no
# value, an empty value or a value that starts with `--` is refused (exit 1) and names no file,
# so no file is written after it.
# When a signal takes effect (the status file is correct in every case below): bash runs its
# trap only after the command in progress returns. Sent to the script alone, that is the end
# of the current repository's check, at most about 60 s (forge lookup) + 120 s (GitHub git)
# + 120 s (forge git); a 12 s call each measured 34 s after TERM at 2 s. Sent to the whole
# process group, as timeout(1) does, the signal also reaches git, which runs under
# `timeout --foreground` in the script's own group: with a git that sleeps 30 s, TERM, HUP and
# INT each ended the script within 0.1 s and left no git process 2 s later (measured with GNU
# timeout 9.7 and uutils timeout 0.10.0). A signal that arrives while the summary is being
# written is held until the file is in place: TERM during the rename left this run's success
# line in the file and exited 143.
# Exit codes: 0 diff=0 and error=0, 1 any error (or the repository list could not be read),
# 3 no error but at least one diff. absent_on_forge alone does not change the exit code.
set -Eeuo pipefail
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"

GH_OWNER="" FORGE_URL="" FORGE_OWNER="" GH_IS_USER=0 ARCHIVED=0 STATUS_FILE=""
GITHUB_API=${GITHUB_API:-https://api.github.com}
GITHUB_GIT_BASE=${GITHUB_GIT_BASE:-https://github.com}

# Replace the status file atomically, readable by other users. Used for the summary and for
# the failure line, so a run that stops early cannot leave the previous run's line in place.
STATUS_DONE=0 FAIL_REASON=aborted
now_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }
write_status() { # write_status LINE
  local tmp path=$STATUS_FILE
  # mktemp, chmod and mv would read a leading dash as an option
  case $path in -*) path=./$path ;; esac
  tmp=$(mktemp "$path.XXXXXX") || return 1
  { printf '%s\n' "$1" >"$tmp" && chmod 0644 "$tmp" && mv -f "$tmp" "$path"; } || { rm -f "$tmp"; return 1; }
}
# bash runs the EXIT trap on a fatal signal with $? still holding the last command's status
# (often 0), so each catchable signal is turned into an explicit exit with the usual 128+N code.
on_exit() {
  local rc=$?
  if [ -n "$STATUS_FILE" ] && [ "$STATUS_DONE" = 0 ] && [ "$rc" -ne 0 ]; then
    write_status "summary: failed reason=$FAIL_REASON at=$(now_utc)" 2>/dev/null || true
  fi
  exit "$rc"
}
trap on_exit EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 141' PIPE
trap 'exit 143' TERM
# Split --name=value into two words for the options that take a value, before anything reads
# the arguments. The word after a two-word value option is a value and is passed on as it is.
args=() is_value=0
for a in "$@"; do
  if [ "$is_value" = 1 ]; then args+=("$a"); is_value=0; continue; fi
  case $a in
    --github=*|--forge-url=*|--forge-owner=*|--status-file=*) args+=("${a%%=*}" "${a#*=}") ;;
    --github|--forge-url|--forge-owner|--status-file) args+=("$a"); is_value=1 ;;
    *) args+=("$a") ;;
  esac
done
set -- ${args[@]+"${args[@]}"}
unset args is_value a
# a usable --status-file value: not empty, and not the next option
status_value_ok() { [ -n "$1" ] && [ "${1#--}" = "$1" ]; }
# Find --status-file before anything is parsed, so even a misspelt option or a missing value
# replaces the file. A value that is not usable names no file.
for ((i = 1; i < $#; i++)); do
  if [ "${!i}" = --status-file ]; then j=$((i + 1)); ! status_value_ok "${!j}" || STATUS_FILE=${!j}; fi
done
while [ $# -gt 0 ]; do
  case $1 in
    --github|--forge-url|--forge-owner|--status-file) [ $# -ge 2 ] || die "$1 needs a value" ;;
  esac
  case $1 in
    --github) GH_OWNER=$2; shift 2 ;;
    --forge-url) FORGE_URL=${2%/}; shift 2 ;;
    --forge-owner) FORGE_OWNER=$2; shift 2 ;;
    --user) GH_IS_USER=1; shift ;;
    --include-archived) ARCHIVED=1; shift ;;
    --status-file) status_value_ok "$2" || die "--status-file needs a path (not empty, not starting with --)"; STATUS_FILE=$2; shift 2 ;;
    -h|--help) awk 'NR > 1 { if (/^#/) print; else exit }' "$0"; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done
if [ -z "$GH_OWNER" ] || [ -z "$FORGE_URL" ]; then die "--github and --forge-url are required"; fi
FORGE_OWNER=${FORGE_OWNER:-$GH_OWNER}
GITHUB_GIT_BASE=${GITHUB_GIT_BASE%/}
: "${GITHUB_TOKEN:?set GITHUB_TOKEN (read access to the source repositories)}"
: "${FORGE_TOKEN:?set FORGE_TOKEN (forge access token)}"
: "${FORGE_USER:?set FORGE_USER (forge username that owns FORGE_TOKEN)}"
# a control character in a credential would change the curl config line or the header built from it
declare -F require_single_line >/dev/null || die "lib.sh is older than this script; redeploy lib.sh and both scripts together"
require_single_line GITHUB_TOKEN FORGE_TOKEN FORGE_USER
need git curl jq base64 join timeout

b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
GH_AUTH="AUTHORIZATION: basic $(b64 "x-access-token:$GITHUB_TOKEN")"
FG_AUTH="AUTHORIZATION: basic $(b64 "$FORGE_USER:$FORGE_TOKEN")"

# Every network call is bounded, so a hung server turns into an error for that repository
# instead of a run a supervisor has to kill: curl gives up after 15 s to connect and 60 s in
# total, a git transfer that moves under 1000 bytes/s for 60 s is abandoned, and no single
# `git ls-remote` runs longer than 120 s.
# git_as KIND ARGS...: run git with an http.extraheader supplied through the environment.
# --foreground keeps git in the script's process group, so a signal sent to the group reaches
# git too; without it timeout(1) moves git into a group of its own, out of reach.
git_as() {
  local kind=$1 hdr; shift
  if [ "$kind" = gh ]; then hdr=$GH_AUTH; else hdr=$FG_AUTH; fi
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.extraheader GIT_CONFIG_VALUE_0=$hdr GIT_TERMINAL_PROMPT=0 \
    GIT_HTTP_LOW_SPEED_LIMIT=1000 GIT_HTTP_LOW_SPEED_TIME=60 timeout --foreground 120 git "$@"
}
# curl_h HEADER ARGS...: curl with one request header. The header (which holds a token) goes
# in on stdin as a curl config line, so it never appears in the argument list or in `ps`.
curl_h() {
  local h=$1 q='"' b=$'\\'; shift
  h=${h//"$b"/"$b$b"}; h=${h//"$q"/"$b$q"}
  curl -K - --connect-timeout 15 --max-time 60 "$@" <<<"header = \"$h\""
}

list_repos() { # prints one JSON object per line: name, archived
  local page=1 url chunk n
  while :; do
    if [ "$GH_IS_USER" = 1 ]; then url="$GITHUB_API/users/$GH_OWNER/repos?per_page=100&page=$page&type=owner"
    else url="$GITHUB_API/orgs/$GH_OWNER/repos?per_page=100&page=$page&type=all"; fi
    chunk=$(curl_h "Authorization: Bearer $GITHUB_TOKEN" -fsS -H 'Accept: application/vnd.github+json' "$url") || return 1
    # an empty or non-JSON page (a proxy's HTML, a truncated body) must not end the listing quietly
    n=$(jq -e 'if type == "array" then length else error("not an array") end' <<<"$chunk" 2>/dev/null) || return 1
    [ "$n" -gt 0 ] || break
    jq -c '.[] | {name, archived}' <<<"$chunk" || return 1
    page=$((page + 1))
  done
}

# heads KIND URL: print "<ref> <sha>" lines for branches and tags, sorted. --refs drops HEAD
# and peeled entries; refs/pull/* is never requested. ls-remote patterns match the END of a
# ref name, so a ref like refs/pull/2/refs/heads/odd would also come back: keep only names
# that START with refs/heads/ or refs/tags/.
heads() {
  local out
  out=$(git_as "$1" ls-remote --refs "$2" 'refs/heads/*' 'refs/tags/*') || return 1
  awk 'NF == 2 && $2 ~ /^refs\/(heads|tags)\// { print $2, $1 }' <<<"$out" | LC_ALL=C sort
}

# verify_one NAME: prints DIFF lines on stdout. Return 0 match, 1 error, 3 diff, 4 absent.
verify_one() {
  local name=$1 code gh fg
  code=$(curl_h "Authorization: token $FORGE_TOKEN" -sS -o /dev/null -w '%{http_code}' \
    "$FORGE_URL/api/v1/repos/$FORGE_OWNER/$name") || return 1
  case $code in 200) ;; 404) return 4 ;; *) log ERROR "forge lookup of $name returned HTTP $code" >&2; return 1 ;; esac
  gh=$(heads gh "$GITHUB_GIT_BASE/$GH_OWNER/$name.git") || { log ERROR "could not list the refs of $name on GitHub" >&2; return 1; }
  fg=$(heads fg "$FORGE_URL/$FORGE_OWNER/$name.git") || { log ERROR "could not list the refs of $name on the forge" >&2; return 1; }
  [ "$gh" != "$fg" ] || return 0
  # join on the ref name; "-" marks a side that does not have the ref
  LC_ALL=C join -a1 -a2 -e - -o '0,1.2,2.2' <(printf '%s\n' "$gh") <(printf '%s\n' "$fg") \
    | awk -v n="$name" '$2 != $3 { printf "DIFF %s %s github=%s forge=%s\n", n, $1, substr($2, 1, 12), substr($3, 1, 12) }'
  return 3
}

# Read the whole repository list before doing anything: a failure inside `< <(list_repos)`
# would otherwise be swallowed and the run would "succeed" having compared nothing.
FAIL_REASON=repository_list_unreadable
repo_list=$(list_repos) || die "could not list the repositories of $GH_OWNER on GitHub (bad or expired token?)"
FAIL_REASON=no_repositories
[ -n "$repo_list" ] || die "GitHub returned no repositories for $GH_OWNER; refusing to continue"

FAIL_REASON=aborted
total=0 match=0 diff=0 error=0 absent=0 skipped=0
diffs=() errors=() absents=()
while IFS= read -r repo; do
  name=$(jq -r .name <<<"$repo")
  archived=$(jq -r .archived <<<"$repo")
  total=$((total + 1))
  if [ "$archived" = true ] && [ "$ARCHIVED" = 0 ]; then skipped=$((skipped + 1)); continue; fi
  rc=0; out=$(verify_one "$name") || rc=$?
  case $rc in
    0) match=$((match + 1)) ;;
    3) diff=$((diff + 1)); diffs+=("$name"); printf '%s\n' "$out" ;;
    4) absent=$((absent + 1)); absents+=("$name") ;;
    *) error=$((error + 1)); errors+=("$name") ;;
  esac
done <<<"$repo_list"

summary="summary: listed=$total match=$match diff=$diff error=$error absent_on_forge=$absent skipped_archived=$skipped at=$(now_utc)"
printf '%s\n' "$summary"
[ "$absent" -eq 0 ] || log INFO "absent on the forge: ${absents[*]}" >&2
[ "$diff" -eq 0 ] || log ERROR "repositories with differing heads: ${diffs[*]}" >&2
[ "$error" -eq 0 ] || log ERROR "repositories that could not be checked: ${errors[*]}" >&2
# From here a signal is only recorded: one that arrived between the rename and STATUS_DONE=1
# would make on_exit replace this run's success line with a failure line. It takes effect
# (exit 128+N) once the summary is in place, or replaces it if the write did not complete.
SIG_RC=0
trap 'SIG_RC=129' HUP
trap 'SIG_RC=130' INT
trap 'SIG_RC=141' PIPE
trap 'SIG_RC=143' TERM
if [ -n "$STATUS_FILE" ]; then
  write_status "$summary" || { [ "$SIG_RC" = 0 ] || exit "$SIG_RC"; die "could not write $STATUS_FILE"; }
fi
STATUS_DONE=1
[ "$SIG_RC" = 0 ] || exit "$SIG_RC"
[ "$error" -eq 0 ] || exit 1
[ "$diff" -eq 0 ] || exit 3
