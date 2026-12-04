#!/usr/bin/env bash
# Test scripts/verify-heads.sh against a throwaway Forgejo (SQLite, the image pinned in
# compose/docker-compose.forgejo.yml), a stubbed GitHub API and local file origins.
# Needs docker, git, curl, jq and python3. Nothing here reaches github.com or any real forge.
#   usage: tests/verify-heads.test.sh        (exit 0 = every assertion passed, 2 = could not run)
set -Eeuo pipefail
ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
SUT="$ROOT/scripts/verify-heads.sh"
for c in docker git curl jq python3; do command -v "$c" >/dev/null || { echo "missing $c" >&2; exit 2; }; done
# Fail fast: every assertion below depends on the script running at all.
[ -r "$SUT" ] || { echo "FATAL  cannot read $SUT" >&2; exit 2; }
[ -x "$SUT" ] || { echo "FATAL  $SUT is not executable; MIGRATION.md documents running it directly (git update-index --chmod=+x)" >&2; exit 2; }

IMAGE=$(sed -n 's/^[[:space:]]*image:[[:space:]]*\(codeberg\.org\/forgejo\/forgejo:[^[:space:]]*\).*/\1/p' "$ROOT/compose/docker-compose.forgejo.yml" | head -n1)
[ -n "$IMAGE" ] || { echo "cannot read the Forgejo image from the compose file" >&2; exit 2; }

T=$(mktemp -d)
cd "$T"  # a worktree's .git file may hold a path git cannot follow from here
CT="verify-heads-test-$$"
STUB_PID=""
cleanup() {
  [ -z "$STUB_PID" ] || kill "$STUB_PID" 2>/dev/null || true
  [ -z "${HIT_PID:-}" ] || kill "$HIT_PID" 2>/dev/null || true
  docker rm -fv "$CT" >/dev/null 2>&1 || true   # -v: the image declares a volume; do not leak one per run
  rm -rf "$T"
}
trap cleanup EXIT

pass=0 fail=0
ok() { pass=$((pass + 1)); printf 'PASS  %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL  %s\n' "$1"; }
expect_eq() { # expect_eq LABEL EXPECTED ACTUAL
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (expected '$2', got '$3')"; fi
}
expect_has() { # expect_has LABEL NEEDLE HAYSTACK
  if grep -qF -- "$2" <<<"$3"; then ok "$1"; else bad "$1 (missing '$2' in: $3)"; fi
}
expect_lacks() { # an empty haystack means the thing under test never produced output: not a pass
  if [ -z "$3" ]; then bad "$1 (nothing to inspect: empty output)"
  elif grep -qF -- "$2" <<<"$3"; then bad "$1 (found '$2')"; else ok "$1"; fi
}
expect_same_nonempty() { # expect_same_nonempty LABEL A B: equal, and not both empty
  if [ -z "$2" ]; then bad "$1 (empty: the script printed nothing)"; else expect_eq "$1" "$2" "$3"; fi
}
expect_match() { # expect_match LABEL ERE VALUE
  if grep -qE -- "$2" <<<"$3"; then ok "$1"; else bad "$1 (no match for $2 in: $3)"; fi
}
NOAT_RE=' at=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'
strip_at() { sed -E "s/$NOAT_RE//" <<<"$1"; }

# ---- throwaway forge -------------------------------------------------------------------
ADMIN=vhadmin
PASS=$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24)
docker run -d --name "$CT" -p 127.0.0.1::3000 \
  -e FORGEJO__security__INSTALL_LOCK=true -e FORGEJO__database__DB_TYPE=sqlite3 \
  -e FORGEJO__service__DISABLE_REGISTRATION=true "$IMAGE" >/dev/null
PORT=$(docker port "$CT" 3000/tcp | head -n1 | sed 's/.*://')
FORGE="http://127.0.0.1:$PORT"
for _ in $(seq 1 90); do curl -fsS "$FORGE/api/healthz" >/dev/null 2>&1 && break; sleep 1; done
curl -fsS "$FORGE/api/healthz" >/dev/null || { echo "forge did not start" >&2; exit 2; }
docker exec -u git "$CT" forgejo admin user create --admin --username "$ADMIN" --password "$PASS" \
  --email "$ADMIN@example.invalid" --must-change-password=false >/dev/null
FORGE_TOKEN=$(docker exec -u git "$CT" forgejo admin user generate-access-token --username "$ADMIN" \
  --token-name vh --scopes all --raw)
export FORGE_TOKEN FORGE_USER=$ADMIN
api() { curl -sS -H "Authorization: token $FORGE_TOKEN" -H 'Content-Type: application/json' "$@"; }
api -X POST "$FORGE/api/v1/orgs" -d '{"username":"acme","visibility":"private"}' >/dev/null
fgit() { # authenticated git against the forge (setup only)
  local h; h="AUTHORIZATION: basic $(printf '%s' "$ADMIN:$FORGE_TOKEN" | base64 | tr -d '\n')"
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.extraheader GIT_CONFIG_VALUE_0=$h git "$@"
}

# ---- GitHub side: local file origins + stub API ----------------------------------------
GHDIR="$T/gh/acme"; mkdir -p "$GHDIR"
G="git -c user.name=t -c user.email=t@example.invalid"
mkorigin() { # mkorigin NAME: bare origin with main (2 commits) and tag v1
  local n=$1 w="$T/w-$1"
  git init -q --bare -b main "$GHDIR/$n.git"
  git init -q -b main "$w"
  $G -C "$w" commit -q --allow-empty -m one
  $G -C "$w" commit -q --allow-empty -m two
  $G -C "$w" tag v1
  git -C "$w" push -q "$GHDIR/$n.git" main v1
}
api -X POST "$FORGE/api/v1/orgs" -d '{"username":"forgeco","visibility":"private"}' >/dev/null
forge_create() { api -X POST "$FORGE/api/v1/orgs/${2:-acme}/repos" -d "{\"name\":\"$1\",\"private\":true}" >/dev/null; }
forge_mirror() { forge_create "$1" "${2:-acme}"; fgit -C "$GHDIR/$1.git" push -q --mirror "$FORGE/${2:-acme}/$1.git"; }
for n in alpha beta gamma delta eps arch zeta; do mkorigin "$n"; done
for n in alpha beta gamma delta; do forge_mirror "$n"; done   # eps and arch are never put on the forge
forge_mirror zeta forgeco   # zeta lives under another owner on the forge, for --forge-owner
# noorigin: on the forge but with no GitHub origin, so reading GitHub's refs fails (an error, not a diff)
forge_create noorigin
# alpha: a ref on GitHub whose name only ENDS with refs/heads/..., which ls-remote's tail match returns
git -C "$GHDIR/alpha.git" update-ref refs/pull/2/refs/heads/odd "$(git -C "$GHDIR/alpha.git" rev-parse main)"
# beta: forge behind GitHub on main
fgit -C "$GHDIR/beta.git" push -q -f "$FORGE/acme/beta.git" "main~1:refs/heads/main"
# gamma: a branch that only the forge has
fgit -C "$GHDIR/gamma.git" push -q "$FORGE/acme/gamma.git" "main~1:refs/heads/forge-only"
# delta: a tag that points somewhere else on the forge
fgit -C "$GHDIR/delta.git" push -q -f "$FORGE/acme/delta.git" "main~1:refs/tags/v1"

GH_TOKEN_OK=stub-ok-token
cat >"$T/stub.py" <<'PY'
import http.server, os, sys, time, urllib.parse
D = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        mode = open(os.path.join(D, "mode")).read().strip()
        if self.headers.get("Authorization") != "Bearer " + open(os.path.join(D, "token")).read().strip():
            self.send_response(401); self.end_headers(); self.wfile.write(b"{}"); return
        u = urllib.parse.urlparse(self.path)
        page = int(urllib.parse.parse_qs(u.query)["page"][0])
        open(os.path.join(D, "lastpath"), "w").write(u.path)
        # /orgs/NAME/repos and /users/NAME/repos answer from different files
        f = "users.json" if u.path.startswith("/users/") else "repos.json"
        if mode == "hang":  # signal tests: tell the test the request is in flight, then stall
            open(os.path.join(D, "inflight"), "w").write("1"); time.sleep(15)
        if page == 1: body = open(os.path.join(D, f)).read()
        elif mode == "page2fail": self.send_response(500); self.end_headers(); return
        elif mode == "page2empty": body = ""
        elif mode == "page2junk": body = "<html>bad gateway</html>"
        else: body = "[]"
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers()
        self.wfile.write(body.encode())
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(os.path.join(D, "port"), "w").write(str(s.server_address[1]))
s.serve_forever()
PY
mkdir -p "$T/stub"; printf '%s' "$GH_TOKEN_OK" >"$T/stub/token"; echo ok >"$T/stub/mode"
python3 "$T/stub.py" "$T/stub" & STUB_PID=$!
for _ in $(seq 1 50); do [ -s "$T/stub/port" ] && break; sleep 0.1; done
STUB_PORT=$(cat "$T/stub/port")
export GITHUB_API="http://127.0.0.1:$STUB_PORT" GITHUB_GIT_BASE="file://$T/gh" GITHUB_TOKEN=$GH_TOKEN_OK

set_list() { # set_list name[:archived] ...
  local a=() e
  for e in "$@"; do a+=("$(jq -nc --arg n "${e%%:*}" --argjson r "$([ "${e#*:}" = archived ] && echo true || echo false)" '{name:$n,archived:$r,private:true,description:""}')"); done
  printf '%s\n' "${a[@]}" | jq -sc . >"$T/stub/repos.json"
}
run() { # run ARGS... -> sets OUT (stdout), ERR (stderr), RC
  RC=0; OUT=$(bash "$SUT" --github acme --forge-url "$FORGE" "$@" 2>"$T/err") || RC=$?; ERR=$(cat "$T/err")
  if [ "$RC" = 126 ] || [ "$RC" = 127 ]; then  # could not execute: every later result would be meaningless
    printf 'FATAL  scripts/verify-heads.sh could not be executed (rc %s): %s\n' "$RC" "$ERR" >&2; exit 2
  fi
  [ -z "${VH_DEBUG:-}" ] || printf '[run %s rc=%s]\n%s\n%s\n' "$*" "$RC" "$OUT" "$ERR"
}

forge_state() { # every ref the forge serves, plus a hash of every file in its repository store
  for n in alpha beta gamma delta; do fgit ls-remote "$FORGE/acme/$n.git"; done
  docker exec "$CT" sh -c 'find /data/git/repositories -type f | sort | xargs sha256sum'
  api "$FORGE/api/v1/orgs/acme/repos?limit=50" | jq -S 'map(.name)|sort'
}
BEFORE=$(forge_state)
expect_has "forge state snapshot holds refs and file hashes" "refs/heads/main" "$BEFORE"

SUMMARY_EQUAL="summary: listed=2 match=1 diff=0 error=0 absent_on_forge=0 skipped_archived=1"

# 0. the committed mode lets the documented direct call work
RC=0; HELP=$("$SUT" --help 2>&1) || RC=$?
expect_eq "direct call (committed executable bit): --help exits 0" 0 "$RC"
expect_has "direct call: --help prints the usage" "usage: verify-heads.sh" "$HELP"
# --help prints the leading comment block and nothing else, and needs no credentials
RC=0; HELP=$(cd "$T" && env -u GITHUB_TOKEN -u FORGE_TOKEN -u FORGE_USER bash "$SUT" --help 2>&1) || RC=$?
FIRST_CODE_LINE=$(awk '!/^#/ { print NR; exit }' "$SUT")   # first line of the file that is not a comment
expect_eq "--help (no tokens set): exit 0" 0 "$RC"
expect_eq "--help: no printed line is anything but a comment" 0 "$(grep -c -v '^#' <<<"$HELP" || true)"
expect_has "--help: contains the usage line" "usage:" "$HELP"
expect_eq "--help: line count equals the leading comment block, counted independently" "$((FIRST_CODE_LINE - 2))" "$(printf '%s\n' "$HELP" | wc -l)"
expect_eq "--help: last line is the last line of the comment block" "$(sed -n "$((FIRST_CODE_LINE - 1))p" "$SUT")" "$(tail -n1 <<<"$HELP")"

# 1. all heads equal; the archived repository is skipped. alpha also has a GitHub ref whose
#    name merely ENDS with refs/heads/..., which must not be compared.
set_list alpha arch:archived
run --status-file "$T/status"
expect_eq "equal heads: exit 0" 0 "$RC"
expect_eq "equal heads: summary" "$SUMMARY_EQUAL" "$(strip_at "$OUT")"
expect_match "summary ends with a UTC time" "$NOAT_RE" "$OUT"
expect_has "equal heads: there is output to inspect" "summary: listed=2" "$OUT"
expect_eq "equal heads, tail-matching ref ignored: no DIFF line" 0 "$(grep -c '^DIFF' <<<"$OUT" || true)"
expect_lacks "ref that only ends with refs/heads/ is not compared" "odd" "$OUT"
expect_same_nonempty "status file equals the printed summary" "$OUT" "$(cat "$T/status")"
expect_match "status file holds a summary line" '^summary: listed=2 ' "$(cat "$T/status")"
expect_eq "status file is mode 644" 644 "$(stat -c %a "$T/status")"
expect_eq "status file leaves no temp file behind" 1 "$(find "$T" -maxdepth 1 -name 'status*' | wc -l)"

# 1b. --include-archived compares it, and it is absent on the forge
run --include-archived
expect_eq "include-archived: exit 0 (absent alone is not a diff)" 0 "$RC"
expect_has "include-archived: counted as absent" "absent_on_forge=1 skipped_archived=0" "$OUT"

# 2. forge behind GitHub on one branch
set_list alpha beta
run
expect_eq "forge behind: exit 3" 3 "$RC"
expect_has "forge behind: diff counted" "match=1 diff=1 error=0" "$OUT"
BSHA=$(git -C "$GHDIR/beta.git" rev-parse main); BOLD=$(git -C "$GHDIR/beta.git" rev-parse main~1)
expect_has "forge behind: ref and 12-char SHAs" "DIFF beta refs/heads/main github=${BSHA:0:12} forge=${BOLD:0:12}" "$OUT"
expect_lacks "forge behind: no full SHA printed" "$BSHA" "$OUT"

# 3. branch only on the forge
set_list gamma
run
expect_eq "forge-only branch: exit 3" 3 "$RC"
expect_has "forge-only branch: shown with - for GitHub" "refs/heads/forge-only github=- forge=" "$OUT"

# 4. moved tag
set_list delta
run
expect_eq "moved tag: exit 3" 3 "$RC"
expect_has "moved tag: ref named" "DIFF delta refs/tags/v1 github=" "$OUT"

# 5. repository absent on the forge
set_list alpha eps
run
expect_eq "absent repository: exit 0" 0 "$RC"
expect_has "absent repository: counted" "match=1 diff=0 error=0 absent_on_forge=1" "$OUT"
expect_has "absent repository: named" "absent on the forge: eps" "$ERR"

# 6. a forge credential the forge refuses is an error
set_list alpha
FORGE_TOKEN=wrong run
expect_eq "refused forge credential: exit 1" 1 "$RC"
expect_has "refused forge credential: error counted" "error=1" "$OUT"

# 7. bad GitHub token aborts before any comparison, and replaces a previous success line
set_list alpha
printf '%s\n' "$SUMMARY_EQUAL at=2000-01-01T00:00:00Z" >"$T/status3"
GITHUB_TOKEN=wrong run --status-file "$T/status3"
expect_eq "bad GitHub token: exit 1" 1 "$RC"
expect_has "bad GitHub token: reason" "could not list the repositories" "$ERR"
expect_lacks "bad GitHub token: no summary line" "summary:" "$OUT$ERR"
expect_lacks "bad GitHub token: the previous success line is gone from the status file" "match=1" "$(cat "$T/status3")"
expect_match "bad GitHub token: status file holds the failure line" '^summary: failed reason=repository_list_unreadable at=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' "$(cat "$T/status3")"
expect_eq "failure status file is mode 644" 644 "$(stat -c %a "$T/status3")"
expect_lacks "failure line carries no URL, host or token" "://" "$(cat "$T/status3")"
expect_eq "failure status file is one line" 1 "$(wc -l <"$T/status3")"

# 8. an error on a later page aborts, even though page 1 listed repositories
set_list alpha; echo page2fail >"$T/stub/mode"
printf '%s\n' "$SUMMARY_EQUAL at=2000-01-01T00:00:00Z" >"$T/status4"
run --status-file "$T/status4"
expect_eq "error on page 2: exit 1" 1 "$RC"
expect_has "error on page 2: reason" "could not list the repositories" "$ERR"
expect_lacks "error on page 2: no summary line" "summary:" "$OUT$ERR"
expect_match "error on page 2: status file holds the failure line" '^summary: failed reason=repository_list_unreadable at=' "$(cat "$T/status4")"
echo ok >"$T/stub/mode"

# 8a. a later page that answers 200 with an empty body, or with something that is not a JSON array
for m in page2empty page2junk; do
  echo "$m" >"$T/stub/mode"
  printf '%s\n' "$SUMMARY_EQUAL at=2000-01-01T00:00:00Z" >"$T/status7"
  run --status-file "$T/status7"
  expect_eq "$m: exit 1" 1 "$RC"
  expect_lacks "$m: no summary line" "summary:" "$OUT$ERR"
  expect_match "$m: status file holds the failure line" '^summary: failed reason=repository_list_unreadable at=' "$(cat "$T/status7")"
done
echo ok >"$T/stub/mode"

# 8a2. one repository that cannot be read and one that differs: the error wins (exit 1, not 3)
set_list beta noorigin
run
expect_eq "error and diff together: exit 1 (error outranks diff)" 1 "$RC"
expect_has "error and diff together: both counted" "match=0 diff=1 error=1" "$OUT"

# 8b. GitHub lists no repositories at all
echo '[]' >"$T/stub/repos.json"
printf '%s\n' "$SUMMARY_EQUAL at=2000-01-01T00:00:00Z" >"$T/status5"
run --status-file "$T/status5"
expect_eq "no repositories: exit 1" 1 "$RC"
expect_match "no repositories: status file holds the failure line" '^summary: failed reason=no_repositories at=' "$(cat "$T/status5")"

# 8c. a missing credential also replaces the old line
printf '%s\n' "$SUMMARY_EQUAL at=2000-01-01T00:00:00Z" >"$T/status6"
set_list alpha
GITHUB_TOKEN='' run --status-file "$T/status6"
expect_eq "missing GitHub token: exit 1" 1 "$RC"
expect_match "missing GitHub token: status file holds the failure line" '^summary: failed reason=aborted at=' "$(cat "$T/status6")"

# 8d. an unknown or misspelt option replaces the file too, wherever --status-file stands
for argv in "--status-file $T/status8 --bogus" "--bogus --status-file $T/status8" "--status-file $T/status8 --include-archive"; do
  printf '%s\n' "$SUMMARY_EQUAL at=2000-01-01T00:00:00Z" >"$T/status8"
  # shellcheck disable=SC2086
  run $argv
  expect_eq "unknown option ($argv): exit 1" 1 "$RC"
  expect_match "unknown option ($argv): status file holds the failure line" '^summary: failed reason=aborted at=' "$(cat "$T/status8")"
done

# D4. --name=value is the same as --name value for every option that takes a value
run_in() { # run_in DIR ARGS...: like run, but from DIR and with only the given arguments
  local d=$1; shift
  RC=0; OUT=$(cd "$d" && bash "$SUT" "$@" 2>"$T/err") || RC=$?; ERR=$(cat "$T/err")
}
set_list alpha arch:archived
run --status-file="$T/status-eq"
expect_eq "--status-file=PATH: exit 0" 0 "$RC"
expect_eq "--status-file=PATH: summary" "$SUMMARY_EQUAL" "$(strip_at "$OUT")"
expect_same_nonempty "--status-file=PATH: status file equals the printed summary" "$OUT" "$(cat "$T/status-eq" 2>/dev/null)"
expect_eq "--status-file=PATH: status file is mode 644" 644 "$(stat -c %a "$T/status-eq")"
expect_eq "--status-file=PATH: no temp file left" 1 "$(find "$T" -maxdepth 1 -name 'status-eq*' | wc -l)"
printf '%s\n' "$SUMMARY_EQUAL at=2000-01-01T00:00:00Z" >"$T/status-eq"
GITHUB_TOKEN=wrong run --status-file="$T/status-eq"
expect_eq "--status-file=PATH, bad GitHub token: exit 1" 1 "$RC"
expect_match "--status-file=PATH, bad GitHub token: the old success line is replaced by the failure line" '^summary: failed reason=repository_list_unreadable at=[0-9]{4}-' "$(cat "$T/status-eq")"
expect_eq "--status-file=PATH, bad GitHub token: one line" 1 "$(wc -l <"$T/status-eq")"
# every value option in one word, with no two-word option on the command line at all
set_list zeta
RC=0; OUT=$(bash "$SUT" --github=acme --forge-url="$FORGE/" --forge-owner=forgeco --status-file="$T/status-oneword" 2>"$T/err") || RC=$?; ERR=$(cat "$T/err")
expect_eq "--github= --forge-url= --forge-owner= --status-file=: exit 0" 0 "$RC"
expect_eq "one-word options: zeta matches under the other owner" "summary: listed=1 match=1 diff=0 error=0 absent_on_forge=0 skipped_archived=0" "$(strip_at "$OUT")"
expect_same_nonempty "one-word options: status file equals the printed summary" "$OUT" "$(cat "$T/status-oneword" 2>/dev/null)"
# a value that itself holds '=' keeps everything after the first '='
mkdir -p "$T/eqdir"
set_list alpha
run_in "$T/eqdir" --github acme --forge-url "$FORGE" --status-file=a=b
expect_eq "--status-file=a=b: exit 0" 0 "$RC"
expect_match "--status-file=a=b: the file a=b holds the summary" '^summary: listed=1 match=1 ' "$(cat "$T/eqdir/a=b" 2>/dev/null)"
# a misspelt one-word option fails the run, and the real --status-file still gets the failure line
mkdir -p "$T/misspelt"
printf '%s\n' "$SUMMARY_EQUAL at=2000-01-01T00:00:00Z" >"$T/misspelt/P"
run_in "$T/misspelt" --github acme --forge-url "$FORGE" --statsu-file=x --status-file P
expect_eq "--statsu-file=x --status-file P: exit 1" 1 "$RC"
expect_has "--statsu-file=x: named as unknown" "unknown argument: --statsu-file=x" "$ERR"
expect_match "--statsu-file=x --status-file P: P holds the failure line" '^summary: failed reason=aborted at=' "$(cat "$T/misspelt/P")"
expect_eq "--statsu-file=x: no file x was created" "P" "$(ls -A "$T/misspelt")"
# a missing or empty value is refused, and no file is created for it
for argv in 'empty:--status-file:' 'empty-eq:--status-file=' 'trailing:--status-file' 'next-option:--status-file:--user' 'next-option-eq:--status-file=--user'; do
  label=${argv%%:*}; rest=${argv#*:}
  d="$T/novalue-$label"; mkdir -p "$d"
  IFS=: read -r -a extra <<<"$rest"
  [ "$rest" != --status-file: ] || extra=(--status-file "")
  run_in "$d" --github acme --forge-url "$FORGE" "${extra[@]}"
  expect_eq "--status-file without a usable value ($label): exit 1" 1 "$RC"
  expect_match "--status-file without a usable value ($label): says it needs a value" '--status-file needs a (value|path)' "$ERR"
  expect_lacks "--status-file without a usable value ($label): no summary line" "summary:" "$OUT$ERR"
  expect_eq "--status-file without a usable value ($label): no file created" "" "$(ls -A "$d")"
done
# the other value options also refuse a missing value with a message, not a shell error
run_in "$T" --forge-url "$FORGE" --github
expect_eq "trailing --github: exit 1" 1 "$RC"
expect_has "trailing --github: says it needs a value" "--github needs a value" "$ERR"

# D5. a status path that starts with a dash is written as ./PATH; absolute paths and spaces unchanged
mkdir -p "$T/dash"
set_list alpha
run_in "$T/dash" --github acme --forge-url "$FORGE" --status-file -status
expect_eq "--status-file -status: exit 0" 0 "$RC"
expect_same_nonempty "--status-file -status: ./-status equals the printed summary" "$OUT" "$(cat "$T/dash/-status" 2>/dev/null)"
expect_eq "--status-file -status: mode 644" 644 "$(stat -c %a -- "$T/dash/-status")"
expect_eq "--status-file -status: only ./-status in the directory (no temp file)" "-status" "$(ls -A "$T/dash")"
GITHUB_TOKEN=wrong run_in "$T/dash" --github acme --forge-url "$FORGE" --status-file -status
expect_eq "--status-file -status, bad GitHub token: exit 1" 1 "$RC"
expect_match "--status-file -status, bad GitHub token: ./-status holds the failure line" '^summary: failed reason=repository_list_unreadable at=' "$(cat "$T/dash/-status")"
expect_eq "--status-file -status, bad GitHub token: no temp file left" "-status" "$(ls -A "$T/dash")"
run_in "$T/dash" --github acme --forge-url "$FORGE" --status-file=-status2
expect_eq "--status-file=-status2: exit 0" 0 "$RC"
expect_match "--status-file=-status2: ./-status2 holds the summary" '^summary: listed=1 match=1 ' "$(cat "$T/dash/-status2" 2>/dev/null)"
mkdir -p "$T/with space"
run --status-file "$T/with space/status file"
expect_eq "status path with a space: exit 0" 0 "$RC"
expect_same_nonempty "status path with a space: file equals the printed summary" "$OUT" "$(cat "$T/with space/status file" 2>/dev/null)"
expect_eq "status path with a space: no temp file left" 1 "$(find "$T/with space" -mindepth 1 | wc -l)"

# 9. the status file with a diff
set_list beta
run --status-file "$T/status2"
expect_eq "status file written when diff: exit 3" 3 "$RC"
expect_match "status file on diff holds a summary" '^summary: listed=1 match=0 diff=1 ' "$(cat "$T/status2")"
expect_same_nonempty "status file equals the printed summary on diff" "$(grep '^summary:' <<<"$OUT")" "$(cat "$T/status2")"

# 9b. --user lists /users/NAME/repos, not /orgs/NAME/repos (the two stub lists differ)
set_list beta
jq -nc '[{name:"alpha",archived:false}]' >"$T/stub/users.json"
run
expect_has "without --user: the orgs listing is read" "listed=1 match=0 diff=1" "$OUT"
expect_eq "without --user: stub saw /orgs/" "/orgs/acme/repos" "$(cat "$T/stub/lastpath")"
run --user
expect_eq "--user: exit 0 from the users listing" 0 "$RC"
expect_eq "--user: summary from the users listing" "summary: listed=1 match=1 diff=0 error=0 absent_on_forge=0 skipped_archived=0" "$(strip_at "$OUT")"
expect_eq "--user: stub saw /users/" "/users/acme/repos" "$(cat "$T/stub/lastpath")"

# 9c. --forge-owner compares against another forge owner (zeta exists only under forgeco)
set_list zeta
run
expect_has "no --forge-owner: zeta is absent under the GitHub owner's name" "absent_on_forge=1" "$OUT"
run --forge-owner forgeco
expect_eq "--forge-owner: exit 0" 0 "$RC"
expect_eq "--forge-owner: zeta matches under the other owner" "summary: listed=1 match=1 diff=0 error=0 absent_on_forge=0 skipped_archived=0" "$(strip_at "$OUT")"

# 9d. credentials stay out of the argument lists of curl and git (PATH shims record argv)
mkdir -p "$T/shim"
REALCURL=$(command -v curl); REALGIT=$(command -v git)
for tool in curl git; do
  real=$REALCURL; [ "$tool" = git ] && real=$REALGIT
  printf '#!/bin/sh\nprintf "%%s\n" "$*" >>"%s/argv.log"\nexec %s "$@"\n' "$T/shim" "$real" >"$T/shim/$tool"
  chmod +x "$T/shim/$tool"
done
: >"$T/shim/argv.log"
set_list alpha beta
PATH="$T/shim:$PATH" run
expect_eq "argv shims saw the run (exit 3, beta differs)" 3 "$RC"
ARGV=$(cat "$T/shim/argv.log")
expect_has "argv log holds curl and git calls" "ls-remote" "$ARGV"
expect_has "argv log holds the API calls" "/api/v1/repos/" "$ARGV"
expect_lacks "GitHub token is not in any argument list" "$GH_TOKEN_OK" "$ARGV"
expect_lacks "forge token is not in any argument list" "$FORGE_TOKEN" "$ARGV"
expect_lacks "no authorization header in any argument list" "uthorization" "$ARGV"

# D8. A control character in a credential is refused up front, before curl or git is started.
#     The listener stands in for the URL a crafted token would try to make curl fetch.
mkdir -p "$T/hit"
cat >"$T/hitstub.py" <<'PY'
import http.server, os, sys
D = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        open(os.path.join(D, "hits"), "a").write(self.path + "\n")
        self.send_response(200); self.end_headers(); self.wfile.write(b"{}")
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(os.path.join(D, "port"), "w").write(str(s.server_address[1]))
s.serve_forever()
PY
python3 "$T/hitstub.py" "$T/hit" & HIT_PID=$!
for _ in $(seq 1 50); do [ -s "$T/hit/port" ] && break; sleep 0.1; done
HIT_PORT=$(cat "$T/hit/port")
LF=$'\n' CR=$'\r' TAB=$'\t'
INJECT="CTLTOKEN${LF}url = \"http://127.0.0.1:$HIT_PORT/hit\""
# curl acts on the unquoted form (the quoted one is rejected as malformed): this is the line that is fetched
INJECT_BARE="CTLTOKEN${LF}url = http://127.0.0.1:$HIT_PORT/hit"
ctl_case() { # ctl_case LABEL VARNAME VALUE: the status file's earlier success line must be replaced
  local label=$1 var=$2 val=$3 old mark seg sf="$T/status-ctl"
  old=${!var}; : >"$T/hit/hits"; mark=$(wc -l <"$T/shim/argv.log")
  printf '%s\n' "$SUMMARY_EQUAL at=2000-01-01T00:00:00Z" >"$sf"
  export "$var=$val"
  PATH="$T/shim:$PATH" run --status-file "$sf"
  export "$var=$old"
  seg=$(tail -n +"$((mark + 1))" "$T/shim/argv.log")
  expect_eq "control character, $label: exit 1" 1 "$RC"
  expect_has "control character, $label: the message names $var" "$var contains a control character" "$ERR"
  expect_lacks "control character, $label: the token text is not in stdout or stderr" "CTLTOKEN" "$OUT$ERR"
  expect_lacks "control character, $label: the injected URL is not in stdout or stderr" "/hit" "$OUT$ERR"
  expect_eq "control character, $label: no curl or git was started" none "$([ -z "$seg" ] && echo none || echo started)"
  expect_eq "control character, $label: the listener saw 0 hits" 0 "$(wc -l <"$T/hit/hits")"
  expect_match "control character, $label: the status file holds the failure line" '^summary: failed reason=aborted at=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' "$(cat "$sf")"
  expect_lacks "control character, $label: the earlier success line is gone" "match=1" "$(cat "$sf")"
  expect_lacks "control character, $label: the status file holds no token text" "CTLTOKEN" "$(cat "$sf")"
}
set_list alpha
ctl_case github-lf GITHUB_TOKEN "CTLTOKEN$LF"
ctl_case github-inject GITHUB_TOKEN "$INJECT"
ctl_case github-inject-bare GITHUB_TOKEN "$INJECT_BARE"
ctl_case github-cr GITHUB_TOKEN "CTLTOKEN$CR"
ctl_case github-tab GITHUB_TOKEN "CTLTOKEN${TAB}x"
ctl_case forge-lf FORGE_TOKEN "CTLTOKEN$LF"
ctl_case forge-inject FORGE_TOKEN "$INJECT"
ctl_case forge-inject-bare FORGE_TOKEN "$INJECT_BARE"
ctl_case forge-cr FORGE_TOKEN "CTLTOKEN$CR"
ctl_case forge-tab FORGE_TOKEN "CTLTOKEN${TAB}x"
ctl_case user-lf FORGE_USER "CTLTOKEN$LF"
ctl_case user-cr FORGE_USER "CTLTOKEN$CR"
ctl_case user-inject FORGE_USER "$INJECT"

# D8 half-deploy guard: this script next to a lib.sh that predates require_single_line must fail
# loudly instead of skipping the check. The old lib.sh is the current one cut at the new function.
mkdir -p "$T/half"
awk '/^# require_single_line/ { m = 1; exit } { l[n++] = $0 } END { if (m && n > 0 && l[n-1] == "") n--; for (i = 0; i < n; i++) print l[i] }' \
  "$(dirname "$SUT")/lib.sh" >"$T/half/lib.sh"
cp "$SUT" "$T/half/verify-heads.sh"
mark=$(wc -l <"$T/shim/argv.log")
printf '%s\n' "$SUMMARY_EQUAL at=2000-01-01T00:00:00Z" >"$T/status-half"
RC=0; OUT=$(PATH="$T/shim:$PATH" bash "$T/half/verify-heads.sh" --github acme --forge-url "$FORGE" --status-file "$T/status-half" 2>"$T/err") || RC=$?; ERR=$(cat "$T/err")
expect_eq "half-deploy (old lib.sh): exit 1" 1 "$RC"
expect_has "half-deploy: the message says lib.sh is older" "lib.sh is older than this script; redeploy lib.sh and both scripts together" "$ERR"
expect_lacks "half-deploy: the message names no host" "127.0.0.1" "$ERR"
expect_eq "half-deploy: no curl or git was started" none "$([ -z "$(tail -n +"$((mark + 1))" "$T/shim/argv.log")" ] && echo none || echo started)"
expect_match "half-deploy: the status file holds the failure line" '^summary: failed reason=aborted at=' "$(cat "$T/status-half")"

# 9e. fatal signals replace a previous success line (a hung GitHub listing; the whole process
#     group is signalled, the way timeout(1) does it). INT needs SIGINT restored to its default,
#     which a background job in a script does not have, hence python.
cat >"$T/sig.py" <<'PY'
import os, signal, subprocess, sys, time
name, flag, cmd = sys.argv[1], sys.argv[2], sys.argv[3:]
p = subprocess.Popen(cmd, start_new_session=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                     preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL))
for _ in range(300):
    if os.path.exists(flag): break
    time.sleep(0.1)
os.killpg(p.pid, getattr(signal, "SIG" + name))
print(p.wait(timeout=60))
PY
echo hang >"$T/stub/mode"
for pair in TERM:143 INT:130 HUP:129; do
  sig=${pair%%:*}; want=${pair##*:}
  rm -f "$T/stub/inflight"; printf '%s\n' "$SUMMARY_EQUAL at=2000-01-01T00:00:00Z" >"$T/status9"
  got=$(python3 "$T/sig.py" "$sig" "$T/stub/inflight" bash "$SUT" --github acme --forge-url "$FORGE" --status-file "$T/status9")
  expect_eq "SIG$sig while listing: exit $want" "$want" "$got"
  expect_match "SIG$sig: the success line is replaced by the failure line" '^summary: failed reason=[a-z_]+ at=[0-9]{4}-' "$(cat "$T/status9")"
  expect_eq "SIG$sig: no temp file left next to the status file" 0 "$(find "$T" -maxdepth 1 -name 'status9.*' | wc -l)"
done
echo ok >"$T/stub/mode"

# D6/D7 driver: wait for FLAG, send SIG to the process group ("group") or to the script alone
# ("pid"), then print the exit code, whether the PID recorded in PIDFILE ("-" for none) is
# still running 2 s after the signal, and the seconds from the signal to the script's exit.
cat >"$T/sig2.py" <<'PY'
import os, signal, subprocess, sys, time
name, target, flag, pidfile, cmd = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5:]
p = subprocess.Popen(cmd, start_new_session=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                     preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL))
for _ in range(300):
    if os.path.exists(flag) and open(flag).read().endswith("\n"): break
    time.sleep(0.1)
pid = int(open(pidfile).read()) if pidfile != "-" and os.path.exists(pidfile) else None
def alive(n):  # a zombie has already exited
    try: return open("/proc/%d/stat" % n).read().rsplit(")", 1)[1].split()[0] != "Z"
    except (FileNotFoundError, ProcessLookupError): return False
sig = getattr(signal, "SIG" + name)
t0 = time.monotonic()
if target == "group": os.killpg(p.pid, sig)
else: os.kill(p.pid, sig)
state = "none"
if pid is not None:  # judged 2 s after the signal, whether or not the script has exited by then
    while alive(pid) and time.monotonic() - t0 < 2: time.sleep(0.05)
    state = "alive" if alive(pid) else "gone"
rc = p.wait(timeout=60)
took = time.monotonic() - t0
if pid is not None and alive(pid): os.kill(pid, signal.SIGKILL)  # do not leak it into the rest of the suite
print(rc, state, "%.2f" % took)
PY

# D6. a signal sent to the process group during a git call reaches git: the git shim records
#     its PID and sleeps 30 s; it must be gone within 2 s of TERM, HUP or INT.
mkdir -p "$T/gitshim"
printf '#!/bin/sh\nprintf "%%s\\n" "$$" >"%s/pid"\nexec sleep 30\n' "$T/gitshim" >"$T/gitshim/git"
chmod +x "$T/gitshim/git"
set_list alpha
for pair in TERM:143 HUP:129 INT:130; do
  sig=${pair%%:*}; want=${pair##*:}
  rm -f "$T/gitshim/pid"; printf '%s\n' "$SUMMARY_EQUAL at=2000-01-01T00:00:00Z" >"$T/status12"
  read -r got state took < <(PATH="$T/gitshim:$PATH" python3 "$T/sig2.py" "$sig" group "$T/gitshim/pid" "$T/gitshim/pid" \
    bash "$SUT" --github acme --forge-url "$FORGE" --status-file "$T/status12")
  [ -z "${VH_DEBUG:-}" ] || printf '[D6 SIG%s rc=%s git=%s exit after %ss]\n' "$sig" "$got" "$state" "$took"
  expect_eq "SIG$sig to the group during git: exit $want" "$want" "$got"
  expect_eq "SIG$sig to the group during git: the git child is gone within 2 s" gone "$state"
  expect_eq "SIG$sig to the group during git: the script exits within 2 s" yes "$(awk -v t="$took" 'BEGIN { print (t < 2 ? "yes" : "no, " t " s") }')"
  expect_match "SIG$sig during git: the status file holds the failure line" '^summary: failed reason=aborted at=[0-9]{4}-' "$(cat "$T/status12")"
  expect_eq "SIG$sig during git: no temp file left next to the status file" 0 "$(find "$T" -maxdepth 1 -name 'status12.*' | wc -l)"
done

# D7. a signal while the summary is being renamed into place: the run finished, so the file
#     keeps this run's success line, and the signal still sets the exit code. The mv shim
#     sleeps 2 s, and TERM is sent to the script alone during that sleep.
mkdir -p "$T/mvshim"
printf '#!/bin/sh\necho 1 >"%s/inmv"\nsleep 2\nexec %s "$@"\n' "$T/mvshim" "$(command -v mv)" >"$T/mvshim/mv"
chmod +x "$T/mvshim/mv"
set_list alpha
rm -f "$T/mvshim/inmv"; printf '%s\n' "$SUMMARY_EQUAL at=2000-01-01T00:00:00Z" >"$T/status11"
START=$(date -u +%s)
read -r got state took < <(PATH="$T/mvshim:$PATH" python3 "$T/sig2.py" TERM pid "$T/mvshim/inmv" - \
  bash "$SUT" --github acme --forge-url "$FORGE" --status-file "$T/status11")
[ -z "${VH_DEBUG:-}" ] || printf '[D7 rc=%s exit after %ss]\n' "$got" "$took"
expect_eq "SIGTERM during the rename: the mv shim ran" 1 "$(cat "$T/mvshim/inmv" 2>/dev/null)"
expect_eq "SIGTERM during the rename: exit 143" 143 "$got"
S11=$(cat "$T/status11")
expect_match "SIGTERM during the rename: the status file holds the success line" '^summary: listed=1 match=1 diff=0 error=0 absent_on_forge=0 skipped_archived=0 at=' "$S11"
AT11=$(sed -n 's/.* at=\([^ ]*\)$/\1/p' <<<"$S11")
expect_eq "SIGTERM during the rename: at= is from this run" fresh "$([ -n "$AT11" ] && [ "$(date -u -d "$AT11" +%s)" -ge "$START" ] && echo fresh || echo "stale:$AT11")"
expect_eq "SIGTERM during the rename: no temp file left next to the status file" 0 "$(find "$T" -maxdepth 1 -name 'status11.*' | wc -l)"
# stdout closed before the script writes (SIGPIPE, exit 141)
set_list alpha
printf '%s\n' "$SUMMARY_EQUAL at=2000-01-01T00:00:00Z" >"$T/status10"
set +e; bash "$SUT" --github acme --forge-url "$FORGE" --status-file "$T/status10" 2>/dev/null | head -c0; PIPE_RC=${PIPESTATUS[0]}; set -e
expect_eq "closed stdout: exit 141 (SIGPIPE) or 1 (write error)" 1 "$([ "$PIPE_RC" = 141 ] || [ "$PIPE_RC" = 1 ] && echo 1 || echo "$PIPE_RC")"
expect_match "closed stdout: the status file does not keep the old success line" '^summary: failed reason=aborted at=' "$(cat "$T/status10")"

# 10. read-only: nothing on the forge changed across all of the above
AFTER=$(forge_state)
if [ "$BEFORE" = "$AFTER" ]; then ok "forge refs, repository files and repository list byte-identical after every run"
else bad "forge state changed"; diff <(echo "$BEFORE") <(echo "$AFTER") | head -n 10 || true; fi
# The byte-identical forge-state comparison above is the real read-only guard. The grep below
# is only a tripwire for the common forms: it cannot see a verb in a variable (git "$verb"),
# `curl -X "$method"`, `curl --json`, `-d@file` or a helper wrapper, and is not meant to.
# The script contains no write verb. Comment lines are dropped first. git with any options
# before a write subcommand, a bare git, and curl with a body or a non-GET method all count.
WRITE_GIT='(^|[^[:alnum:]_-])(git|git_as)[[:space:]]+([^|;&#]*[[:space:]])?(push|fetch|clone|remote|update-ref|config|tag|branch|commit|reset|gc|prune|init|add|rm|mv)([[:space:]]|$)'
WRITE_CURL='curl[^|;&]*(-X[[:space:]]*(POST|PUT|PATCH|DELETE)|--request|[[:space:]]-d[[:space:]]|--data|[[:space:]]-T[[:space:]]|--upload-file|[[:space:]]-F[[:space:]]|--form)'
# comment lines dropped, backslash continuations joined, then both patterns tried
write_calls() { grep -vE '^[[:space:]]*#' "$1" | sed -e ':a' -e '/\\$/{N;s/\\\n//;ba' -e '}' | grep -nE -e "$WRITE_GIT" -e "$WRITE_CURL" || true; }
printf '%s\n' 'git_as fg -C dir push origin x' 'git push' 'git -C d fetch' 'curl -X DELETE u' $'curl -s \\' '  -d x u' >"$T/probe"
expect_eq "write-call grep recognises 5 write forms (so a silent grep means something)" 5 "$(write_calls "$T/probe" | wc -l)"
if [ -z "$(write_calls "$SUT")" ]; then ok "script contains no git write verb and no non-GET curl"; else bad "script contains a write call: $(write_calls "$SUT")"; fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
